package modemmanager

import (
	"context"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

const secondModemIMEI = "867530900000002"

func besideSecondModem(voiceInterface bool) ManagedObjects {
	objects := quectelVoiceObjects(true)
	objects[secondVoiceModemPath] = quectelVoiceObjects(voiceInterface)[testModemPath]
	modem := objects[secondVoiceModemPath][modemInterface]
	modem["EquipmentIdentifier"] = dbus.MakeVariant(secondModemIMEI)
	modem["Physdev"] = dbus.MakeVariant("/sys/devices/usb1/1-3")
	return objects
}

func linesByModem(t *testing.T, snapshot domain.Snapshot) (first, second domain.Line) {
	t.Helper()
	if len(snapshot.Lines) != 2 {
		t.Fatalf("lines = %+v, want 2", snapshot.Lines)
	}
	if snapshot.Lines[0].EquipmentIdentifier == secondModemIMEI {
		return snapshot.Lines[1], snapshot.Lines[0]
	}
	return snapshot.Lines[0], snapshot.Lines[1]
}

func TestSilentModemHoldsUpTheOtherLinesOnce(t *testing.T) {
	t.Parallel()
	for name, voiceInterface := range map[string]bool{
		"calls listed by ModemManager": true,
		"calls read over AT":           false,
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var silent atomic.Bool
				objects := besideSecondModem(voiceInterface)
				provider, _ := newSilencingProvider(objects, func(path dbus.ObjectPath, _ string) bool {
					return silent.Load() && path == secondVoiceModemPath
				})
				go provider.RunModemRecovery(t.Context())
				before, err := timedSnapshot(t, provider)
				if err != nil {
					t.Fatal(err)
				}
				first, _ := linesByModem(t, before)

				silent.Store(true)
				time.Sleep(2 * time.Minute)
				_, _ = timedSnapshot(t, provider)
				var waited time.Duration
				for range 30 {
					time.Sleep(700 * time.Millisecond)
					started := time.Now()
					provider.observeATCalls(t.Context()) // holds up every line while it runs
					if _, err := provider.StartCall(t.Context(), domain.StartCallRequest{
						RequestID:             "dial-beside-a-silent-modem",
						LineID:                first.ID,
						Number:                "+818012345678",
						ExpectedSIMIdentifier: first.SIMIdentifier,
					}); err != nil {
						t.Fatalf("StartCall() error = %v", err)
					}
					if _, err := timedSnapshot(t, provider); err != nil {
						t.Fatalf("Snapshot() error = %v", err)
					}
					waited += time.Since(started)
				}
				if waited != 0 {
					t.Errorf("the other line waited %v for the silent modem", waited)
				}

				silent.Store(false)
				time.Sleep(2*modemRecoveryInterval + time.Second)
				after, err := timedSnapshot(t, provider)
				if err != nil {
					t.Fatal(err)
				}
				if _, second := linesByModem(t, after); !canCall(second) {
					t.Errorf("line after its modem answers = %+v", second.Capabilities)
				}
			})
		})
	}
}

func TestLinesCanCallAtOnceBesideAModemThatIsSilentFromTheStart(t *testing.T) {
	t.Parallel()
	for name, voiceInterface := range map[string]bool{
		"calls listed by ModemManager": true,
		"calls read over AT":           false,
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var silent atomic.Bool
				silent.Store(true)
				provider, _ := newSilencingProvider(besideSecondModem(voiceInterface), func(path dbus.ObjectPath, _ string) bool {
					return silent.Load() && path == secondVoiceModemPath
				})
				if err := provider.ClearCallsForHandover(t.Context(), 5*time.Second); err != nil {
					t.Fatal(err)
				}
				go provider.RunModemRecovery(t.Context())

				started := time.Now()
				snapshot, err := timedSnapshot(t, provider)
				if err != nil {
					t.Fatalf("first Snapshot() error = %v", err)
				}
				if waited := time.Since(started); waited != 0 {
					t.Errorf("the first snapshot waited %v for the silent modem", waited)
				}
				if first, second := linesByModem(t, snapshot); !canCall(first) || second.Capabilities.Dial {
					t.Errorf("capabilities = %+v beside %+v, want calls on the first line only", first.Capabilities, second.Capabilities)
				}

				changes, err := provider.SubscribeChanges(t.Context())
				if err != nil {
					t.Fatal(err)
				}
				silent.Store(false)
				time.Sleep(2*modemRecoveryInterval + time.Second)
				if len(changes) == 0 {
					t.Error("the line that can call again was not announced")
				}
				snapshot, err = timedSnapshot(t, provider)
				if err != nil {
					t.Fatal(err)
				}
				if _, second := linesByModem(t, snapshot); !canCall(second) {
					t.Errorf("line after its modem answers = %+v", second.Capabilities)
				}
			})
		})
	}
}

