package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"path/filepath"
	"testing"
	"testing/synctest"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

// interfaceDataPlane lets one line use an interface at a time, like the real one.
type interfaceDataPlane struct {
	recordingDataPlane
	lines map[string]string
}

func (dataPlane *interfaceDataPlane) Configure(_ context.Context, lineID string, connection domain.DataConnection) error {
	if owner, found := dataPlane.lines[connection.Interface]; found && owner != lineID {
		return fmt.Errorf("bearer interface is already owned by line %q", owner)
	}
	dataPlane.lines[connection.Interface] = lineID
	return nil
}

func (dataPlane *interfaceDataPlane) Release(_ context.Context, lineID string) error {
	maps.DeleteFunc(dataPlane.lines, func(_, owner string) bool { return owner == lineID })
	return nil
}

// dataLine is a modem whose mobile data is switched as on the device page.
type dataLine struct {
	t         *testing.T
	caller    *configurationCaller
	stateFile string
	provider  *Provider
	stop      context.CancelFunc
}

func newDataLine(t *testing.T) *dataLine {
	t.Helper()
	line := &dataLine{
		t: t, caller: &configurationCaller{objects: configurationObjects()},
		stateFile: filepath.Join(t.TempDir(), "bearers.json"),
		stop:      func() {},
	}
	line.start("boot-1")
	return line
}

// start replaces the device service by a new one on the saved state.
func (line *dataLine) start(epoch string) {
	line.t.Helper()
	line.stop()
	provider, err := newProviderWithOptions(line.caller, newInstanceIDsForTest(epoch), Options{
		BearerStateFile: line.stateFile,
		DataPlane:       &interfaceDataPlane{lines: map[string]string{}},
	})
	if err != nil {
		line.t.Fatal(err)
	}
	line.provider = provider
	ctx, stop := context.WithCancel(line.t.Context())
	line.stop = stop
	go provider.RunDataRecovery(ctx)
}

func (line *dataLine) id() string {
	line.caller.mu.Lock()
	defer line.caller.mu.Unlock()
	return parsedLineID(line.caller.objects, line.provider.ids)
}

func (line *dataLine) read() domain.DeviceConfiguration {
	line.t.Helper()
	configuration, err := line.provider.ReadDeviceConfiguration(line.t.Context(), line.id())
	if err != nil {
		line.t.Fatal(err)
	}
	return configuration
}

func (line *dataLine) apply(request domain.ApplyDeviceConfigurationRequest) (domain.DeviceConfiguration, error) {
	line.t.Helper()
	request.RequestID, request.LineID, request.ExpectedRevision = "request", line.id(), line.read().Revision
	return line.provider.ApplyGenericDeviceConfiguration(line.t.Context(), request)
}

func (line *dataLine) turnOn() {
	line.t.Helper()
	if _, err := line.apply(domain.ApplyDeviceConfigurationRequest{
		Operation: domain.DeviceConfigurationConnectData, APN: "internet.example", IPFamily: "ipv4",
	}); err != nil {
		line.t.Fatal(err)
	}
}

func (line *dataLine) turnOff() domain.DeviceConfiguration {
	line.t.Helper()
	configuration, err := line.apply(domain.ApplyDeviceConfigurationRequest{
		Operation: domain.DeviceConfigurationDisconnectData,
	})
	if err != nil {
		line.t.Fatal(err)
	}
	return configuration
}

func (line *dataLine) set(path dbus.ObjectPath, iface, property string, value any) {
	line.caller.mu.Lock()
	defer line.caller.mu.Unlock()
	line.caller.objects[path][iface][property] = dbus.MakeVariant(value)
}

// refuse makes the network answer connections with this error, or accept them.
func (line *dataLine) refuse(err error) {
	line.caller.mu.Lock()
	defer line.caller.mu.Unlock()
	line.caller.connectErr = err
}

// move plugs the modem into another USB port, where it is another object.
func (line *dataLine) move() {
	line.caller.mu.Lock()
	defer line.caller.mu.Unlock()
	line.caller.objects[testReenumeratedModemPath] = line.caller.objects[testModemPath]
	delete(line.caller.objects, testModemPath)
	delete(line.caller.objects, testOwnedBearerPath)
	modem := line.caller.objects[testReenumeratedModemPath][modemInterface]
	modem["Physdev"] = dbus.MakeVariant("/sys/devices/usb1/1-9")
	modem["Bearers"] = dbus.MakeVariant([]dbus.ObjectPath{})
}

