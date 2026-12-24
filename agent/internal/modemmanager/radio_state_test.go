package modemmanager

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

func TestRadioStateStorePersistsOnlyDisabledStableLines(t *testing.T) {
	t.Parallel()
	stateFile := filepath.Join(t.TempDir(), "radio-state.json")
	store, err := newRadioStateStore(stateFile)
	if err != nil {
		t.Fatalf("newRadioStateStore() error = %v", err)
	}
	if !store.enabled("line-a", "") {
		t.Fatal("new line did not default to enabled")
	}
	if err := store.setEnabled("line-a", "", false); err != nil {
		t.Fatalf("setEnabled(false) error = %v", err)
	}
	info, err := os.Stat(stateFile)
	if err != nil {
		t.Fatalf("stat radio state: %v", err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("radio state mode = %o", info.Mode().Perm())
	}

	reloaded, err := newRadioStateStore(stateFile)
	if err != nil {
		t.Fatalf("reload radio state: %v", err)
	}
	if reloaded.enabled("line-a", "") || !reloaded.enabled("line-b", "") {
		t.Fatalf("reloaded desired states are incorrect")
	}
	if err := reloaded.setEnabled("line-a", "", true); err != nil {
		t.Fatalf("setEnabled(true) error = %v", err)
	}
	enabledAgain, err := newRadioStateStore(stateFile)
	if err != nil {
		t.Fatalf("reload enabled radio state: %v", err)
	}
	if !enabledAgain.enabled("line-a", "") {
		t.Fatal("enabled line remained disabled after reload")
	}
}

func TestRadioStateStoreRejectsCorruptState(t *testing.T) {
	t.Parallel()
	stateFile := filepath.Join(t.TempDir(), "radio-state.json")
	if err := os.WriteFile(
		stateFile,
		[]byte(`{"version":1,"disabled_lines":["line-a","line-a"]}`),
		0o600,
	); err != nil {
		t.Fatalf("write corrupt state: %v", err)
	}
	_, err := newRadioStateStore(stateFile)
	if err == nil || !strings.Contains(err.Error(), "duplicate disabled line") {
		t.Fatalf("newRadioStateStore() error = %v", err)
	}
}

func TestRadioReconcilerEnablesNewDisabledLineByDefault(t *testing.T) {
	t.Parallel()
	objects := configurationObjects()
	objects[testModemPath][modemInterface]["State"] = dbus.MakeVariant(int32(modemStateDisabled))
	caller := &configurationCaller{objects: objects}
	provider, err := newProviderWithOptions(
		caller,
		newInstanceIDsForTest("boot-radio-default"),
		Options{RadioStateFile: filepath.Join(t.TempDir(), "radio-state.json")},
	)
	if err != nil {
		t.Fatalf("newProviderWithOptions() error = %v", err)
	}

	if err := provider.ReconcileRadioState(context.Background()); err != nil {
		t.Fatalf("ReconcileRadioState() error = %v", err)
	}
	if caller.methodCount(modemInterface+".Enable") != 1 {
		t.Fatalf("Enable calls = %d, want 1", caller.methodCount(modemInterface+".Enable"))
	}
	state, _ := int32Property(caller.objects[testModemPath][modemInterface], "State")
	if state < modemStateEnabled {
		t.Fatalf("modem state = %d, want enabled or registered", state)
	}
}

// setAirplaneMode switches it as the device page does.
func setAirplaneMode(t *testing.T, provider *Provider, objects ManagedObjects, on bool) {
	t.Helper()
	lineID := parsedLineID(objects, provider.ids)
	current, err := provider.ReadDeviceConfiguration(t.Context(), lineID)
	if err != nil {
		t.Fatal(err)
	}
	radioEnabled := !on
	if _, err := provider.ApplyGenericDeviceConfiguration(t.Context(), domain.ApplyDeviceConfigurationRequest{
		RequestID: "airplane-mode", LineID: lineID, ExpectedRevision: current.Revision,
		Operation: domain.DeviceConfigurationSetRadioEnabled, RadioEnabled: &radioEnabled,
	}); err != nil {
		t.Fatal(err)
	}
}

func TestAirplaneModeStaysWithTheModemOnAnotherUSBPort(t *testing.T) {
	t.Parallel()
	objects := configurationObjects()
	objects[testModemPath][modemInterface]["Physdev"] = dbus.MakeVariant("/sys/devices/usb1/1-1")
	caller := &configurationCaller{objects: objects}
	stateFile := filepath.Join(t.TempDir(), "radio-state.json")
	open := func() *Provider {
		t.Helper()
		provider, err := newProviderWithOptions(caller, newInstanceIDsForTest("boot"), Options{RadioStateFile: stateFile})
		if err != nil {
			t.Fatal(err)
		}
		return provider
	}
	setAirplaneMode(t, open(), objects, true)
	enabled := func() int {
		t.Helper()
		before := caller.methodCount(modemInterface + ".Enable")
		if err := open().ReconcileRadioState(t.Context()); err != nil {
			t.Fatal(err)
		}
		return caller.methodCount(modemInterface+".Enable") - before
	}

	first := parsedLineID(objects, newInstanceIDsForTest("boot"))
	objects[testModemPath][modemInterface]["Physdev"] = dbus.MakeVariant("/sys/devices/usb1/1-9")
	if parsedLineID(objects, newInstanceIDsForTest("boot")) == first {
		t.Fatal("the line ID does not depend on the USB port")
	}
	if enabled() != 0 {
		t.Fatal("the modem left airplane mode on the other USB port")
	}
	setAirplaneMode(t, open(), objects, false)
	objects[testModemPath][modemInterface]["Physdev"] = dbus.MakeVariant("/sys/devices/usb1/1-1")
	objects[testModemPath][modemInterface]["State"] = dbus.MakeVariant(int32(modemStateDisabled))
	if enabled() != 1 {
		t.Fatal("the modem is back in airplane mode on the first USB port")
	}
}

func TestAirplaneModeSavedByLineIDStillCounts(t *testing.T) {
	t.Parallel()
	objects := configurationObjects()
	plugInto := func(port string) {
		objects[testModemPath][modemInterface]["Physdev"] = dbus.MakeVariant("/sys/devices/usb1/" + port)
	}
	plugInto("1-1")
	lineID := parsedLineID(objects, newInstanceIDsForTest("boot"))
	stateFile := filepath.Join(t.TempDir(), "radio-state.json")
	if err := os.WriteFile(
		stateFile, []byte(`{"version":1,"disabled_lines":["`+lineID+`"]}`), 0o600,
	); err != nil {
		t.Fatal(err)
	}
	objects[testModemPath][modemInterface]["State"] = dbus.MakeVariant(int32(modemStateDisabled))
	caller := &configurationCaller{objects: objects}
	provider, err := newProviderWithOptions(caller, newInstanceIDsForTest("boot"), Options{RadioStateFile: stateFile})
	if err != nil {
		t.Fatal(err)
	}
	for _, port := range []string{"1-1", "1-9"} {
		plugInto(port)
		if err := provider.ReconcileRadioState(t.Context()); err != nil {
			t.Fatal(err)
		}
		if caller.methodCount(modemInterface+".Enable") != 0 {
			t.Fatalf("after the update the modem left airplane mode on USB port %s", port)
		}
	}
	setAirplaneMode(t, provider, objects, false)
	lineID = parsedLineID(objects, newInstanceIDsForTest("boot"))
	if configuration, err := provider.ReadDeviceConfiguration(t.Context(), lineID); err != nil || configuration.FlightMode {
		t.Fatalf("airplane mode = %t, error %v", configuration.FlightMode, err)
	}
}

func TestRadioReconcilerDoesNotWaitForModemThatDoesNotAnswer(t *testing.T) {
	t.Parallel()
	const otherModemPath = dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/9")
	for _, silentModem := range []dbus.ObjectPath{testModemPath, otherModemPath} {
		t.Run(string(silentModem), func(t *testing.T) {
			t.Parallel()
			objects := emptyLineObjects(true, false)
			objects[otherModemPath] = emptyLineObjects(true, false)[testModemPath]
			objects[otherModemPath][modemInterface]["EquipmentIdentifier"] = dbus.MakeVariant("867530900000002")
			objects[otherModemPath][modemInterface]["Physdev"] = dbus.MakeVariant("/sys/devices/usb1/1-9")
			objects[testModemPath][modemInterface]["State"] = dbus.MakeVariant(int32(modemStateDisabled))
			objects[otherModemPath][modemInterface]["State"] = dbus.MakeVariant(int32(modemStateDisabled))
			enabled := make(chan dbus.ObjectPath, 1)
			provider := newTestProvider(cleanupTestBus{newFakeCaller(objects), func(ctx context.Context, _ string, path dbus.ObjectPath, method string, _ []any) error {
				if method != modemInterface+".Enable" {
					return nil
				}
				if path == silentModem {
					<-ctx.Done()
					return ctx.Err()
				}
				enabled <- path
				return nil
			}})

			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			reconciled := make(chan error, 1)
			go func() { reconciled <- provider.ReconcileRadioState(ctx) }()
			select {
			case <-enabled:
			case err := <-reconciled:
				t.Fatalf("the other modem was not enabled: %v", err)
			}
			cancel()
			if err := <-reconciled; err == nil {
				t.Fatal("the modem that does not answer was not reported")
			}
		})
	}
}

func TestRadioReconcilerPreservesPersistedUserDisable(t *testing.T) {
	t.Parallel()
	stateFile := filepath.Join(t.TempDir(), "radio-state.json")
	objects := configurationObjects()
	objects[testModemPath][modemInterface]["State"] = dbus.MakeVariant(int32(modemStateDisabled))
	caller := &configurationCaller{objects: objects}
	provider, err := newProviderWithOptions(
		caller,
		newInstanceIDsForTest("boot-radio-disabled"),
		Options{RadioStateFile: stateFile},
	)
	if err != nil {
		t.Fatalf("newProviderWithOptions() error = %v", err)
	}
	lineID := parsedLineID(objects, provider.ids)
	current, err := provider.ReadDeviceConfiguration(context.Background(), lineID)
	if err != nil {
		t.Fatalf("ReadDeviceConfiguration() error = %v", err)
	}
	disabled := false
	if _, err := provider.ApplyGenericDeviceConfiguration(
		context.Background(),
		domain.ApplyDeviceConfigurationRequest{
			RequestID:        "persist-disabled-radio",
			LineID:           lineID,
			ExpectedRevision: current.Revision,
			Operation:        domain.DeviceConfigurationSetRadioEnabled,
			RadioEnabled:     &disabled,
		},
	); err != nil {
		t.Fatalf("ApplyGenericDeviceConfiguration() error = %v", err)
	}

	reloaded, err := newProviderWithOptions(
		caller,
		newInstanceIDsForTest("boot-radio-disabled-reloaded"),
		Options{RadioStateFile: stateFile},
	)
	if err != nil {
		t.Fatalf("reload provider: %v", err)
	}
	enableCalls := caller.methodCount(modemInterface + ".Enable")
	if err := reloaded.ReconcileRadioState(context.Background()); err != nil {
		t.Fatalf("ReconcileRadioState() error = %v", err)
	}
	if caller.methodCount(modemInterface+".Enable") != enableCalls {
		t.Fatal("persisted user-disabled modem was re-enabled")
	}
}
