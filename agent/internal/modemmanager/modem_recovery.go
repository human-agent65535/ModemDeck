package modemmanager

import (
	"context"
	"log/slog"
	"maps"
	"slices"
	"time"

	"github.com/godbus/dbus/v5"
)

const (
	sharedQueryTimeout    = 1500 * time.Millisecond
	modemRecoveryInterval = 5 * time.Second
	modemRecoveryTimeout  = 5 * time.Second
)

// sharedQuery bounds queries to one modem that every line waits for. A modem
// that does not answer them in time is not asked again, and the context comes
// back expired, until RunModemRecovery has an answer from it.
func (p *Provider) sharedQuery(ctx context.Context, path dbus.ObjectPath) (context.Context, func()) {
	if p.isSilent(path) {
		return context.WithTimeout(ctx, 0)
	}
	bounded, cancel := context.WithTimeout(ctx, sharedQueryTimeout)
	return bounded, func() {
		if bounded.Err() != nil && ctx.Err() == nil {
			p.setSilent(path, true)
		}
		cancel()
	}
}

func (p *Provider) isSilent(path dbus.ObjectPath) bool {
	p.recoveryMu.Lock()
	defer p.recoveryMu.Unlock()
	_, silent := p.silentModems[path]
	return silent
}

func (p *Provider) setSilent(path dbus.ObjectPath, silent bool) {
	p.recoveryMu.Lock()
	_, known := p.silentModems[path]
	if silent {
		p.silentModems[path] = struct{}{}
	} else {
		delete(p.silentModems, path)
	}
	p.recoveryMu.Unlock()
	switch {
	case silent && !known:
		slog.Warn("modem does not answer AT commands", "component", "modemmanager", "modem_path", path)
	case known && !silent:
		slog.Info("modem answers AT commands again", "component", "modemmanager", "modem_path", path)
	}
}

// RunModemRecovery asks the modems that stopped answering, and clears the lines
// that a handover could not clear, without making the other lines wait.
func (p *Provider) RunModemRecovery(ctx context.Context) {
	ticker := time.NewTicker(modemRecoveryInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			p.askSilentModems(ctx)
			p.retryHandover(ctx)
		}
	}
}

func (p *Provider) askSilentModems(ctx context.Context) {
	p.recoveryMu.Lock()
	paths := slices.Collect(maps.Keys(p.silentModems))
	p.recoveryMu.Unlock()
	for _, path := range paths {
		queryCtx, cancel := context.WithTimeout(ctx, modemRecoveryTimeout)
		_, err := p.readModemCalls(queryCtx, path, "modem_recovery")
		cancel()
		if unanswered(err) {
			continue
		}
		p.setSilent(path, false)
		p.publishChange()
	}
}
