package modemmanager

import (
	"context"
	"log/slog"
	"time"
)

const (
	dataRecoveryInterval = 15 * time.Second
	dataRecoveryTimeout  = 20 * time.Second
	// dataRecoveryPause is how long a network that refused a connection is left
	// alone before the next attempt.
	dataRecoveryPause = 2 * time.Minute
)

// RunDataRecovery connects mobile data again where the user left it on: after a
// lost connection, a restart, or airplane mode.
func (p *Provider) RunDataRecovery(ctx context.Context) {
	ticker := time.NewTicker(dataRecoveryInterval)
	defer ticker.Stop()
	pausedUntil := make(map[string]time.Time)
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			p.recoverData(ctx, pausedUntil)
		}
	}
}

func (p *Provider) recoverData(ctx context.Context, pausedUntil map[string]time.Time) {
	if !p.ownedBearers.wantsAnyData() {
		return
	}
	lines, err := p.linesMissingData(ctx)
	if err != nil {
		slog.Warn("mobile data could not be checked", "component", "modemmanager", "error", err)
		return
	}
	for lineID := range lines {
		if p.now().Before(pausedUntil[lineID]) {
			continue
		}
		attemptContext, cancel := context.WithTimeout(ctx, dataRecoveryTimeout)
		connected, err := p.reconnectData(attemptContext, lineID)
		cancel()
		if err != nil {
			pausedUntil[lineID] = p.now().Add(dataRecoveryPause)
			slog.Warn("mobile data could not be connected again", "component", "modemmanager", "line_id", lineID, "error", err)
		} else if connected {
			slog.Info("mobile data connected again", "component", "modemmanager", "line_id", lineID)
		}
	}
}

// linesMissingData returns the settings for each line that is registered without
// any connection, although its SIM should have one. A line that is searching for
// networks is left alone until it is done.
func (p *Provider) linesMissingData(ctx context.Context) (map[string]wantedData, error) {
	const operation = "recover_data"
	identity, err := p.resolveProviderIdentity(ctx, operation)
	if err != nil {
		return nil, err
	}
	objects, err := p.managedObjects(ctx, operation)
	if err != nil {
		return nil, err
	}
	objects, err = p.hydrateReferencedSIMs(ctx, operation, objects)
	if err != nil {
		return nil, err
	}
	lines := make(map[string]wantedData)
	for _, line := range ParseManagedObjects(objects, identity).Lines {
		data, wanted := p.ownedBearers.wantsData(line.SIMIdentifier)
		if wanted && line.StateCode == modemStateRegistered && !p.networkOperationRunning(line.ID) {
			lines[line.ID] = data
		}
	}
	return lines, nil
}

// reconnectData leaves a line alone while it is in a call: a modem may drop the
// call when it starts a data connection.
func (p *Provider) reconnectData(ctx context.Context, lineID string) (bool, error) {
	const operation = "recover_data"
	p.configMu.Lock()
	defer p.configMu.Unlock()
	// The user may have changed something while this waited.
	lines, err := p.linesMissingData(ctx)
	if err != nil {
		return false, err
	}
	data, missing := lines[lineID]
	if !missing {
		return false, nil
	}
	current, _, modemPath, err := p.readDeviceConfiguration(ctx, lineID, operation)
	if err != nil {
		return false, err
	}
	p.callMu.Lock()
	inCall, err := p.lineInCallLocked(ctx, operation, lineID)
	p.callMu.Unlock()
	if err != nil || inCall {
		return false, err
	}
	_, err = p.connectData(ctx, current, modemPath, data.APN, data.IPFamily)
	return err == nil, err
}
