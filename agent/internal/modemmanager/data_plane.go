package modemmanager

import (
	"context"
	"sync"

	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

// DataPlane configures the kernel side of a connected ModemManager bearer.
// ModemManager remains the sole modem control plane; implementations must only
// mutate network state owned by the supplied stable line ID.
type DataPlane interface {
	Configure(context.Context, string, domain.DataConnection) error
	Release(context.Context, string) error
	OwnedLines() []string
	// NameServers returns the DNS servers from the line's current leases.
	NameServers(string) []string
}

type USBRecovery interface {
	Capability(string) domain.FeatureCapability
	Reset(context.Context, string) error
}

type QDC507VoiceRuntime interface {
	Status(domain.Line) domain.QDC507VoiceRuntimeStatus
}

type QDC507USBProvisioner interface {
	Ensure(context.Context, domain.Line) (bool, error)
}

type Options struct {
	DataPlane            DataPlane
	BearerStateFile      string
	RadioStateFile       string
	USBRecovery          USBRecovery
	QDC507VoiceRuntime   QDC507VoiceRuntime
	QDC507USBProvisioner QDC507USBProvisioner
}

type noopDataPlane struct{}

func (noopDataPlane) Configure(context.Context, string, domain.DataConnection) error {
	return nil
}

func (noopDataPlane) Release(context.Context, string) error {
	return nil
}

func (noopDataPlane) OwnedLines() []string {
	return nil
}

func (noopDataPlane) NameServers(string) []string {
	return nil
}

// dataPlaneFailures holds the lines whose network state could not be restored
// at startup. A failed line stays in the network status until a later
// Configure or Release of that line succeeds.
type dataPlaneFailures struct {
	mu     sync.Mutex
	byLine map[string]string
}

func newDataPlaneFailures() *dataPlaneFailures {
	return &dataPlaneFailures{byLine: make(map[string]string)}
}

func (failures *dataPlaneFailures) record(lineID string, err error) {
	failures.mu.Lock()
	defer failures.mu.Unlock()
	failures.byLine[lineID] = err.Error()
}

func (failures *dataPlaneFailures) clear(lineID string) {
	failures.mu.Lock()
	defer failures.mu.Unlock()
	delete(failures.byLine, lineID)
}

func (failures *dataPlaneFailures) get(lineID string) string {
	failures.mu.Lock()
	defer failures.mu.Unlock()
	return failures.byLine[lineID]
}

// failureClearingDataPlane clears a line's recorded restoration failure once
// the line's network state is configured or released successfully.
type failureClearingDataPlane struct {
	DataPlane
	failures *dataPlaneFailures
}

func (dataPlane failureClearingDataPlane) Configure(
	ctx context.Context,
	lineID string,
	connection domain.DataConnection,
) error {
	if err := dataPlane.DataPlane.Configure(ctx, lineID, connection); err != nil {
		return err
	}
	dataPlane.failures.clear(lineID)
	return nil
}

func (dataPlane failureClearingDataPlane) Release(ctx context.Context, lineID string) error {
	if err := dataPlane.DataPlane.Release(ctx, lineID); err != nil {
		return err
	}
	dataPlane.failures.clear(lineID)
	return nil
}
