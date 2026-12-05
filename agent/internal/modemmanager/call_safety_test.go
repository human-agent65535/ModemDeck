package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/controllease"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

var (
	unreadableModemPath = dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/0")
	healthyModemPath    = dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/1")
	healthyCallPath     = dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/1")
)

// twoModemCallObjects has modem A, whose call list is not exported and so
// needs ListCalls, and modem B with one active call.
func twoModemCallObjects() ManagedObjects {
	modem := func(index int) Properties {
		return Properties{
			"EquipmentIdentifier": dbus.MakeVariant(fmt.Sprintf("86753090000000%d", index)),
			"Physdev":             dbus.MakeVariant(fmt.Sprintf("/sys/devices/usb1/1-%d", index)),
			"Revision":            dbus.MakeVariant("fixture-fw"),
			"State":               dbus.MakeVariant(int32(8)),
		}
	}
	return ManagedObjects{
		unreadableModemPath: {
			modemInterface: modem(0),
			voiceInterface: Properties{},
		},
		healthyModemPath: {
			modemInterface: modem(1),
			voiceInterface: {
				"Calls": dbus.MakeVariant([]dbus.ObjectPath{healthyCallPath}),
			},
		},
		healthyCallPath: {
			callInterface: {
				"Number":    dbus.MakeVariant("+818012345678"),
				"Direction": dbus.MakeVariant(int32(1)),
				"State":     dbus.MakeVariant(int32(4)),
			},
		},
	}
}

func listCallsFailures(count int) []error {
	failures := make([]error, count)
	for index := range failures {
		failures[index] = dbus.NewError(modemManagerCoreErrorPrefix+"WrongState", nil)
	}
	return failures
}

func TestTerminationWhileAnotherModemCannotBeEnumerated(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name    string
		state   int32
		command func(*Provider, context.Context, domain.CallCommandRequest) (domain.CommandReceipt, error)
	}{
		{"hangup", 4, (*Provider).HangupCall},
		{"reject", 3, (*Provider).RejectCall},
	} {
		t.Run(test.name, func(t *testing.T) {
			objects := twoModemCallObjects()
			objects[healthyCallPath][callInterface]["State"] = dbus.MakeVariant(test.state)
			caller := newFakeCaller(objects)
			caller.errors[voiceInterface+".ListCalls"] = errors.New("modem A unavailable")
			caller.terminateOnHangup = true
			provider := newTestProvider(caller)
			callID := provider.ids.callID(healthyCallPath)

			if _, err := test.command(provider, context.Background(), domain.CallCommandRequest{
				RequestID: "request-end-beside-unreadable-modem",
				CallID:    callID,
			}); err != nil {
				t.Fatal(err)
			}
			if count := countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup"); count != 1 {
				t.Fatalf("healthy call hangups = %d, want 1", count)
			}
			if count := countMethod(caller.invocations(), modemInterface+".Reset"); count != 0 {
				t.Fatalf("Reset calls = %d, want 0", count)
			}
		})
	}
}

func TestHangupDiscoversTargetThroughListCalls(t *testing.T) {
	t.Parallel()
	objects := twoModemCallObjects()
	delete(objects[healthyModemPath][voiceInterface], "Calls")
	caller := newFakeCaller(objects)
	caller.callLists[healthyModemPath] = []dbus.ObjectPath{healthyCallPath}
	caller.errorSequences = map[string][]error{
		voiceInterface + ".ListCalls": {errors.New("modem A unavailable"), nil},
	}
	caller.terminateOnHangup = true
	provider := newTestProvider(caller)
	_, err := provider.HangupCall(context.Background(), domain.CallCommandRequest{
		RequestID: "hangup-after-call-list-discovery",
		CallID:    provider.ids.callID(healthyCallPath),
	})
	if err != nil {
		t.Fatal(err)
	}
	if count := countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup"); count != 1 {
		t.Fatalf("healthy call hangups = %d, want 1", count)
	}
}

func TestLeaseCleanupCannotConfirmEmptyWhenActiveCallHasNoRoutableLine(t *testing.T) {
	t.Parallel()
	objects := twoModemCallObjects()
	delete(objects, unreadableModemPath)
	delete(objects[healthyModemPath][modemInterface], "Physdev")
	delete(objects[healthyModemPath][modemInterface], "EquipmentIdentifier")
	provider := newTestProvider(newFakeCaller(objects))
	if calls, err := provider.CallsForLeaseCleanup(context.Background()); err == nil || len(calls) != 0 {
		t.Fatalf("cleanup of an unroutable active call = %+v, %v", calls, err)
	}
}