// The band a modem uses is only shown. A modem that is late with it still calls.
func TestUnansweredBandQueryLeavesTheLineInService(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		objects := quectelVoiceObjects(false)
		objects[testModemPath][modemInterface]["AccessTechnologies"] = dbus.MakeVariant(accessTechnologyLTE)
		objects[testModemPath][modem3GPPInterface] = Properties{"RegistrationState": dbus.MakeVariant(uint32(1))}
		var asked atomic.Int32
		provider, _ := newSilencingProvider(objects, func(_ dbus.ObjectPath, command string) bool {
			if command != quectelNetworkInfoQuery {
				return false
			}
			asked.Add(1)
			return true
		})
		for name, ask := range map[string]func() error{
			"Telemetry()": func() error { _, err := provider.Telemetry(t.Context()); return err },
			"Snapshot()":  func() error { _, err := timedSnapshot(t, provider); return err },
		} {
			time.Sleep(servingRadioRefreshInterval)
			if err := ask(); err != nil || asked.Swap(0) != 1 {
				t.Fatalf("%s error = %v, or it did not ask for the band", name, err)
			}
			snapshot, err := timedSnapshot(t, provider)
			if err != nil {
				t.Fatal(err)
			}
			if !canCall(snapshot.Lines[0]) {
				t.Errorf("line after %s = %+v", name, snapshot.Lines[0].Capabilities)
			}
		}
	})
}

func TestSlowModemPassesItsVoiceCheck(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		_, caller := newSilencingProvider(quectelVoiceObjects(false), nil)
		provider := newTestProvider(cleanupTestBus{caller, func(
			ctx context.Context, _ string, _ dbus.ObjectPath, method string, _ []any,
		) error {
			if method != modemInterface+".Command" {
				return nil
			}
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(500 * time.Millisecond):
				return nil
			}
		}})
		snapshot, err := timedSnapshot(t, provider)
		if err != nil {
			t.Fatal(err)
		}
		if !canCall(snapshot.Lines[0]) {
			t.Errorf("line = %+v", snapshot.Lines[0].Capabilities)
		}
	})
}

// A modem that answers its call list but not the audio check must not be asked
// over and over: every other line waits for each attempt.
func TestUnansweredAudioCheckIsRepeatedOnceAMinute(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		provider, caller := newSilencingProvider(besideSecondModem(false), func(path dbus.ObjectPath, command string) bool {
			return path == secondVoiceModemPath && command == quectelPCMEnable
		})
		_, _ = timedSnapshot(t, provider)
		go provider.RunModemRecovery(t.Context())
		go provider.RunATCallObserver(t.Context())
		attempts := func() (count int) {
			for _, invocation := range caller.invocations() {
				if invocation.Path == secondVoiceModemPath && len(invocation.Args) > 0 && invocation.Args[0] == quectelUSBVoiceQuery {
					count++
				}
			}
			return count
		}
		before := attempts()
		time.Sleep(10 * time.Minute)
		if repeated := attempts() - before; repeated < 5 || repeated > 10 {
			t.Errorf("audio checks in ten minutes = %d, want one a minute at most", repeated)
		}
	})
}
