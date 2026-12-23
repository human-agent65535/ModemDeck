package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

const leaseHandoverOperation = "lease_call_cleanup"

func (p *Provider) ClearCallsForHandover(ctx context.Context, commandTimeout time.Duration) error {
	if err := p.requireCaller(ctx, leaseHandoverOperation); err != nil {
		return err
	}
	p.callMu.Lock()
	defer p.callMu.Unlock()

	inventoryCtx, cancel := context.WithTimeout(ctx, commandTimeout)
	defer cancel()
	owner, err := resolveModemManagerOwner(inventoryCtx, p.caller)
	if err != nil {
		return mapCallError(leaseHandoverOperation, "failed to resolve the ModemManager D-Bus owner", err)
	}
	if !strings.HasPrefix(owner, ":") {
		return domain.Unavailable(leaseHandoverOperation, "ModemManager did not return a unique owner", nil)
	}
	ctx = context.WithValue(ctx, modemManagerDestinationKey{}, owner)
	objects, err := p.managedObjects(context.WithValue(inventoryCtx, modemManagerDestinationKey{}, owner), leaseHandoverOperation)
	cancel()
	if err != nil {
		return err
	}

	var workers sync.WaitGroup
	var resultMu sync.Mutex
	var result error
	for path, interfaces := range objects {
		if _, modem := interfaces[modemInterface]; !modem {
			continue
		}
		backend := callModemBackend(interfaces)
		if backend == "" {
			continue
		}
		workers.Go(func() {
			if err := p.clearModemCallsForHandover(ctx, path, interfaces[modemInterface], backend, commandTimeout); err != nil {
				resultMu.Lock()
				result = errors.Join(result, fmt.Errorf("modem %s: %w", path, err))
				resultMu.Unlock()
			}
		})
	}
	workers.Wait()
	if result != nil {
		return domain.Internal(leaseHandoverOperation, result.Error(), result)
	}
	return nil
}

func (p *Provider) clearModemCallsForHandover(ctx context.Context, path dbus.ObjectPath, modem Properties, backend callControlBackend, commandTimeout time.Duration) error {
	active, err := p.readHandoverCalls(ctx, path, commandTimeout)
	if err != nil {
		return fmt.Errorf("read calls: %w", err)
	}
	if active {
		hangupCtx, cancel := context.WithTimeout(ctx, commandTimeout)
		if backend == callControlModemManager {
			_, err = p.call(hangupCtx, path, voiceInterface+".HangupAll", leaseHandoverOperation, "ModemManager failed to hang up all calls")
		} else {
			_, err = p.commandATPath(hangupCtx, path, leaseHandoverOperation, quectelHangupCall)
		}
		cancel()
		if err != nil {
			return fmt.Errorf("hang up calls: %w", err)
		}

		active, err = p.readHandoverCalls(ctx, path, commandTimeout)
		if err != nil {
			return fmt.Errorf("verify hangup: %w", err)
		}
		if active {
			return errors.New("calls remain after hangup")
		}
	}

	if backend == callControlQuectelAT {
		var line domain.Line
		identifyModemLine(&line, modem)
		p.clearLineCallRuntime(line.ID)
	}
	return nil
}

func (p *Provider) readHandoverCalls(ctx context.Context, path dbus.ObjectPath, commandTimeout time.Duration) (bool, error) {
	queryCtx, cancel := context.WithTimeout(ctx, commandTimeout)
	defer cancel()
	records, err := p.readModemCalls(queryCtx, path, leaseHandoverOperation)
	return len(records) > 0, err
}

// readModemCalls reads the modem's own call list. Its data records are not
// calls.
func (p *Provider) readModemCalls(ctx context.Context, path dbus.ObjectPath, operation string) ([]atCallRecord, error) {
	response, err := p.commandATPath(ctx, path, operation, quectelCallListQuery)
	if err != nil {
		return nil, err
	}
	records, err := parseQuectelCLCCRecords(response, true)
	if err != nil {
		return nil, err
	}
	return slices.DeleteFunc(records, func(record atCallRecord) bool {
		return record.mode == 1 || record.mode == 2
	}), nil
}