func (line *dataLine) loseConnection() {
	line.set(testOwnedBearerPath, bearerInterface, "Connected", false)
}

func (line *dataLine) connected() bool {
	line.t.Helper()
	connections := line.read().DataConnections
	return len(connections) == 1 && connections[0].Connected &&
		connections[0].APN == "internet.example" && connections[0].IPFamily == "ipv4"
}

func (line *dataLine) attempts() int { return line.caller.methodCount(bearerInterface + ".Connect") }

func TestMobileDataThatTheUserLeftOnComesBack(t *testing.T) {
	t.Parallel()
	const otherSIM = "8986019999999999999"
	for name, test := range map[string]struct {
		lose func(*dataLine)
		// restore ends whatever keeps the data off for good reason.
		restore func(*dataLine)
	}{
		"connection lost": {lose: (*dataLine).loseConnection},
		"device service restarted": {lose: func(line *dataLine) {
			line.loseConnection()
			line.start("boot-2")
		}},
		"modem moved to another USB port": {lose: (*dataLine).move},
		"no coverage": {
			lose: func(line *dataLine) {
				line.loseConnection()
				line.set(testModemPath, modemInterface, "State", int32(7))
			},
			restore: func(line *dataLine) { line.set(testModemPath, modemInterface, "State", int32(8)) },
		},
		"airplane mode": {
			lose: func(line *dataLine) {
				radio := false
				if _, err := line.apply(domain.ApplyDeviceConfigurationRequest{
					Operation: domain.DeviceConfigurationSetRadioEnabled, RadioEnabled: &radio,
				}); err != nil {
					line.t.Fatal(err)
				}
			},
			restore: func(line *dataLine) {
				radio := true
				if _, err := line.apply(domain.ApplyDeviceConfigurationRequest{
					Operation: domain.DeviceConfigurationSetRadioEnabled, RadioEnabled: &radio,
				}); err != nil {
					line.t.Fatal(err)
				}
			},
		},
		"another SIM in the modem": {
			lose: func(line *dataLine) {
				line.loseConnection()
				line.set(testSIMPath, simInterface, "SimIdentifier", otherSIM)
			},
			restore: func(line *dataLine) {
				line.set(testSIMPath, simInterface, "SimIdentifier", "8986012345678901234")
			},
		},
		"during a call": {
			lose: func(line *dataLine) {
				line.loseConnection()
				line.caller.mu.Lock()
				addCall(line.caller.objects, "/org/freedesktop/ModemManager1/Call/7", 4)
				line.caller.mu.Unlock()
			},
			restore: func(line *dataLine) {
				line.set(testModemPath, voiceInterface, "Calls", []dbus.ObjectPath{})
			},
		},
		"while searching for networks": {
			lose: func(line *dataLine) {
				line.loseConnection()
				line.provider.claimNetworkOperation(line.id())
			},
			restore: func(line *dataLine) { line.provider.releaseNetworkOperation(line.id()) },
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			synctest.Test(t, func(t *testing.T) {
				line := newDataLine(t)
				line.turnOn()
				test.lose(line)
				if test.restore != nil {
					before := line.attempts()
					// This attempt was already waiting while things changed.
					if _, err := line.provider.reconnectData(t.Context(), line.id()); err != nil {
						t.Fatal(err)
					}
					time.Sleep(5 * time.Minute)
					if attempts := line.attempts() - before; attempts != 0 || line.connected() {
						t.Fatalf("%d attempts to connect, connected = %t", attempts, line.connected())
					}
					test.restore(line)
				}
				if line.connected() {
					t.Fatal("the data was not lost")
				}
				time.Sleep(20 * time.Second)
				if !line.connected() {
					t.Fatal("the data did not come back")
				}
			})
		})
	}
}

func TestMobileDataThatTheUserTurnedOffStaysOff(t *testing.T) {
	t.Parallel()
	for name, reconnecting := range map[string]bool{"connected": false, "waiting to reconnect": true} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			synctest.Test(t, func(t *testing.T) {
				line := newDataLine(t)
				line.turnOn()
				if reconnecting {
					line.refuse(errors.New("no resources"))
					line.loseConnection()
					time.Sleep(time.Minute)
					if shown := line.read(); !shown.NetworkEnabled || dataConnected(shown.DataConnections) {
						t.Fatalf("while waiting: on = %t, connections %+v", shown.NetworkEnabled, shown.DataConnections)
					}
				}
				if line.turnOff().NetworkEnabled {
					t.Fatal("the data is still shown as on")
				}
				line.refuse(nil)
				before := line.attempts()
				// This attempt was already waiting while the data was turned off.
				if _, err := line.provider.reconnectData(t.Context(), line.id()); err != nil {
					t.Fatal(err)
				}
				line.start("boot-2")
				time.Sleep(10 * time.Minute)
				if line.attempts() != before || line.read().NetworkEnabled {
					t.Fatal("the data came back")
				}
			})
		})
	}
}

