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
	voiceProperties := objects[modemPath][voiceInterface]
	state, stateKnown := modemServiceHydrationState(objects[modemPath])
	if !cleanup && !stateKnown {
		return domain.Unavailable(
			operation,
			"ModemManager modem state is unavailable for call enumeration",
			nil,
		)
	}
	if !cleanup && state < modemStateEnabled {
		if voiceProperties == nil {
			voiceProperties = Properties{}
			objects[modemPath][voiceInterface] = voiceProperties
		}
		voiceProperties["Calls"] = dbus.MakeVariant([]dbus.ObjectPath{})
		return nil
	}
	listedPaths, known := objectPathValuesProperty(voiceProperties, "Calls")
	if !known {
		body, err := p.call(
			ctx,
			modemPath,
			voiceInterface+".ListCalls",
			operation,
			"ModemManager failed to list calls",
		)
		if err != nil {
			// A ready modem with an unreadable call list is not an empty
			// authoritative snapshot. Propagate the failure so the App keeps
			// its last committed call projection.
			return err
		}
		if err := dbus.Store(body, &listedPaths); err != nil {
			return domain.Internal(
				operation,
				"ModemManager call list response was malformed",
				err,
			)
		}
	}

	listedPaths, err := validCallPaths(operation, listedPaths)
	if err != nil {
		return err
	}
	hydratedPaths := make([]dbus.ObjectPath, 0, len(listedPaths))
	for _, callPath := range listedPaths {
		if interfaces, found := objects[callPath]; found {
			if _, found := interfaces[callInterface]; found {
				hydratedPaths = append(hydratedPaths, callPath)
				continue
			}
		}

		properties, found, err := p.readCallProperties(
			ctx,
			operation,
			callPath,
		)
		if err != nil {
			return err
		}
		if !found {
			continue
		}
		interfaces := objects[callPath]
		if interfaces == nil {
			interfaces = Interfaces{}
		}
		interfaces[callInterface] = properties
		objects[callPath] = interfaces
		hydratedPaths = append(hydratedPaths, callPath)
	}

	if cleanup && (!stateKnown || state <= 0) && len(hydratedPaths) == 0 {
		return domain.Unavailable(operation, "modem state cannot confirm an empty call list", nil)
	}

	if voiceProperties == nil {
		voiceProperties = Properties{}
		objects[modemPath][voiceInterface] = voiceProperties
	}
	voiceProperties["Calls"] = dbus.MakeVariant(hydratedPaths)
	return nil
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
		if !path.IsValid() ||
			!strings.HasPrefix(string(path), "/org/freedesktop/ModemManager1/Call/") {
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
		line.Revision, _ = stringProperty(properties, "Revision")
		if _, voice := interfaces[voiceInterface]; !voice && !requiresQuectelPCMProbe(line) {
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

// hydrateCleanupCalls records which call lists could not be verified while
// leaving time for every subsequent modem in the same cleanup round.
func (p *Provider) hydrateCleanupCalls(ctx context.Context, operation string, objects ManagedObjects) (failed []dbus.ObjectPath, partialErr error) {
	paths := voiceModemPaths(objects)
	for i, modemPath := range paths {
		lineCtx, cancel := cleanupStepContext(ctx, len(paths)-i)
		hydrateErr := p.hydrateModemCalls(lineCtx, operation, objects, modemPath, true)
		cancel()
		if hydrateErr != nil {
			failed = append(failed, modemPath)
			partialErr = errors.Join(
				partialErr,
				fmt.Errorf("enumerate calls on modem %s: %w", modemPath, hydrateErr),
			)
		}
	}
	return failed, partialErr
}

type callOwnerKey struct{}

type callOwner struct {
	identity    *instanceIDs
	destination string
	watermark   uint64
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
	owner := callOwner{identity, destination, watermark}
	return context.WithValue(ctx, callOwnerKey{}, owner), owner, nil
}

// CallsForLeaseCleanup returns confirmed calls even when some lines cannot be
// inspected. Any error keeps the lease pending until a later complete read.
func (p *Provider) CallsForLeaseCleanup(ctx context.Context) ([]domain.Call, error) {
	p.callMu.Lock()
	defer p.callMu.Unlock()
	const operation = "lease_call_cleanup"
	ctx, owner, err := p.bindCallOwner(ctx, operation)
	if err != nil {
		return nil, err
	}
	p.callLifecycle.beginLeaseRead()
	parsed, err := p.terminationSnapshot(ctx, owner, operation, "")
	changed, invalidated := p.callLifecycle.finishLeaseRead(owner, parsed)
	if invalidated != nil {
		// Without a reliable association all readable lines must be checked
		// again. Unreadable and absent paths are already pending.
		for _, path := range parsed.LinePaths {
			changed[path] = struct{}{}
		}
		err = errors.Join(err, invalidated)
	}
	for path := range changed {
		p.pendingLeaseModems[path] = struct{}{}
		err = errors.Join(err, fmt.Errorf("call inventory changed on modem %s during lease cleanup", path))
	}
	return parsed.Calls, err
}

// terminationSnapshot requires a fresh call list on the target line. With
// no target, return every confirmed call together with any inspection errors.
func (p *Provider) terminationSnapshot(ctx context.Context, owner callOwner, operation, targetID string) (ParsedObjects, error) {
	identity, watermark := owner.identity, owner.watermark
	objects, err := p.managedObjects(ctx, operation)
	if err != nil {
		return ParsedObjects{}, err
	}

	physical, routeErr := retainRoutableCallModems(objects)
	var partialErr error
	if targetID == "" {
		partialErr = errors.Join(routeErr, p.trackLeaseModems(physical), p.retainReadableCallModems(ctx, operation, objects))
	} else if err := p.selectCallModem(ctx, operation, objects, physical, identity, targetID); err != nil {
		return ParsedObjects{}, err
	} else if _, err := p.hydrateCleanupCalls(ctx, operation, objects); err != nil {
		return ParsedObjects{}, err
	} else if _, err := p.hydrateReferencedSIMs(ctx, operation, objects); err != nil {
		return ParsedObjects{}, err
	}
	parsed := ParseManagedObjects(objects, identity)
	if !p.projectCallLifecycleForLines(&parsed, watermark, p.now().UTC(), false) {
		return ParsedObjects{}, domain.Unavailable(operation, "ModemManager changed during the snapshot", nil)
	}
	p.projectVoiceCapabilities(ctx, operation, &parsed)
	verified := make(map[dbus.ObjectPath]bool)
	for i := range parsed.Lines {
		line := &parsed.Lines[i]
		lineCtx, cancel := ctx, func() {}
		if targetID == "" {
			lineCtx, cancel = cleanupStepContext(ctx, len(parsed.Lines)-i+1)
		}
		err := p.refreshAuthoritativeATLineCalls(lineCtx, operation, &parsed, line)
		cancel()
		if err != nil {
			// A cached AT lifecycle cannot authorize a hangup after CLCC failed.
			removeProjectedATCalls(&parsed, line)
			partialErr = errors.Join(partialErr, fmt.Errorf("enumerate calls on modem %s: %w", parsed.LinePaths[line.ID], err))
		} else if targetID == "" {
			verified[parsed.LinePaths[line.ID]] = true
		}
	}
	if identity.providerEpoch() != p.ids.providerEpoch() || !p.callLifecycle.validWatermark(watermark) {
		return ParsedObjects{}, domain.Unavailable(operation, "ModemManager changed during the snapshot", nil)
	}
	if targetID == "" {
		for _, call := range parsed.Calls {
			if call.StateCode != callStateTerminated {
				delete(verified, parsed.LinePaths[call.LineID])
			}
		}
		for path := range verified {
			delete(p.pendingLeaseModems, path)
		}
	}
	return parsed, partialErr
}

// Absence from a later inventory supplies no evidence about a modem whose
// previous read failed or whose calls were still active.
func (p *Provider) trackLeaseModems(physical map[dbus.ObjectPath]string) error {
	var err error
	for path := range p.pendingLeaseModems {
		if _, present := physical[path]; !present {
			err = errors.Join(err, fmt.Errorf("awaiting call state from missing modem %s", path))
		}
	}
	for path := range physical {
		p.pendingLeaseModems[path] = struct{}{}
	}
	return err
}

func (p *Provider) retainReadableCallModems(ctx context.Context, operation string, objects ManagedObjects) error {
	// Reserve time for AT lines and the termination command.
	enumerationCtx, cancel := cleanupStepContext(ctx, 2)
	defer cancel()
	failed, err := p.hydrateCleanupCalls(enumerationCtx, operation, objects)
	for _, modem := range failed {
		delete(objects, modem)
	}
	return err
}

func (p *Provider) selectCallModem(ctx context.Context, operation string, objects ManagedObjects, physical map[dbus.ObjectPath]string, identity *instanceIDs, callID string) error {
	owner, err := modemListingCall(objects, identity, operation, callID)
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
		partialErr := p.retainReadableCallModems(ctx, operation, objects)
		owner, err = modemListingCall(objects, identity, operation, callID)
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
	return nil
}

func modemListingCall(objects ManagedObjects, identity *instanceIDs, operation, targetID string) (dbus.ObjectPath, error) {
	var owner dbus.ObjectPath
	for _, modem := range voiceModemPaths(objects) {
		paths, _ := objectPathValuesProperty(objects[modem][voiceInterface], "Calls")
		for _, path := range paths {
			if identity.callID(path) != targetID {
				continue
			}
			if owner != "" && owner != modem {
				return "", domain.Conflict(operation, "call is listed by multiple modems")
			}
			owner = modem
		}
	}
	return owner, nil
}
