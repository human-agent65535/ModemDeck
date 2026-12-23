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

func TestTerminationWhileAnotherCallOnTheSameModemCannotBeRead(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name      string
		state     int32
		listCalls bool
		command   func(*Provider, context.Context, domain.CallCommandRequest) (domain.CommandReceipt, error)
	}{
		{"hangup with exported list", 4, false, (*Provider).HangupCall},
		{"reject with exported list", 3, false, (*Provider).RejectCall},
		{"hangup through ListCalls", 4, true, (*Provider).HangupCall},
		{"reject through ListCalls", 3, true, (*Provider).RejectCall},
	} {
		t.Run(test.name, func(t *testing.T) {
			objects := oneLineObjects(healthyCallPath, test.state)
			unreadableCall := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/2")
			listed := []dbus.ObjectPath{unreadableCall, healthyCallPath}
			objects[testModemPath][voiceInterface]["Calls"] = dbus.MakeVariant(listed)
			caller := newFakeCaller(objects)
			if test.listCalls {
				delete(objects[testModemPath][voiceInterface], "Calls")
				caller.callLists[testModemPath] = listed
			}
			caller.terminateOnHangup = true
			siblingReads := 0
			bus := cleanupTestBus{caller, func(_ context.Context, _ string, path dbus.ObjectPath, method string, _ []any) error {
				if path == unreadableCall && method == propertiesInterface+".GetAll" {
					siblingReads++
					return errors.New("unrelated call properties are unreadable")
				}
				return nil
			}}
			provider := newTestProvider(bus)
			callID := provider.ids.callID(healthyCallPath)
			receipt, err := test.command(provider, context.Background(), domain.CallCommandRequest{
				RequestID: "terminate-confirmed-call",
				CallID:    callID,
			})
			if err != nil || receipt.ResourceID != callID {
				t.Fatalf("termination receipt = %+v, error = %v, want call %s", receipt, err, callID)
			}
			if count := countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup"); count != 1 || siblingReads != 0 {
				t.Fatalf("target hangups = %d, unrelated property reads = %d, want 1 and 0", count, siblingReads)
			}
		})
	}
}

