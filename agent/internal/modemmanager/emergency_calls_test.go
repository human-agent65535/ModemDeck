package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"

	"github.com/godbus/dbus/v5"
)

func TestEmergencyHangupAllEndsModemManagerCalls(t *testing.T) {
	t.Parallel()
	objects := oneLineObjects("/org/freedesktop/ModemManager1/Call/1", 4)
	caller := newFakeCaller(objects)
	caller.terminateOnHangup = true
	provider := newTestProvider(caller)

	if err := provider.EmergencyHangupAll(context.Background(), "test"); err != nil {
		t.Fatalf("EmergencyHangupAll() error = %v", err)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		callInterface+".Hangup",
		objectManagerInterface+".GetManagedObjects",
	)
}

func TestEmergencyHangupAllEndsQuectelATCalls(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(false, true)
	properties := objects[testModemPath][modemInterface]
	properties["Revision"] = dbus.MakeVariant("QDC507GLEFM21")
	caller := newFakeCaller(objects)
	caller.atResponses[quectelCallListQuery] =
		`+CLCC: 1,0,0,0,0,"+818012345678",145`
	caller.terminateATOnHangup = true
	provider := newTestProvider(caller)

	if err := provider.EmergencyHangupAll(context.Background(), "test"); err != nil {
		t.Fatalf("EmergencyHangupAll() error = %v", err)
	}
	assertATInvocation(t, caller.invocations(), quectelCallListQuery)
	assertATInvocation(t, caller.invocations(), quectelHangupCall)
	if countMethod(caller.invocations(), modemInterface+".Reset") != 0 {
		t.Fatal("successful AT hangup reset the modem")
	}
}

func TestEmergencyHangupAllCleansOtherLinesWhenOneModemCannotBeEnumerated(t *testing.T) {
	t.Parallel()
	failingModem := dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/0")
	callModem := dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/1")
	atModem := dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/2")
	callPath := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/1")
	modem := func(index int, revision string) Properties {
		return Properties{
			"EquipmentIdentifier": dbus.MakeVariant(fmt.Sprintf("86753090000000%d", index)),
			"Physdev":             dbus.MakeVariant(fmt.Sprintf("/sys/devices/usb1/1-%d", index)),
			"Revision":            dbus.MakeVariant(revision),
			"State":               dbus.MakeVariant(int32(8)),
		}
	}
	objects := ManagedObjects{
		// The call list is not exported, so it needs ListCalls, which fails.
		failingModem: {
			modemInterface: modem(0, "fixture-fw"),
			voiceInterface: Properties{},
		},
		callModem: {
			modemInterface: modem(1, "fixture-fw"),
			voiceInterface: {
				"Calls": dbus.MakeVariant([]dbus.ObjectPath{callPath}),
			},
		},
		callPath: {
			callInterface: {
				"Number":    dbus.MakeVariant("+818012345678"),
				"Direction": dbus.MakeVariant(int32(1)),
				"State":     dbus.MakeVariant(int32(4)),
			},
		},
		atModem: {
			modemInterface: modem(2, "QDC507GLEFM21"),
		},
	}
	caller := newFakeCaller(objects)
	caller.errorSequences = map[string][]error{
		voiceInterface + ".ListCalls": {
			dbus.NewError(modemManagerCoreErrorPrefix+"WrongState", nil),
		},
	}
	caller.terminateOnHangup = true
	caller.atResponses[quectelCallListQuery] =
		`+CLCC: 1,0,0,0,0,"+818011111111",145`
	caller.terminateATOnHangup = true
	provider := newTestProvider(caller)

	err := provider.EmergencyHangupAll(context.Background(), "test")
	if err == nil || !strings.Contains(err.Error(), string(failingModem)) {
		t.Fatalf("EmergencyHangupAll() error = %v, want the failing modem reported", err)
	}
	invocations := caller.invocations()
	hungUp := false
	for _, invocation := range invocations {
		if invocation.Method == callInterface+".Hangup" && invocation.Path == callPath {
			hungUp = true
		}
	}
	if !hungUp {
		t.Fatalf("call on the healthy modem was not hung up: %+v", invocations)
	}
	assertATInvocation(t, invocations, quectelHangupCall)
	if count := countMethod(invocations, modemInterface+".Reset"); count != 0 {
		t.Fatalf("Reset calls = %d, want 0", count)
	}
}

func TestEmergencyHangupAllResetsUnverifiableATLine(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(false, true)
	properties := objects[testModemPath][modemInterface]
	properties["Revision"] = dbus.MakeVariant("QDC507GLEFM21")
	caller := newFakeCaller(objects)
	caller.atCommandErrors[quectelCallListQuery] = errors.New("AT relay failed")
	caller.atCommandErrors[quectelHangupCall] = errors.New("AT hangup failed")
	provider := newTestProvider(caller)

	if err := provider.EmergencyHangupAll(context.Background(), "test"); err != nil {
		t.Fatalf("EmergencyHangupAll() error = %v", err)
	}
	if countMethod(caller.invocations(), modemInterface+".Reset") != 1 {
		t.Fatalf(
			"modem reset count = %d, want 1",
			countMethod(caller.invocations(), modemInterface+".Reset"),
		)
	}
}
