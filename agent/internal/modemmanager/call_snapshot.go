package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

// hydrateCalls resolves Voice.Calls references into complete Call objects.
// ModemManager exposes call paths through the Voice interface, but those call
// objects are not guaranteed to be included in GetManagedObjects.
func (p *Provider) hydrateCalls(
	ctx context.Context,
	operation string,
	objects ManagedObjects,
) (ManagedObjects, error) {
	for _, modemPath := range voiceModemPaths(objects) {
		if err := p.hydrateModemCalls(ctx, operation, objects, modemPath, false); err != nil {
			return nil, err
		}
	}
	return objects, nil
}

func voiceModemPaths(objects ManagedObjects) []dbus.ObjectPath {
	modemPaths := make([]dbus.ObjectPath, 0)
	for path, interfaces := range objects {
		if _, found := interfaces[modemInterface]; !found {
			continue
		}
		if _, found := interfaces[voiceInterface]; found {
			modemPaths = append(modemPaths, path)
		}
	}
	sort.Slice(modemPaths, func(i, j int) bool {
		return modemPaths[i] < modemPaths[j]
	})
	return modemPaths
}

// hydrateModemCalls resolves one modem's Voice.Calls references in place. On
// error the modem's call list is left as ModemManager exported it.
func (p *Provider) hydrateModemCalls(
	ctx context.Context,
	operation string,
	objects ManagedObjects,
	modemPath dbus.ObjectPath,
	cleanup bool,
) error {
	state, stateKnown := modemServiceHydrationState(objects[modemPath])
	if !cleanup && !stateKnown {
		return domain.Unavailable(
			operation,
			"ModemManager modem state is unavailable for call enumeration",
			nil,
		)
	}
	if !cleanup && state < modemStateEnabled {
		setModemCallPaths(objects, modemPath, []dbus.ObjectPath{})
		return nil
	}
	listedPaths, err := p.readModemCallPaths(ctx, operation, objects, modemPath)
	if err != nil {
		return err
	}

	listedPaths, err = validCallPaths(operation, listedPaths)
	if err != nil {
		return err
	}
	hydratedPaths := make([]dbus.ObjectPath, 0, len(listedPaths))
	for _, callPath := range listedPaths {
		found, err := p.hydrateCallObject(ctx, operation, objects, callPath)
		if err != nil {
			return err
		}
		if found {
			hydratedPaths = append(hydratedPaths, callPath)
		}
	}

	if cleanup && (!stateKnown || state <= 0) && len(hydratedPaths) == 0 {
		return domain.Unavailable(operation, "modem state cannot confirm an empty call list", nil)
	}

	setModemCallPaths(objects, modemPath, hydratedPaths)
	return nil
}

func (p *Provider) readModemCallPaths(ctx context.Context, operation string, objects ManagedObjects, modemPath dbus.ObjectPath) ([]dbus.ObjectPath, error) {
	paths, known := objectPathValuesProperty(objects[modemPath][voiceInterface], "Calls")
	if known {
		return paths, nil
	}
	body, err := p.call(ctx, modemPath, voiceInterface+".ListCalls", operation, "ModemManager failed to list calls")
	if err != nil {
		return nil, err
	}
	if err := dbus.Store(body, &paths); err != nil {
		return nil, domain.Internal(operation, "ModemManager call list response was malformed", err)
	}
	return paths, nil
}

func setModemCallPaths(objects ManagedObjects, modemPath dbus.ObjectPath, paths []dbus.ObjectPath) {
	voiceProperties := objects[modemPath][voiceInterface]
	if voiceProperties == nil {
		voiceProperties = Properties{}
		objects[modemPath][voiceInterface] = voiceProperties
	}
	voiceProperties["Calls"] = dbus.MakeVariant(paths)
}

func (p *Provider) hydrateCallObject(ctx context.Context, operation string, objects ManagedObjects, path dbus.ObjectPath) (bool, error) {
	interfaces := objects[path]
	if _, found := interfaces[callInterface]; found {
		return true, nil
	}
	properties, found, err := p.readCallProperties(ctx, operation, path)
	if err != nil || !found {
		return false, err
	}
	if interfaces == nil {
		interfaces = Interfaces{}
		objects[path] = interfaces
	}
	interfaces[callInterface] = properties
	return true, nil
}

