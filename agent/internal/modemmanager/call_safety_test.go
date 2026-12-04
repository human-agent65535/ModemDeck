package modemmanager

import (
	"context"
	"fmt"
	"strings"
	"testing"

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

func TestHangupIsVerifiedWhileAnotherModemCannotBeEnumerated(t *testing.T) {
	t.Parallel()
	caller := newFakeCaller(twoModemCallObjects())
	// Modem A enumerates once for the command snapshot and then keeps failing.
	caller.errorSequences = map[string][]error{
		voiceInterface + ".ListCalls": append([]error{nil}, listCallsFailures(64)...),
	}
	caller.terminateOnHangup = true
	provider := newTestProvider(caller)
	var callID string
	for _, call := range ParseManagedObjects(twoModemCallObjects(), provider.ids).Calls {
		callID = call.ID
	}

	if _, err := provider.HangupCall(context.Background(), domain.CallCommandRequest{
		RequestID: "request-hangup-beside-unreadable-modem",
		CallID:    callID,
	}); err != nil {
		t.Fatalf("HangupCall() error = %v", err)
	}
	if count := countMethod(caller.invocations(), modemInterface+".Reset"); count != 0 {
		t.Fatalf("Reset calls = %d, want 0", count)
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
