package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"testing"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

type lineFailingDataPlane struct {
	mu            sync.Mutex
	configureErrs map[string]error
	configured    []string
}

func (dataPlane *lineFailingDataPlane) Configure(
	_ context.Context,
	lineID string,
	_ domain.DataConnection,
) error {
	dataPlane.mu.Lock()
	defer dataPlane.mu.Unlock()
	if err := dataPlane.configureErrs[lineID]; err != nil {
		return err
	}
	dataPlane.configured = append(dataPlane.configured, lineID)
	return nil
}

func (dataPlane *lineFailingDataPlane) Release(context.Context, string) error {
	return nil
}

func (dataPlane *lineFailingDataPlane) OwnedLines() []string {
	return nil
}

func (dataPlane *lineFailingDataPlane) NameServers(string) []string {
	return nil
}

func (dataPlane *lineFailingDataPlane) succeedFor(lineID string) {
	dataPlane.mu.Lock()
	defer dataPlane.mu.Unlock()
	delete(dataPlane.configureErrs, lineID)
}

func (dataPlane *lineFailingDataPlane) configuredLines() []string {
	dataPlane.mu.Lock()
	defer dataPlane.mu.Unlock()
	return append([]string(nil), dataPlane.configured...)
}

// newTwoLineDataPlaneProvider returns a provider whose two lines each own a
// connected bearer, with the first line's host network state failing.
func newTwoLineDataPlaneProvider(
	t *testing.T,
) (*Provider, *lineFailingDataPlane, string, string) {
	t.Helper()
	objects := multipleConfigurationObjects(2)
	bearerPaths := make([]dbus.ObjectPath, 2)
	for index := range bearerPaths {
		bearerPaths[index] = dbus.ObjectPath(
			fmt.Sprintf("/org/freedesktop/ModemManager1/Bearer/%d", index+10),
		)
		objects[bearerPaths[index]] = Interfaces{
			bearerInterface: testBearerProperties(
				true,
				"internet.example",
				domain.APNTypeDefault,
				bearerIPFamilyIPv4,
			),
		}
	}
	caller := &configurationCaller{objects: objects}
	dataPlane := &lineFailingDataPlane{configureErrs: make(map[string]error)}
	provider, err := newProviderWithOptions(
		caller,
		newInstanceIDsForTest("boot-test"),
		Options{DataPlane: dataPlane},
	)
	if err != nil {
		t.Fatalf("newProviderWithOptions() error = %v", err)
	}
	parsed := ParseManagedObjects(objects, provider.ids)
	if len(parsed.Lines) != 2 {
		t.Fatalf("lines = %d, want 2", len(parsed.Lines))
	}
	for index, line := range parsed.Lines {
		if err := provider.ownedBearers.put(ownedBearer{
			LineID:        line.ID,
			ProviderEpoch: provider.ids.providerEpoch(),
			ModemPath:     parsed.LinePaths[line.ID],
			BearerPath:    bearerPaths[index],
			APN:           "internet.example",
			IPFamily:      bearerIPFamilyIPv4,
		}); err != nil {
			t.Fatalf("put owned bearer: %v", err)
		}
	}
	failedLine, healthyLine := parsed.Lines[0].ID, parsed.Lines[1].ID
	dataPlane.configureErrs[failedLine] = errors.New("fixture DHCP timeout")
	return provider, dataPlane, failedLine, healthyLine
}

func networkConfigurationFor(
	t *testing.T,
	provider *Provider,
	lineID string,
) domain.LineNetworkConfiguration {
	t.Helper()
	configurations, err := provider.NetworkConfigurations(context.Background())
	if err != nil {
		t.Fatalf("NetworkConfigurations() error = %v", err)
	}
	for _, configuration := range configurations {
		if configuration.LineID == lineID {
			return configuration
		}
	}
	t.Fatalf("line %s missing from network configurations", lineID)
	return domain.LineNetworkConfiguration{}
}

func TestReconcileDataPlaneIsolatesOneLineFailure(t *testing.T) {
	t.Parallel()
	provider, dataPlane, failedLine, healthyLine := newTwoLineDataPlaneProvider(t)

	if err := provider.ReconcileDataPlane(context.Background()); err != nil {
		t.Fatalf("ReconcileDataPlane() error = %v", err)
	}
	if configured := dataPlane.configuredLines(); len(configured) != 1 ||
		configured[0] != healthyLine {
		t.Fatalf("configured lines = %v, want only %s", configured, healthyLine)
	}
	failed := networkConfigurationFor(t, provider, failedLine)
	if !strings.Contains(failed.DataPlaneError, "network state could not be restored") {
		t.Fatalf("failed line data plane error = %q", failed.DataPlaneError)
	}
	if healthy := networkConfigurationFor(t, provider, healthyLine); healthy.DataPlaneError != "" {
		t.Fatalf("healthy line data plane error = %q", healthy.DataPlaneError)
	}
}

func TestReconcileDataPlaneFailureClearsAfterLineIsConfigured(t *testing.T) {
	t.Parallel()
	provider, dataPlane, failedLine, _ := newTwoLineDataPlaneProvider(t)
	if err := provider.ReconcileDataPlane(context.Background()); err != nil {
		t.Fatalf("ReconcileDataPlane() error = %v", err)
	}

	dataPlane.succeedFor(failedLine)
	if err := provider.ReconcileDataPlane(context.Background()); err != nil {
		t.Fatalf("second ReconcileDataPlane() error = %v", err)
	}
	if recovered := networkConfigurationFor(t, provider, failedLine); recovered.DataPlaneError != "" {
		t.Fatalf("recovered line data plane error = %q", recovered.DataPlaneError)
	}
}