func (p *Provider) readCallProperties(
	ctx context.Context,
	operation string,
	path dbus.ObjectPath,
) (Properties, bool, error) {
	body, err := p.call(
		ctx,
		path,
		propertiesInterface+".GetAll",
		operation,
		"ModemManager failed to read a call",
		callInterface,
	)
	if err != nil {
		if operationError, ok := domain.AsOperationError(err); ok &&
			operationError.Code == domain.ErrorNotFound {
			return nil, false, nil
		}
		return nil, false, err
	}
	properties := Properties{}
	if err := dbus.Store(body, &properties); err != nil {
		return nil, false, domain.Internal(
			operation,
			"ModemManager call properties response was malformed",
			err,
		)
	}
	return properties, true, nil
}

func validCallPaths(
	operation string,
	paths []dbus.ObjectPath,
) ([]dbus.ObjectPath, error) {
	result := make([]dbus.ObjectPath, 0, len(paths))
	seen := make(map[dbus.ObjectPath]struct{}, len(paths))
	for _, path := range paths {
		if !validCallObject(path) {
			return nil, domain.Internal(
				operation,
				"ModemManager returned an invalid call object path",
				nil,
			)
		}
		if _, duplicate := seen[path]; duplicate {
			continue
		}
		seen[path] = struct{}{}
		result = append(result, path)
	}
	sort.Slice(result, func(i, j int) bool {
		return result[i] < result[j]
	})
	return result, nil
}

// Validate routes while the inventory still contains every physical modem.
// Once projected by line ID, ambiguous routes would be indistinguishable.
func retainRoutableCallModems(objects ManagedObjects) (map[dbus.ObjectPath]string, error) {
	physical := make(map[dbus.ObjectPath]string)
	counts := make(map[string]int)
	for path, interfaces := range objects {
		properties, modem := interfaces[modemInterface]
		if !modem {
			continue
		}
		var line domain.Line
		identifyModemLine(&line, properties)
		counts[line.ID]++
		if callModemBackend(interfaces) == "" {
			delete(objects, path)
			continue
		}
		physical[path] = line.ID
	}
	var err error
	for path, id := range physical {
		if !path.IsValid() || id == "" || counts[id] != 1 {
			err = errors.Join(err, fmt.Errorf("cannot uniquely route calls on modem %s (line %q)", path, id))
			delete(objects, path)
		}
	}
	return physical, err
}

func callModemBackend(interfaces Interfaces) callControlBackend {
	if _, voice := interfaces[voiceInterface]; voice {
		return callControlModemManager
	}
	revision, _ := stringProperty(interfaces[modemInterface], "Revision")
	if requiresQuectelPCMProbe(domain.Line{Revision: revision}) {
		return callControlQuectelAT
	}
	return ""
}

type callOwnerKey struct{}

type callOwner struct {
	identity  *instanceIDs
	watermark uint64
}

// Sample the lifecycle before the first epoch query. Addressing the unique
// destination also closes the gap between our last check and bus delivery.
func (p *Provider) bindCallOwner(ctx context.Context, operation string) (context.Context, callOwner, error) {
	watermark := p.callLifecycle.watermark()
	identity, err := p.resolveProviderIdentity(ctx, operation)
	if err != nil {
		return ctx, callOwner{}, err
	}
	_, destination, found := strings.Cut(identity.providerEpoch(), "/")
	if !found || !strings.HasPrefix(destination, ":") || !p.callLifecycle.validWatermark(watermark) {
		return ctx, callOwner{}, domain.Unavailable(operation, "ModemManager unique owner could not be confirmed", nil)
	}
	owner := callOwner{identity, watermark}
	ctx = context.WithValue(ctx, modemManagerDestinationKey{}, destination)
	return context.WithValue(ctx, callOwnerKey{}, owner), owner, nil
}