func TestMobileDataThatNeverConnectedIsNotTriedAgain(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		line := newDataLine(t)
		line.refuse(errors.New("unknown APN"))
		if _, err := line.apply(domain.ApplyDeviceConfigurationRequest{
			Operation: domain.DeviceConfigurationConnectData, APN: "wrong.example",
		}); err == nil {
			t.Fatal("the refused connection was reported as connected")
		}
		time.Sleep(10 * time.Minute)
		if line.attempts() != 1 || line.read().NetworkEnabled {
			t.Fatalf("%d attempts, shown as on = %t", line.attempts(), line.read().NetworkEnabled)
		}
	})
}

func TestRefusedMobileDataIsTriedAgainAtIntervals(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		line := newDataLine(t)
		line.turnOn()
		line.refuse(errors.New("no resources"))
		line.loseConnection()
		before := line.attempts()
		time.Sleep(30 * time.Minute)
		if attempts := line.attempts() - before; attempts < 10 || attempts > 16 {
			t.Fatalf("%d attempts in half an hour", attempts)
		}
		line.refuse(nil)
		time.Sleep(3 * time.Minute)
		if !line.connected() {
			t.Fatal("the data did not come back")
		}
	})
}

func TestMobileDataStartsOnAnotherModemThatTookOverTheInterface(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		line := newDataLine(t)
		line.turnOn()
		// This modem is unplugged. Linux gives its interface name to the next one.
		line.move()
		line.set(testReenumeratedModemPath, modemInterface, "EquipmentIdentifier", "867530900000002")
		line.set(testSIMPath, simInterface, "SimIdentifier", "8986019999999999999")
		line.turnOn()
		if !line.connected() {
			t.Fatal("the data of the second modem did not connect")
		}
	})
}

// newATLineWithoutData is a line whose calls are only read over AT, and whose
// mobile data was lost.
func newATLineWithoutData(t *testing.T, silent func() bool) (*Provider, *fakeCaller) {
	t.Helper()
	provider, caller := newSilencingProvider(
		quectelVoiceObjects(false),
		func(dbus.ObjectPath, string) bool { return silent() },
	)
	snapshot, err := timedSnapshot(t, provider)
	if err != nil {
		t.Fatal(err)
	}
	if err := provider.ownedBearers.wantData(wantedData{
		SIM: snapshot.Lines[0].SIMIdentifier, APN: "internet.example",
	}); err != nil {
		t.Fatal(err)
	}
	return provider, caller
}

func TestCallSeenFirstByDataRecoveryIsAnnounced(t *testing.T) {
	t.Parallel()

	provider, caller := newATLineWithoutData(t, func() bool { return false })
	changes, err := provider.SubscribeChanges(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct{ change, calls string }{
		{"rings", `+CLCC: 1,1,4,0,0,"+818012345678",145`},
		{"is answered", `+CLCC: 1,1,0,0,0,"+818012345678",145`},
		{"ends", ""},
	} {
		caller.mu.Lock()
		caller.atResponses[quectelCallListQuery] = test.calls
		caller.mu.Unlock()
		provider.recoverData(t.Context(), map[string]time.Time{})
		provider.observeATCalls(t.Context())
		select {
		case <-changes:
		default:
			t.Errorf("nobody was told that the call %s", test.change)
		}
	}
}

func TestDataRecoveryDoesNotWaitForASilentModem(t *testing.T) {
	t.Parallel()

	synctest.Test(t, func(t *testing.T) {
		silent := false
		provider, _ := newATLineWithoutData(t, func() bool { return silent })
		silent = true
		provider.observeATCalls(t.Context())
		started := time.Now()
		provider.recoverData(t.Context(), map[string]time.Time{})
		if waited := time.Since(started); waited != 0 {
			t.Fatalf("the calls of every line waited %v for one modem", waited)
		}
	})
}
