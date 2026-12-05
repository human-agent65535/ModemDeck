package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sort"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

const (
	emergencyHangupOperation    = "emergency_hangup_all"
	emergencyCallCleanupTimeout = 2 * time.Second
)

// EmergencyHangupAll is the watchdog's narrow fail-safe. It bypasses the
// application control lease, ends observable calls and can reset a modem
// when its hangup fails or termination cannot be verified.
func (p *Provider) EmergencyHangupAll(ctx context.Context, reason string) error {
	ctx = normalizeEmergencyContext(ctx)
	p.callMu.Lock()
	defer p.callMu.Unlock()

	ctx, owner, err := p.bindCallOwner(ctx, emergencyHangupOperation)
	if err != nil {
		return err
	}
	objects, err := p.managedObjects(ctx, emergencyHangupOperation)
	if err != nil {
		return err
	}
	enumerationStart := time.Now()
	enumerationCtx, cancelEnumeration := cleanupStepContext(ctx, 2)
	parsed, result := p.emergencySnapshot(enumerationCtx, owner, objects)
	cancelEnumeration()

	lineIndexes := make([]int, 0, len(parsed.Lines))
	for index := range parsed.Lines {
		line := parsed.Lines[index]
		if line.Capabilities.VoiceInterface || !requiresQuectelPCMProbe(line) {
			continue
		}
		lineIndexes = append(lineIndexes, index)
	}
	sort.Slice(lineIndexes, func(i, j int) bool {
		return parsed.Lines[lineIndexes[i]].ID < parsed.Lines[lineIndexes[j]].ID
	})
	calls := activeCallsForEmergency(parsed.Calls)
	workItems := len(calls) + len(lineIndexes)
	var reservedCommandTime time.Duration
	if deadline, ok := ctx.Deadline(); ok && len(calls) > 0 {
		// Enumeration can spend half the round. Size each normal hangup's
		// share from the time available before any modem was enumerated.
		reservedCommandTime = deadline.Sub(enumerationStart) / time.Duration(workItems) / 3
	}
	for i, call := range calls {
		if _, isATCall := parsed.ATCallLines[call.ID]; isATCall {
			continue
		}
		lineCtx, cancel := cleanupStepContext(ctx, workItems-i)
		lineDeadline, _ := lineCtx.Deadline()
		lineTime := time.Until(lineDeadline)
		commandTime := max(reservedCommandTime, lineTime/3)
		// Even a late start must leave room to verify and, if necessary, reset.
		commandTime = min(commandTime, lineTime-lineTime/3)
		commandCtx, cancelCommand := context.WithTimeout(lineCtx, commandTime)
		err := p.terminateCallWithCleanup(commandCtx, lineCtx, emergencyHangupOperation, call, parsed)
		cancelCommand()
		cancel()
		if err != nil && !errors.Is(err, domain.ErrForcedCallTermination) {
			result = errors.Join(result, fmt.Errorf("end ModemManager call %s: %w", call.ID, err))
		}
	}

	for i, index := range lineIndexes {
		line := parsed.Lines[index]
		path := parsed.LinePaths[line.ID]
		lineCtx, cancel := cleanupStepContext(ctx, len(lineIndexes)-i)
		err := p.emergencyHangupATLine(lineCtx, line, path, reason)
		cancel()
		if err != nil {
			result = errors.Join(result, err)
		}
	}
	return result
}

// emergencySnapshot keeps the calls of readable modems alongside enumeration
// errors so the watchdog can still clean up those calls and the AT-only lines.
func (p *Provider) emergencySnapshot(
	ctx context.Context,
	owner callOwner,
	objects ManagedObjects,
) (ParsedObjects, error) {
	_, routeErr := retainRoutableCallModems(objects)
	_, hydrateErr := p.hydrateCleanupCalls(ctx, emergencyHangupOperation, objects)
	partialErr := errors.Join(routeErr, hydrateErr)
	parsed := ParseManagedObjects(objects, owner.identity)
	if !p.projectCallLifecycleForLines(&parsed, owner.watermark, p.now().UTC(), false) {
		partialErr = errors.Join(
			partialErr,
			domain.Unavailable(emergencyHangupOperation, "ModemManager changed during the snapshot", nil),
		)
	}
	return parsed, partialErr
}