func TestLeaseReleaseEndsReadableCallsAndBlocksUntilAllLinesAreReadable(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		caller := newFakeCaller(twoModemCallObjects())
		caller.errors[voiceInterface+".ListCalls"] = errors.New("modem A unavailable")
		caller.terminateOnHangup = true
		provider := newTestProvider(caller)
		manager, err := controllease.New(provider, controllease.Options{CheckInterval: time.Second})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := manager.Renew("app-a"); err != nil {
			t.Fatal(err)
		}
		if err := manager.Release(context.Background(), "app-a"); err == nil {
			t.Fatal("release accepted an unreadable line")
		}
		if count := countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup"); count != 1 {
			t.Fatalf("healthy call hangups = %d, want 1", count)
		}
		if _, err := manager.Renew("app-b"); err == nil {
			t.Fatal("new controller acquired while line A is unreadable")
		}
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		go manager.Run(ctx)
		synctest.Wait()
		time.Sleep(time.Second)
		synctest.Wait()
		if _, err := manager.Renew("app-b"); err == nil {
			t.Fatal("new controller acquired after another incomplete cleanup")
		}
		caller.mu.Lock()
		delete(caller.errors, voiceInterface+".ListCalls")
		caller.mu.Unlock()
		time.Sleep(time.Second)
		synctest.Wait()
		if _, err := manager.Renew("app-b"); err != nil {
			t.Fatalf("lease after both lines are confirmed empty: %v", err)
		}
	})
}

func TestEmergencyHangupDoesNotResetHealthyModemWhileAnotherCannotBeEnumerated(t *testing.T) {
	t.Parallel()
	caller := newFakeCaller(twoModemCallObjects())
	caller.errorSequences = map[string][]error{
		voiceInterface + ".ListCalls": listCallsFailures(64),
	}
	caller.terminateOnHangup = true
	provider := newTestProvider(caller)

	err := provider.EmergencyHangupAll(context.Background(), "test")
	if err == nil || !strings.Contains(err.Error(), string(unreadableModemPath)) {
		t.Fatalf("EmergencyHangupAll() error = %v, want the unreadable modem reported", err)
	}
	invocations := caller.invocations()
	hungUp := false
	for _, invocation := range invocations {
		if invocation.Method == callInterface+".Hangup" && invocation.Path == healthyCallPath {
			hungUp = true
		}
	}
	if !hungUp {
		t.Fatalf("call on the healthy modem was not hung up: %+v", invocations)
	}
	if count := countMethod(invocations, modemInterface+".Reset"); count != 0 {
		t.Fatalf("Reset calls = %d, want 0", count)
	}
}

func TestLeaseCleanupEndsMMCallBesideUnroutableATModem(t *testing.T) {
	t.Parallel()
	objects := twoModemCallObjects()
	objects[unreadableModemPath] = Interfaces{modemInterface: Properties{
		"Revision": dbus.MakeVariant("QDC507"),
		"State":    dbus.MakeVariant(int32(8)),
	}}
	caller := newFakeCaller(objects)
	caller.terminateOnHangup = true
	manager, err := controllease.New(newTestProvider(caller), controllease.Options{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := manager.Renew("app-a"); err != nil {
		t.Fatal(err)
	}
	err = manager.Release(context.Background(), "app-a")
	if err == nil || countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup") != 1 {
		t.Fatalf("release error=%v healthy hangups=%d", err, countMethod(caller.invocations(), callInterface+".Hangup"))
	}
	if _, err := manager.Renew("app-b"); err == nil {
		t.Fatal("new lease acquired with an unroutable AT modem")
	}
}

func TestTerminationCannotFollowReplacementBusOwner(t *testing.T) {
	t.Parallel()
	for _, stage := range []string{busInterface + ".GetId", callInterface + ".Hangup", propertiesInterface + ".GetAll", modemInterface + ".Reset"} {
		t.Run(stage, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				caller := newFakeCaller(oneLineObjects(healthyCallPath, 4))
				caller.owner = true
				caller.terminateOnHangup = stage != modemInterface+".Reset"
				if stage == modemInterface+".Reset" {
					caller.errors[callInterface+".Hangup"] = errors.New("hangup rejected")
				}
				var provider *Provider
				var switched bool
				bus := cleanupTestBus{caller, func(ctx context.Context, dest string, path dbus.ObjectPath, method string, args []any) error {
					if !switched && method == stage && (stage != propertiesInterface+".GetAll" || path == healthyCallPath) {
						switched = true
						caller.ownerName = ":1.42"
						caller.objects = oneLineObjects(healthyCallPath, 4)
						caller.objects[healthyCallPath][callInterface]["Number"] = dbus.MakeVariant("+1234567")
						provider.recordCallSignal(&dbus.Signal{Name: busInterface + ".NameOwnerChanged", Body: []any{serviceName, ":1.41", ":1.42"}})
					}
					if dest == ":1.41" && switched {
						return dbus.NewError(dbusErrorPrefix+"NameHasNoOwner", nil)
					}
					if switched && (method == callInterface+".Hangup" || method == modemInterface+".Reset") {
						t.Errorf("%s reached the replacement provider via %s", method, dest)
					}
					return nil
				}}
				var err error
				provider, err = New(bus)
				if err != nil {
					t.Fatal(err)
				}
				oldID := newInstanceIDsForTest("bus-1/:1.41").callID(healthyCallPath)
				_, err = provider.HangupCall(context.Background(), domain.CallCommandRequest{RequestID: "old-owner", CallID: oldID})
				if !switched || err == nil {
					t.Fatalf("owner switched=%t, hangup error=%v", switched, err)
				}
				for _, inv := range caller.invocations() {
					if inv.Destination != busServiceName && inv.Destination != ":1.41" {
						t.Errorf("%s addressed to %s", inv.Method, inv.Destination)
					}
				}
			})
		})
	}
}

