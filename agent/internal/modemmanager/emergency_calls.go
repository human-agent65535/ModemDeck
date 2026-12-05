package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"sync"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

const (
	emergencyHangupOperation    = "emergency_hangup_all"
	emergencyEnumerationTimeout = 5 * time.Second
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
	_, result := retainRoutableCallModems(objects)
	// ListCalls can name an exported call even if Voice.Calls was absent.
	// Share those read-only objects; each worker hydrates only its own map.
	exportedCalls := ManagedObjects{}
	for path, interfaces := range objects {
		if properties, call := interfaces[callInterface]; call {
			exportedCalls[path] = Interfaces{callInterface: properties}
		}
	}

	var workers sync.WaitGroup
	var resultMu sync.Mutex
	var claimedCalls sync.Map // preserve one hangup per call object across modem lists
	for path, interfaces := range objects {
		if _, modem := interfaces[modemInterface]; !modem {
			continue
		}
		local := maps.Clone(exportedCalls)
		local[path] = interfaces
		workers.Go(func() {
			if err := p.emergencyHangupModem(ctx, owner, path, local, &claimedCalls, reason); err != nil {
				resultMu.Lock()
				result = errors.Join(result, fmt.Errorf("modem %s: %w", path, err))
				resultMu.Unlock()
			}
		})
	}
	workers.Wait()
	return result
}

func (p *Provider) emergencyHangupModem(
	ctx context.Context,
	owner callOwner,
	path dbus.ObjectPath,
	objects ManagedObjects,
	claimedCalls *sync.Map,
	reason string,
) error {
	var result error
	_, voice := objects[path][voiceInterface]
	if voice {
		enumCtx, cancel := context.WithTimeout(ctx, emergencyEnumerationTimeout)
		err := p.hydrateModemCalls(enumCtx, emergencyHangupOperation, objects, path, true)
		cancel()
		if err != nil {
			// Other calls in the exported list can still be readable.
			result = fmt.Errorf("enumerate calls: %w", err)
		}
	}
	if err := ctx.Err(); err != nil {
		return fmt.Errorf("enumerate calls: %w", err)
	}
	parsed := ParseManagedObjects(objects, owner.identity)
	if !p.projectCallLifecycleForLines(&parsed, owner.watermark, p.now().UTC(), false) {
		return errors.Join(result, domain.Unavailable(emergencyHangupOperation, "ModemManager changed during the snapshot", nil))
	}
	if !voice {
		return p.emergencyHangupATLine(ctx, parsed.Lines[0], path, reason)
	}
	for _, call := range parsed.Calls {
		if call.ID == "" || call.StateCode == callStateTerminated {
			continue
		}
		if _, claimed := claimedCalls.LoadOrStore(call.ID, struct{}{}); claimed {
			continue
		}
		commandCtx, cancel := context.WithTimeout(ctx, callTerminationCommandTimeout)
		err := p.terminateCallWithCleanup(commandCtx, ctx, emergencyHangupOperation, call, parsed)
		cancel()
		if err != nil && !errors.Is(err, domain.ErrForcedCallTermination) {
			result = errors.Join(result, fmt.Errorf("end ModemManager call %s: %w", call.ID, err))
			if ctx.Err() != nil {
				return result
			}
		}
	}
	return result
}

func (p *Provider) emergencyHangupATLine(
	ctx context.Context,
	line domain.Line,
	path dbus.ObjectPath,
	reason string,
) error {
	queryCtx, cancelQuery := context.WithTimeout(ctx, emergencyEnumerationTimeout)
	response, queryErr := p.commandATPath(
		queryCtx,
		path,
		emergencyHangupOperation,
		quectelCallListQuery,
	)
	cancelQuery()
	if err := ctx.Err(); err != nil {
		return fmt.Errorf("enumerate AT calls: %w", err)
	}
	if queryErr == nil {
		records, err := parseQuectelCLCC(response)
		if err != nil {
			queryErr = err
		} else if len(records) == 0 {
			return nil
		}
	}

	commandCtx, cancelCommand := context.WithTimeout(ctx, callTerminationCommandTimeout)
	_, hangupErr := p.commandATPath(
		commandCtx,
		path,
		emergencyHangupOperation,
		quectelHangupCall,
	)
	cancelCommand()
	if err := ctx.Err(); err != nil {
		return fmt.Errorf("AT hangup: %w", err)
	}
	if hangupErr == nil || errors.Is(hangupErr, context.DeadlineExceeded) {
		hangupErr = p.waitForATCallsToEnd(ctx, path)
		if err := ctx.Err(); err != nil {
			return fmt.Errorf("verify AT hangup: %w", err)
		}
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
	resetCtx, cancelReset := context.WithTimeout(ctx, forcedModemResetTimeout)
	defer cancelReset()
	_, resetErr := p.call(
		resetCtx,
		path,
		modemInterface+".Reset",
		emergencyHangupOperation,
		"ModemManager failed to reset a modem after emergency call cleanup",
	)
	if resetErr != nil {
		if err := ctx.Err(); err != nil {
			return fmt.Errorf("reset AT modem: %w", err)
		}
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
		callTerminationVerificationTimeout,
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

// Non-watchdog call snapshots share their remaining time between pending reads.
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