func (p *Provider) emergencyHangupATLine(
	ctx context.Context,
	line domain.Line,
	path dbus.ObjectPath,
	reason string,
) error {
	queryCtx, cancelQuery := cleanupStepContext(ctx, 4)
	response, queryErr := p.commandATPath(
		queryCtx,
		path,
		emergencyHangupOperation,
		quectelCallListQuery,
	)
	cancelQuery()
	if queryErr == nil {
		records, err := parseQuectelCLCC(response)
		if err != nil {
			queryErr = err
		} else if len(records) == 0 {
			return nil
		}
	}

	commandCtx, cancelCommand := cleanupStepContext(ctx, 3)
	_, hangupErr := p.commandATPath(
		commandCtx,
		path,
		emergencyHangupOperation,
		quectelHangupCall,
	)
	cancelCommand()
	if hangupErr == nil {
		verifyCtx, cancelVerify := cleanupStepContext(ctx, 2)
		hangupErr = p.waitForATCallsToEnd(verifyCtx, path)
		cancelVerify()
	}
	if hangupErr == nil {
		slog.Warn(
			"AT calls ended by hardware watchdog",
			"component", "call_watchdog",
			"line_id", line.ID,
			"reason", reason,
		)
		return nil
	}

	cause := errors.Join(queryErr, hangupErr)
	slog.Error(
		"AT call cleanup failed; resetting modem",
		"component", "call_watchdog",
		"line_id", line.ID,
		"reason", reason,
		"error", cause,
	)
	_, resetErr := p.call(
		ctx,
		path,
		modemInterface+".Reset",
		emergencyHangupOperation,
		"ModemManager failed to reset a modem after emergency call cleanup",
	)
	if resetErr != nil {
		return fmt.Errorf(
			"end AT calls on line %s and reset modem: %w",
			line.ID,
			errors.Join(cause, resetErr),
		)
	}
	return nil
}

func (p *Provider) waitForATCallsToEnd(
	ctx context.Context,
	path dbus.ObjectPath,
) error {
	verifyContext, cancel := context.WithTimeout(
		ctx,
		emergencyCallCleanupTimeout,
	)
	defer cancel()

	for {
		response, err := p.commandATPath(
			verifyContext,
			path,
			emergencyHangupOperation,
			quectelCallListQuery,
		)
		if err == nil {
			records, decodeErr := parseQuectelCLCC(response)
			if decodeErr == nil && len(records) == 0 {
				return nil
			}
			if decodeErr != nil {
				err = decodeErr
			}
		}
		timer := time.NewTimer(callTerminationObservationInterval)
		select {
		case <-verifyContext.Done():
			timer.Stop()
			if err != nil {
				return err
			}
			return errors.New("AT calls remained active after emergency hangup")
		case <-timer.C:
		}
	}
}

func activeCallsForEmergency(calls []domain.Call) []domain.Call {
	active := make([]domain.Call, 0, len(calls))
	for _, call := range calls {
		if call.ID == "" || call.StateCode == callStateTerminated {
			continue
		}
		active = append(active, call)
	}
	sort.Slice(active, func(i, j int) bool {
		return active[i].ID < active[j].ID
	})
	return active
}

// Divide the remaining time between pending steps. A quick step leaves its
// unused budget available to the following ones.
func cleanupStepContext(ctx context.Context, remaining int) (context.Context, context.CancelFunc) {
	if deadline, ok := ctx.Deadline(); ok {
		return context.WithTimeout(ctx, time.Until(deadline)/time.Duration(remaining))
	}
	return context.WithTimeout(ctx, callTerminationCommandTimeout)
}

func normalizeEmergencyContext(ctx context.Context) context.Context {
	if ctx == nil {
		return context.Background()
	}
	return ctx
}