func TestUnknownModemStateCannotHideCallsDuringCleanup(t *testing.T) {
	t.Parallel()
	for _, state := range []string{"active", "unknown inventory"} {
		t.Run(state, func(t *testing.T) {
			objects := oneLineObjects(healthyCallPath, 4)
			objects[testModemPath][modemInterface]["State"] = dbus.MakeVariant(int32(0))
			if state == "unknown inventory" {
				objects[testModemPath][voiceInterface]["Calls"] = dbus.MakeVariant([]dbus.ObjectPath{})
			}
			caller := newFakeCaller(objects)
			caller.terminateOnHangup = true
			manager, err := controllease.New(newTestProvider(caller), controllease.Options{})
			if err != nil {
				t.Fatal(err)
			}
			if _, err := manager.Renew("app-a"); err != nil {
				t.Fatal(err)
			}
			err = manager.Release(context.Background(), "app-a")
			if state == "active" {
				if countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup") != 1 {
					t.Fatalf("exported active call survived release: %v", err)
				}
			} else if err == nil {
				t.Fatal("UNKNOWN modem with an empty projection was accepted as idle")
			}
			if _, renewErr := manager.Renew("app-b"); err != nil && renewErr == nil {
				t.Fatal("unconfirmed modem handed over")
			}
		})
	}
}

func TestDuplicateATLineIDsCannotAuthorizeCleanup(t *testing.T) {
	t.Parallel()
	for _, watchdog := range []bool{false, true} {
		t.Run(fmt.Sprintf("watchdog=%t", watchdog), func(t *testing.T) {
			objects := twoModemCallObjects()
			for _, path := range []dbus.ObjectPath{unreadableModemPath, healthyModemPath} {
				objects[path] = Interfaces{modemInterface: Properties{
					"DeviceIdentifier": dbus.MakeVariant("same-device"),
					"Revision":         dbus.MakeVariant("QDC507"),
					"State":            dbus.MakeVariant(int32(8)),
				}}
			}
			caller := newFakeCaller(objects)
			active := true
			bus := cleanupTestBus{caller, func(_ context.Context, _ string, path dbus.ObjectPath, method string, args []any) error {
				if method == modemInterface+".Command" {
					if path == healthyModemPath && args[0] == quectelHangupCall {
						active = false
					}
					caller.atResponses[quectelCallListQuery] = ""
					if path == healthyModemPath && active {
						caller.atResponses[quectelCallListQuery] = `+CLCC: 1,0,0,0,0,"123",129`
					}
				}
				return nil
			}}
			provider := newTestProvider(bus)
			var err error
			if watchdog {
				err = provider.EmergencyHangupAll(context.Background(), "test")
			} else {
				manager, createErr := controllease.New(provider, controllease.Options{})
				if createErr != nil {
					t.Fatal(createErr)
				}
				if _, err := manager.Renew("first"); err != nil {
					t.Fatal(err)
				}
				err = manager.Release(context.Background(), "first")
				if _, renewErr := manager.Renew("second"); renewErr == nil {
					t.Error("handed over duplicate physical routes")
				}
			}
			if err == nil || !strings.Contains(err.Error(), string(healthyModemPath)) || !strings.Contains(err.Error(), string(unreadableModemPath)) {
				t.Fatalf("ambiguous modem paths not reported: %v", err)
			}
		})
	}
}

