package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"time"

	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

const (
	callTerminationObservationInterval = 200 * time.Millisecond
	callTerminationVerificationTimeout = 2 * time.Second
	callTerminationCommandTimeout      = 5 * time.Second
	forcedModemResetTimeout            = 10 * time.Second
)

func detachedTimeoutContext(
	ctx context.Context,
	timeout time.Duration,
) (context.Context, context.CancelFunc) {
	parent := context.Background()
	if ctx != nil {
		parent = context.WithoutCancel(ctx)
	}
	return context.WithTimeout(parent, timeout)
}

func (p *Provider) verifyCallTerminated(
	ctx context.Context,
	operation string,
	call domain.Call,
	parsed ParsedObjects,
	acknowledged bool,
) error {
	verifyContext, cancelVerify := context.WithTimeout(ctx, callTerminationVerificationTimeout)
	defer cancelVerify()

	var lastObservationErr error
	for {
		terminated, err := p.observeCallTermination(
			verifyContext,
			operation,
			call,
			parsed,
			acknowledged,
		)
		if terminated {
			return nil
		}
		if err != nil {
			lastObservationErr = err
		}

		timer := time.NewTimer(callTerminationObservationInterval)
		select {
		case <-verifyContext.Done():
			timer.Stop()
			if lastObservationErr != nil {
				return lastObservationErr
			}
			return errors.New("the call remained active after the termination command")
		case <-timer.C:
		}
	}
}

func (p *Provider) observeCallTermination(
	ctx context.Context,
	operation string,
	call domain.Call,
	parsed ParsedObjects,
	acknowledged bool,
) (bool, error) {
	if lineID, isATCall := parsed.ATCallLines[call.ID]; isATCall {
		line, found := findLine(parsed.Lines, lineID)
		path := parsed.LinePaths[lineID]
		if !found || !path.IsValid() {
			return false, errors.New("the AT call line is unavailable")
		}
		response, err := p.commandATPath(
			ctx,
			path,
			operation,
			quectelCallListQuery,
		)
		if err != nil {
			return false, fmt.Errorf("verify AT call termination: %w", err)
		}
		records, err := parseQuectelCLCC(response)
		if err != nil {
			return false, fmt.Errorf("verify AT call termination state: %w", err)
		}
		state := ParsedObjects{ATCallLines: make(map[string]string)}
		p.projectKnownATCalls(&state, &line, records, true)
		current, found := findCall(state.Calls, call.ID)
		return !found || current.StateCode == callStateTerminated, nil
	}

	// ModemManager marks a call terminated before it looks at the result of the
	// hangup command (1.24.0, mm-base-call.c, handle_hangup_ready), so after a
	// failed command only the modem's own list shows whether the call ended.
	if !acknowledged {
		records, err := p.readModemCalls(ctx, parsed.LinePaths[call.LineID], operation)
		if err != nil {
			return false, fmt.Errorf("verify call termination on the modem: %w", err)
		}
		return !slices.ContainsFunc(records, func(record atCallRecord) bool {
			return record.direction == call.Direction &&
				isRinging(record.stateCode) == isRinging(call.StateCode) &&
				sameNumberTail(record.number, call.Number)
		}), nil
	}

	// Only the target call object is read: an unrelated modem whose state
	// cannot be read must not make this call look unterminated.
	callPath := parsed.CallPaths[call.ID]
	if !callPath.IsValid() {
		return false, errors.New("the ModemManager call path is unavailable")
	}
	properties, found, err := p.readCallProperties(ctx, operation, callPath)
	if err != nil {
		return false, fmt.Errorf("verify ModemManager call termination: %w", err)
	}
	if !found {
		return true, nil
	}
	state, known := int32Property(properties, "State")
	if !known {
		return false, errors.New("verify ModemManager call termination: the call state is unavailable")
	}
	return state == callStateTerminated, nil
}

// isRinging tells a ringing or waiting call from an answered one.
func isRinging(stateCode int32) bool {
	return stateCode == 3 || stateCode == 6
}

// sameNumberTail compares the digits both numbers end with, because a network
// can report +81 80... as 080.... A withheld number matches any other.
func sameNumberTail(left, right string) bool {
	digits := func(char rune) rune {
		if char < '0' || char > '9' {
			return -1
		}
		return char
	}
	left, right = strings.Map(digits, left), strings.Map(digits, right)
	tail := min(len(left), len(right), 8)
	return left[len(left)-tail:] == right[len(right)-tail:]
}