// terminationSnapshot requires current evidence for the target call.
func (p *Provider) terminationSnapshot(ctx context.Context, owner callOwner, operation, targetID string) (ParsedObjects, error) {
	identity, watermark := owner.identity, owner.watermark
	objects, err := p.managedObjects(ctx, operation)
	if err != nil {
		return ParsedObjects{}, err
	}

	physical, _ := retainRoutableCallModems(objects)
	if err := p.selectTerminationTarget(ctx, operation, objects, physical, identity, targetID); err != nil {
		return ParsedObjects{}, err
	}
	if _, err := p.hydrateReferencedSIMs(ctx, operation, objects); err != nil {
		return ParsedObjects{}, err
	}
	parsed := ParseManagedObjects(objects, identity)
	if !p.projectCallLifecycleForInventory(&parsed, watermark, p.now().UTC(), false, targetID) {
		return ParsedObjects{}, domain.Unavailable(operation, "ModemManager changed during the snapshot", nil)
	}
	p.projectVoiceCapabilities(ctx, operation, &parsed)
	var partialErr error
	for i := range parsed.Lines {
		line := &parsed.Lines[i]
		if err := p.refreshAuthoritativeATLineCalls(ctx, operation, &parsed, line); err != nil {
			removeProjectedATCalls(&parsed, line)
			partialErr = errors.Join(partialErr, fmt.Errorf("enumerate calls on modem %s: %w", parsed.LinePaths[line.ID], err))
		}
	}
	if identity.providerEpoch() != p.ids.providerEpoch() || !p.callLifecycle.validWatermark(watermark) {
		return ParsedObjects{}, domain.Unavailable(operation, "ModemManager changed during the snapshot", nil)
	}
	return parsed, partialErr
}

func (p *Provider) retainListedCallModems(ctx context.Context, operation string, objects ManagedObjects) error {
	// Reserve time for AT lines and the termination command.
	enumerationCtx, cancel := cleanupStepContext(ctx, 2)
	defer cancel()
	var result error
	paths := voiceModemPaths(objects)
	for i, path := range paths {
		lineCtx, cancel := cleanupStepContext(enumerationCtx, len(paths)-i)
		listed, err := p.readModemCallPaths(lineCtx, operation, objects, path)
		cancel()
		if err != nil {
			delete(objects, path)
			result = errors.Join(result, fmt.Errorf("enumerate calls on modem %s: %w", path, err))
			continue
		}
		setModemCallPaths(objects, path, listed)
	}
	return result
}

func (p *Provider) selectTerminationTarget(ctx context.Context, operation string, objects ManagedObjects, physical map[dbus.ObjectPath]string, identity *instanceIDs, callID string) error {
	owner, callPath, err := modemListingCall(objects, identity, operation, callID)
	if err != nil {
		return err
	}
	if owner == "" {
		// The cached ID only locates the modem. A fresh CLCC confirms the call.
		lineID := p.lineForATCall(callID)
		for path, id := range physical {
			if id == lineID && objects[path] != nil {
				owner = path
			}
		}
	}
	if owner == "" {
		// Some modems expose the association only through Voice.ListCalls.
		partialErr := p.retainListedCallModems(ctx, operation, objects)
		owner, callPath, err = modemListingCall(objects, identity, operation, callID)
		if err != nil {
			return err
		}
		if owner == "" {
			if partialErr != nil {
				return partialErr
			}
			return domain.NotFound(operation, "active call was not found")
		}
	}
	for path, interfaces := range objects {
		if _, modem := interfaces[modemInterface]; modem && path != owner {
			delete(objects, path)
		}
	}
	if callPath == "" {
		return nil // The AT target will be confirmed by CLCC.
	}
	if !validCallObject(callPath) {
		return domain.Internal(operation, "ModemManager returned an invalid call object path", nil)
	}
	lineCtx, cancel := cleanupStepContext(ctx, 1)
	defer cancel()
	found, err := p.hydrateCallObject(lineCtx, operation, objects, callPath)
	if err != nil {
		return err
	}
	if !found {
		return domain.NotFound(operation, "active call was not found")
	}
	setModemCallPaths(objects, owner, []dbus.ObjectPath{callPath})
	return nil
}

func modemListingCall(objects ManagedObjects, identity *instanceIDs, operation, targetID string) (dbus.ObjectPath, dbus.ObjectPath, error) {
	var owner, callPath dbus.ObjectPath
	for _, modem := range voiceModemPaths(objects) {
		paths, _ := objectPathValuesProperty(objects[modem][voiceInterface], "Calls")
		for _, path := range paths {
			if identity.callID(path) != targetID {
				continue
			}
			if owner != "" && owner != modem {
				return "", "", domain.Conflict(operation, "call is listed by multiple modems")
			}
			owner, callPath = modem, path
		}
	}
	return owner, callPath, nil
}