func TestLeaseRetryRequiresEvidenceFromMissingPhysicalModem(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		objects := twoModemCallObjects()
		aCall := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/2")
		objects[aCall] = Interfaces{callInterface: Properties{"State": dbus.MakeVariant(int32(4))}}
		caller := newFakeCaller(objects)
		caller.callLists[unreadableModemPath] = []dbus.ObjectPath{aCall}
		caller.errors[voiceInterface+".ListCalls"] = errors.New("temporarily unreadable")
		caller.terminateOnHangup = true
		manager, err := controllease.New(newTestProvider(caller), controllease.Options{CheckInterval: time.Second})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := manager.Renew("first"); err != nil {
			t.Fatal(err)
		}
		if err := manager.Release(context.Background(), "first"); err == nil {
			t.Fatal("first scan accepted unreadable modem")
		}
		if countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup") != 1 {
			t.Fatal("healthy call was not ended")
		}
		missing := caller.replaceModem(unreadableModemPath, nil)
		delete(caller.errors, voiceInterface+".ListCalls")
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		go manager.Run(ctx)
		synctest.Wait()
		tick := func() { time.Sleep(time.Second); synctest.Wait() }
		tick()
		if _, err := manager.Renew("second"); err == nil {
			t.Fatal("missing physical path was accepted as idle")
		}
		// A modem can reappear before it exports its voice interface.
		caller.replaceModem(unreadableModemPath, Interfaces{modemInterface: missing[modemInterface]})
		tick()
		if _, err := manager.Renew("second"); err == nil {
			t.Fatal("missing voice interface was accepted as idle")
		}
		caller.replaceModem(unreadableModemPath, missing)
		tick()
		if countInvocations(caller.invocations(), aCall, callInterface+".Hangup") != 1 {
			t.Fatal("original call survived the returning modem")
		}
		if _, err := manager.Renew("second"); err != nil {
			t.Fatalf("lease after confirming the original call ended: %v", err)
		}
	})
}

func TestLeaseRejectsIdleReadInvalidatedByCallSignal(t *testing.T) {
	t.Parallel()
	for _, event := range []string{"added and active", "added only", "state only"} {
		t.Run(event, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				objects := twoModemCallObjects()
				objects[healthyModemPath][voiceInterface]["Calls"] = dbus.MakeVariant([]dbus.ObjectPath{})
				call := objects[healthyCallPath]
				delete(objects, healthyCallPath)
				delete(objects[unreadableModemPath], voiceInterface)
				objects[unreadableModemPath][modemInterface]["Revision"] = dbus.MakeVariant("QDC507")
				caller := newFakeCaller(objects)
				caller.terminateOnHangup = true
				var provider *Provider
				added := false
				provider = newTestProvider(cleanupTestBus{caller, func(_ context.Context, _ string, path dbus.ObjectPath, method string, args []any) error {
					if added || method != modemInterface+".Command" || args[0] != quectelCallListQuery {
						return nil
					}
					added = true
					objects[healthyCallPath] = call
					objects[healthyModemPath][voiceInterface]["Calls"] = dbus.MakeVariant([]dbus.ObjectPath{healthyCallPath})
					if event != "state only" {
						provider.recordCallSignal(&dbus.Signal{Name: voiceInterface + ".CallAdded", Sender: ":1.41", Path: healthyModemPath, Body: []any{healthyCallPath}})
					}
					if event != "added only" {
						provider.recordCallSignal(&dbus.Signal{Name: callInterface + ".StateChanged", Sender: ":1.41", Path: healthyCallPath, Body: []any{int32(3), int32(4), uint32(0)}})
					}
					return nil
				}})
				manager, err := controllease.New(provider, controllease.Options{CheckInterval: time.Second})
				if err != nil {
					t.Fatal(err)
				}
				if _, err := manager.Renew("first"); err != nil {
					t.Fatal(err)
				}
				if err := manager.Release(context.Background(), "first"); !added || err == nil {
					t.Fatalf("release accepted stale idle inventory: added=%t error=%v", added, err)
				}
				if _, err := manager.Renew("second"); err == nil {
					t.Fatal("new controller acquired during active call")
				}
				ctx, cancel := context.WithCancel(context.Background())
				defer cancel()
				go manager.Run(ctx)
				synctest.Wait()
				missing := caller.replaceModem(healthyModemPath, nil)
				time.Sleep(time.Second)
				synctest.Wait()
				if _, err := manager.Renew("second"); err == nil {
					t.Fatal("lost pending modem after the signal")
				}
				caller.replaceModem(healthyModemPath, missing)
				time.Sleep(time.Second)
				synctest.Wait()
				if _, err := manager.Renew("second"); err != nil || countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup") != 1 {
					t.Fatalf("handover after confirmed hangup: %v", err)
				}
			})
		})
	}
}