func (p *Provider) terminateCall(
	ctx context.Context,
	operation string,
	call domain.Call,
	parsed ParsedObjects,
) error {
	commandCtx, cancel := detachedTimeoutContext(ctx, callTerminationCommandTimeout)
	defer cancel()
	return p.terminateCallWithCleanup(commandCtx, context.WithoutCancel(ctx), operation, call, parsed)
}

// User commands finish verification and recovery even after their command
// timeout. The watchdog bounds both phases by the same cleanup deadline.
func (p *Provider) terminateCallWithCleanup(
	ctx, cleanupCtx context.Context,
	operation string,
	call domain.Call,
	parsed ParsedObjects,
) error {
	var commandErr error
	if lineID, isATCall := parsed.ATCallLines[call.ID]; isATCall {
		command := quectelHangupCall
		if call.StateCode == 6 {
			command = quectelRejectWaitingCall
		}
		_, commandErr = p.commandATPath(
			ctx,
			parsed.LinePaths[lineID],
			operation,
			command,
		)
	} else {
		_, commandErr = p.call(
			ctx,
			parsed.CallPaths[call.ID],
			callInterface+".Hangup",
			operation,
			"ModemManager failed to terminate the call",
		)
	}
	if err := cleanupCtx.Err(); err != nil {
		return fmt.Errorf("hangup: %w", err)
	}
	if err := p.verifyCallTerminated(cleanupCtx, operation, call, parsed, commandErr == nil); err != nil {
		err = errors.Join(commandErr, err)
		if call.StateCode == 6 {
			// A reset would cut off the conversation this call waits behind.
			return domain.VerificationFailed(operation, "the waiting call could not be ended", err)
		}
		return p.forceTerminateCall(cleanupCtx, operation, call, parsed, err)
	}

	p.publishChange()
	return nil
}

func (p *Provider) forceTerminateCall(
	ctx context.Context,
	operation string,
	call domain.Call,
	parsed ParsedObjects,
	hangupErr error,
) error {
	if err := ctx.Err(); err != nil {
		return fmt.Errorf("verify call termination: %w", err)
	}
	modemPath := parsed.LinePaths[call.LineID]
	if !modemPath.IsValid() {
		pathErr := errors.New("the call modem path is unavailable")
		slog.Error(
			"call hangup failed and forced modem reset was unavailable",
			"component", "call_safety",
			"call_id", call.ID,
			"line_id", call.LineID,
			"hangup_error", hangupErr,
			"reset_error", pathErr,
		)
		return domain.Internal(
			operation,
			"call hangup failed and the modem could not be reset",
			errors.Join(hangupErr, pathErr),
		)
	}

	slog.Error(
		"call hangup failed; forcing modem reset",
		"component", "call_safety",
		"call_id", call.ID,
		"line_id", call.LineID,
		"hangup_error", hangupErr,
	)
	resetContext, cancelReset := context.WithTimeout(
		ctx,
		forcedModemResetTimeout,
	)
	defer cancelReset()
	_, resetErr := p.call(
		resetContext,
		modemPath,
		modemInterface+".Reset",
		operation,
		"ModemManager failed to force-reset the modem after a call hangup failure",
	)
	if resetErr != nil {
		slog.Error(
			"forced modem reset after call hangup failure also failed",
			"component", "call_safety",
			"call_id", call.ID,
			"line_id", call.LineID,
			"hangup_error", hangupErr,
			"reset_error", resetErr,
		)
		if err := ctx.Err(); err != nil {
			return fmt.Errorf("reset modem: %w", err)
		}
		return domain.Internal(
			operation,
			"call hangup and forced modem reset both failed",
			errors.Join(hangupErr, resetErr),
		)
	}

	if line, found := findLine(parsed.Lines, call.LineID); found {
		p.deleteVoiceProbe(voiceProbeKey(parsed.ids, line, modemPath))
	}
	p.clearLineCallRuntime(call.LineID)
	p.publishChange()
	slog.Error(
		"modem reset forced after call hangup failure",
		"component", "call_safety",
		"call_id", call.ID,
		"line_id", call.LineID,
	)
	return domain.VerificationFailed(
		operation,
		"call hangup failed; the modem was reset to force termination",
		errors.Join(hangupErr, domain.ErrForcedCallTermination),
	)
}

func (p *Provider) clearLineCallRuntime(lineID string) {
	p.atCallStateMu.Lock()
	delete(p.atCalls, lineID)
	delete(p.atPendingCalls, lineID)
	p.atCallStateMu.Unlock()
}
