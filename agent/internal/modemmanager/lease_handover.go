package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

const (
	leaseHandoverOperation = "lease_call_cleanup"
	handoverRetryInterval  = 5 * time.Second
	handoverRetryTimeout   = 5 * time.Second
)

type handoverModem struct {
	lineID  string
	path    dbus.ObjectPath
	backend callControlBackend
}

// ClearCallsForHandover ends the calls on every modem. A line that could not be
// cleared takes no new calls until RunHandoverRetry has cleared it; the other
// lines do not wait for it.
func (p *Provider) ClearCallsForHandover(ctx context.Context, commandTimeout time.Duration) error {
	if err := p.requireCaller(ctx, leaseHandoverOperation); err != nil {
		return err
	}
	p.callMu.Lock()
	defer p.callMu.Unlock()

	ctx, modems, err := p.handoverModems(ctx, commandTimeout)
	if err != nil {
		return err
	}
	var workers sync.WaitGroup
	for _, modem := range modems {
		workers.Go(func() {
			p.handOverModem(ctx, modem, commandTimeout)
		})
	}
	workers.Wait()
	return nil
}

func (p *Provider) RunHandoverRetry(ctx context.Context) {
	ticker := time.NewTicker(handoverRetryInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			p.retryHandover(ctx)
		}
	}
}

func (p *Provider) retryHandover(ctx context.Context) {
	if len(p.linesHeldBack()) == 0 {
		return
	}
	ctx, modems, err := p.handoverModems(ctx, handoverRetryTimeout)
	if err != nil {
		slog.Debug("list modems to clear", "component", "modemmanager", "error", err)
		return
	}
	for _, modem := range modems {
		if _, held := p.linesHeldBack()[modem.lineID]; !held {
			continue
		}
		// Commands on the other lines wait for callMu, so a modem that stays
		// silent is not waited for while holding it.
		if _, err := p.readHandoverCalls(ctx, modem.path, handoverRetryTimeout); err != nil {
			slog.Debug("read calls to clear", "component", "modemmanager", "line_id", modem.lineID, "error", err)
			continue
		}
		p.callMu.Lock()
		p.handOverModem(ctx, modem, handoverRetryTimeout)
		p.callMu.Unlock()
	}
}

// handoverModems lists the modems that can carry calls. The returned context
// binds every command to the ModemManager process they were listed by.
func (p *Provider) handoverModems(ctx context.Context, timeout time.Duration) (context.Context, []handoverModem, error) {
	inventoryCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	owner, err := resolveModemManagerOwner(inventoryCtx, p.caller)
	if err != nil {
		return ctx, nil, mapCallError(leaseHandoverOperation, "failed to resolve the ModemManager D-Bus owner", err)
	}
	if !strings.HasPrefix(owner, ":") {
		return ctx, nil, domain.Unavailable(leaseHandoverOperation, "ModemManager did not return a unique owner", nil)
	}
	objects, err := p.managedObjects(context.WithValue(inventoryCtx, modemManagerDestinationKey{}, owner), leaseHandoverOperation)
	if err != nil {
		return ctx, nil, err
	}
	var modems []handoverModem
	for path, interfaces := range objects {
		properties, found := interfaces[modemInterface]
		if !found {
			continue
		}
		backend := callModemBackend(interfaces)
		if backend == "" {
			continue
		}
		var line domain.Line
		identifyModemLine(&line, properties)
		modems = append(modems, handoverModem{lineID: line.ID, path: path, backend: backend})
	}
	return context.WithValue(ctx, modemManagerDestinationKey{}, owner), modems, nil
}

// handOverModem clears one modem and decides whether its line takes new calls.
func (p *Provider) handOverModem(ctx context.Context, modem handoverModem, commandTimeout time.Duration) {
	err := p.clearModemCallsForHandover(ctx, modem, commandTimeout)
	p.handoverMu.Lock()
	_, held := p.heldBackLines[modem.lineID]
	if err != nil {
		p.heldBackLines[modem.lineID] = struct{}{}
	} else {
		delete(p.heldBackLines, modem.lineID)
	}
	p.handoverMu.Unlock()
	if held == (err != nil) {
		return
	}
	if err != nil {
		slog.Error(
			"calls could not be cleared; the line takes no new calls until they are",
			"component", "modemmanager",
			"line_id", modem.lineID,
			"modem_path", modem.path,
			"error", err,
		)
	} else {
		slog.Info("line cleared; it takes calls again", "component", "modemmanager", "line_id", modem.lineID)
	}
	p.publishChange()
}

func (p *Provider) linesHeldBack() map[string]struct{} {
	p.handoverMu.Lock()
	defer p.handoverMu.Unlock()
	return maps.Clone(p.heldBackLines)
}

func (p *Provider) clearModemCallsForHandover(ctx context.Context, modem handoverModem, commandTimeout time.Duration) error {
	active, err := p.readHandoverCalls(ctx, modem.path, commandTimeout)
	if err != nil {
		return fmt.Errorf("read calls: %w", err)
	}
	if active {
		hangupCtx, cancel := context.WithTimeout(ctx, commandTimeout)
		if modem.backend == callControlModemManager {
			_, err = p.call(hangupCtx, modem.path, voiceInterface+".HangupAll", leaseHandoverOperation, "ModemManager failed to hang up all calls")
		} else {
			_, err = p.commandATPath(hangupCtx, modem.path, leaseHandoverOperation, quectelHangupCall)
		}
		cancel()
		if err != nil {
			return fmt.Errorf("hang up calls: %w", err)
		}

		active, err = p.readHandoverCalls(ctx, modem.path, commandTimeout)
		if err != nil {
			return fmt.Errorf("verify hangup: %w", err)
		}
		if active {
			return errors.New("calls remain after hangup")
		}
	}

	if modem.backend == callControlQuectelAT && p.hasATLineActivity(modem.lineID) {
		p.clearLineCallRuntime(modem.lineID)
		p.publishChange()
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