func TestHangupPreservesAnotherCallOnTheSameModem(t *testing.T) {
	t.Parallel()
	siblingPath := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/2")
	objects := oneLineObjects(healthyCallPath, 4)
	addCall(objects, siblingPath, 4)
	caller := newFakeCaller(objects)
	caller.externalCalls[siblingPath] = objects[siblingPath][callInterface]
	delete(objects, siblingPath)
	caller.terminateOnHangup = true
	provider := newTestProvider(caller)
	now := time.Unix(1_000, 0).UTC()
	provider.now = func() time.Time { return now }
	siblingID := provider.ids.callID(siblingPath)
	ctx := context.Background()
	first, err := provider.Snapshot(ctx)
	if err != nil {
		t.Fatal(err)
	}
	sibling, found := findCall(first.Calls, siblingID)
	if !found || sibling.State != "active" || !sibling.ConnectedAt.Equal(now) {
		t.Fatalf("initial sibling call = %+v, want an active call connected at %v", sibling, now)
	}

	now = now.Add(terminalCallRetention + time.Second)
	caller.resetInvocations()
	if _, err := provider.HangupCall(ctx, domain.CallCommandRequest{
		RequestID: "hangup-beside-connected-call",
		CallID:    provider.ids.callID(healthyCallPath),
	}); err != nil {
		t.Fatal(err)
	}
	if reads := countInvocations(caller.invocations(), siblingPath, propertiesInterface+".GetAll"); reads != 0 {
		t.Errorf("sibling call property reads during hangup = %d, want 0", reads)
	}

	second, err := provider.Snapshot(ctx)
	if err != nil {
		t.Fatal(err)
	}
	current, found := findCall(second.Calls, siblingID)
	if !found || current.State != "active" || !current.ConnectedAt.Equal(sibling.ConnectedAt) {
		t.Fatalf("sibling call after hangup = %+v, want an active call still connected at %v", current, sibling.ConnectedAt)
	}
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

func TestTerminationCannotFollowReplacementBusOwner(t *testing.T) {
	t.Parallel()
	for _, stage := range []string{busInterface + ".GetId", callInterface + ".Hangup", propertiesInterface + ".GetAll", modemInterface + ".Command", modemInterface + ".Reset"} {
		t.Run(stage, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				caller := newFakeCaller(oneLineObjects(healthyCallPath, 4))
				caller.owner = true
				if stage == modemInterface+".Command" || stage == modemInterface+".Reset" {
					caller.errors[callInterface+".Hangup"] = errors.New("hangup rejected")
					caller.atResponses[quectelCallListQuery] = `+CLCC: 1,1,0,0,0,"+818000000001",145`
				} else {
					caller.terminateOnHangup = true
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
					if switched && (method == callInterface+".Hangup" || method == modemInterface+".Command" || method == modemInterface+".Reset") {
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

func TestDuplicateATLineIDsCannotAuthorizeEmergencyCleanup(t *testing.T) {
	t.Parallel()
	objects := twoModemCallObjects()
	for _, path := range []dbus.ObjectPath{unreadableModemPath, healthyModemPath} {
		objects[path] = Interfaces{modemInterface: Properties{
			"DeviceIdentifier": dbus.MakeVariant("same-device"),
			"Revision":         dbus.MakeVariant("QDC507"),
			"State":            dbus.MakeVariant(int32(8)),
		}}
	}
	caller := newFakeCaller(objects)
	err := newTestProvider(caller).EmergencyHangupAll(context.Background(), "test")
	if err == nil || !strings.Contains(err.Error(), string(healthyModemPath)) || !strings.Contains(err.Error(), string(unreadableModemPath)) {
		t.Fatalf("ambiguous modem paths not reported: %v", err)
	}
	if count := countMethod(caller.invocations(), modemInterface+".Command"); count != 0 {
		t.Fatalf("AT commands on ambiguous routes = %d, want 0", count)
	}
}

// ModemManager marks a call terminated before it looks at the result of the
// hangup command (1.24.0, mm-base-call.c, handle_hangup_ready). hangupRaceErr
// reproduces that, so only AT+CLCC tells whether the call really ended.
func TestFailedHangupIsConfirmedByTheModem(t *testing.T) {
	t.Parallel()
	request := func(provider *Provider) domain.CallCommandRequest {
		return domain.CallCommandRequest{
			RequestID: "request-failed-hangup",
			CallID:    provider.ids.callID(healthyCallPath),
		}
	}
	reject := func(provider *Provider) error {
		_, err := provider.RejectCall(context.Background(), request(provider))
		return err
	}
	// AT+CLCC reports an answered call as 0, a ringing one as 4 and a waiting
	// one as 5.
	for _, end := range []struct {
		name       string
		state      int32
		own, other int
		run        func(*Provider) error
	}{
		{"hangup", 4, 0, 5, func(provider *Provider) error {
			_, err := provider.HangupCall(context.Background(), request(provider))
			return err
		}},
		{"reject", 3, 4, 0, reject},
		{"reject waiting", 6, 5, 0, reject},
		{"watchdog", 4, 0, 5, func(provider *Provider) error {
			return provider.EmergencyHangupAll(context.Background(), "test")
		}},
	} {
		for _, test := range []struct {
			name     string
			callList string
			up       bool
		}{
			{"still up", fmt.Sprintf(`+CLCC: 3,1,%d,0,0,"+818000000001",145`, end.own), true},
			{"still up, national number", fmt.Sprintf(`+CLCC: 3,1,%d,0,0,"08000000001",129`, end.own), true},
			{"still up, number withheld", fmt.Sprintf(`+CLCC: 3,1,%d,0,0`, end.own), true},
			{"ended", "", false},
			{"ended beside data records", idleCLCC, false},
			{"ended beside another call", fmt.Sprintf(`+CLCC: 3,1,%d,0,0,"+818099999999",145`, end.own), false},
			{"ended beside another call of the same number", fmt.Sprintf(`+CLCC: 3,1,%d,0,0,"+818000000001",145`, end.other), false},
			{"ended beside another call, number withheld", fmt.Sprintf(`+CLCC: 3,1,%d,0,0`, end.other), false},
		} {
			t.Run(end.name+"/"+test.name, func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					caller := newFakeCaller(oneLineObjects(healthyCallPath, end.state))
					caller.hangupRaceErr = dbus.NewError(serialErrorPrefix+"ResponseTimeout", nil)
					caller.atResponses[quectelCallListQuery] = test.callList

					err := end.run(newTestProvider(caller))

					// A call waits behind a conversation, which a reset would cut off.
					wantResets := 0
					if test.up && end.state != 6 {
						wantResets = 1
					}
					if resets := countMethod(caller.invocations(), modemInterface+".Reset"); resets != wantResets {
						t.Errorf("Reset calls = %d, want %d", resets, wantResets)
					}
					// The watchdog reports only what it could not end; a reset ends the call.
					if end.name != "watchdog" && (err != nil) != test.up {
						t.Errorf("error = %v, want one: %t", err, test.up)
					}
					if end.name != "watchdog" && errors.Is(err, domain.ErrForcedCallTermination) != (wantResets == 1) {
						t.Errorf("error = %v, want a forced reset reported: %t", err, wantResets == 1)
					}
				})
			})
		}
	}
}

func TestRejectingAWaitingCallOverATKeepsTheConversation(t *testing.T) {
	t.Parallel()
	const talking = `+CLCC: 1,1,0,0,0,"+818012345678",145`
	const waiting = `+CLCC: 2,1,5,0,0,"+818000000022",145`
	for name, refusal := range map[string]error{
		"refused":             dbus.NewError(mobileEquipmentErrorPrefix+"NotSupported", nil),
		"accepted, no effect": nil,
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				objects := emptyLineObjects(false, false)
				objects[testModemPath][modemInterface]["Revision"] = dbus.MakeVariant("QDC507GLEFM21")
				caller := newFakeCaller(objects)
				caller.atResponses[quectelUSBVoiceQuery] = `+QCFG: "usbcfg",0x2C7C,0x125,1,1,1,1,1,0,1`
				caller.atResponses[quectelCallListQuery] = talking + "\r\n" + waiting
				if refusal != nil {
					caller.atCommandErrors[quectelRejectWaitingCall] = refusal
				}
				provider := newTestProvider(caller)
				before, err := provider.Snapshot(t.Context())
				if err != nil || len(before.Calls) != 2 {
					t.Fatalf("Snapshot() = %+v, %v", before.Calls, err)
				}
				for _, call := range before.Calls {
					if call.State != "waiting" {
						continue
					}
					if _, err := provider.RejectCall(t.Context(), domain.CallCommandRequest{
						RequestID: "reject-waiting", CallID: call.ID,
					}); err == nil {
						t.Error("RejectCall() reported success for a call that still waits")
					}
				}
				if resets := countMethod(caller.invocations(), modemInterface+".Reset"); resets != 0 {
					t.Errorf("Reset calls = %d; the conversation was cut off", resets)
				}
				after, err := provider.Snapshot(t.Context())
				if err != nil || len(after.Calls) != 2 {
					t.Errorf("Snapshot() = %+v, %v, want both calls", after.Calls, err)
				}
			})
		})
	}
}

func TestSlowCallLookupDoesNotShortenTheHangup(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		caller := newFakeCaller(oneLineObjects(healthyCallPath, 4))
		caller.terminateOnHangup = true
		provider := newTestProvider(cleanupTestBus{caller, func(ctx context.Context, _ string, _ dbus.ObjectPath, method string, _ []any) error {
			switch method {
			case objectManagerInterface + ".GetManagedObjects":
				return watchdogReplyAfter(ctx, 4900*time.Millisecond)
			case callInterface + ".Hangup":
				return watchdogReplyAfter(ctx, 3*time.Second)
			}
			return nil
		}})

		if _, err := provider.HangupCall(context.Background(), domain.CallCommandRequest{
			RequestID: "request-hangup-on-a-busy-host",
			CallID:    provider.ids.callID(healthyCallPath),
		}); err != nil {
			t.Errorf("HangupCall() error = %v", err)
		}
		if resets := countMethod(caller.invocations(), modemInterface+".Reset"); resets != 0 {
			t.Errorf("Reset calls = %d, want 0", resets)
		}
	})
}
