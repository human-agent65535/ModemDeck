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
		propertiesInterface+".GetAll",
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

// A blocked modem waits for the D-Bus call deadline. Like the real transport,
// the fake delivers no commands submitted with an already expired context.
type blockedEnumerationCaller struct {
	*fakeCaller
	modem dbus.ObjectPath
}

func (b blockedEnumerationCaller) Call(ctx context.Context, destination string, path dbus.ObjectPath, method string, flags dbus.Flags, args ...any) ([]any, error) {
	if path == b.modem && method == voiceInterface+".ListCalls" {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return b.fakeCaller.Call(ctx, destination, path, method, flags, args...)
}

func TestEmergencyHangupAllCleansOtherLinesWhenOneModemCannotBeEnumerated(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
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
		caller.terminateOnHangup = true
		caller.atResponses[quectelCallListQuery] =
			`+CLCC: 1,0,0,0,0,"+818011111111",145`
		caller.terminateATOnHangup = true
		provider := newTestProvider(blockedEnumerationCaller{caller, failingModem})

		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		err := provider.EmergencyHangupAll(ctx, "test")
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
		assertATInvocation(t, invocations, quectelCallListQuery)
		assertATInvocation(t, invocations, quectelHangupCall)
		if count := countMethod(invocations, modemInterface+".Reset"); count != 0 {
			t.Fatalf("Reset calls = %d, want 0", count)
		}
	})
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

func TestEmergencyHangupWaitsForHealthyModemBesideSlowEnumeration(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name             string
		enumerationDelay time.Duration
		hangupDelay      time.Duration
		stateReplyDelay  time.Duration
	}{
		{"fast enumeration", 0, 2 * time.Second, 0},
		{"slow enumeration", 4 * time.Second, 2 * time.Second, 0},
		{"fast enumeration with delayed state reply", 0, 2 * time.Second, 1850 * time.Millisecond},
		{"slow enumeration with delayed state reply", 4 * time.Second, 2 * time.Second, 1850 * time.Millisecond},
		{"completion during verification", 4 * time.Second, 3 * time.Second, 0},
	} {
		t.Run(test.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				objects := twoModemCallObjects()
				objects["/org/freedesktop/ModemManager1/Modem/2"] = Interfaces{modemInterface: Properties{
					"EquipmentIdentifier": dbus.MakeVariant("867530900000002"),
					"Revision":            dbus.MakeVariant("QDC507"),
					"State":               dbus.MakeVariant(int32(8)),
				}}
				caller := newFakeCaller(objects)
				caller.terminateATOnHangup = true
				caller.atResponses[quectelCallListQuery] = `+CLCC: 1,0,0,0,0,"123",129`
				var endsAt time.Time
				var hangups int
				bus := cleanupTestBus{caller, func(ctx context.Context, _ string, path dbus.ObjectPath, method string, _ []any) error {
					switch {
					case path == unreadableModemPath && method == voiceInterface+".ListCalls":
						select {
						case <-time.After(test.enumerationDelay):
							return errors.New("modem A unavailable")
						case <-ctx.Done():
							return ctx.Err()
						}
					case path == healthyCallPath && method == callInterface+".Hangup":
						// Once delivered, the modem ends the call even if the
						// caller's deadline expires while waiting for its reply.
						hangups++
						endsAt = time.Now().Add(test.hangupDelay)
						select {
						case <-time.After(time.Until(endsAt)):
						case <-ctx.Done():
							return ctx.Err()
						}
					case path == healthyCallPath && method == propertiesInterface+".GetAll":
						if !endsAt.IsZero() && !time.Now().Before(endsAt) {
							terminateTestCall(objects[path])
						}
						select {
						case <-time.After(test.stateReplyDelay):
						case <-ctx.Done():
							return ctx.Err()
						}
					}
					return nil
				}}
				ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
				defer cancel()
				err := newTestProvider(bus).EmergencyHangupAll(ctx, "test")
				if err == nil || !strings.Contains(err.Error(), string(unreadableModemPath)) {
					t.Fatalf("missing enumeration error for modem A: %v", err)
				}
				state, _ := int32Property(objects[healthyCallPath][callInterface], "State")
				invocations := caller.invocations()
				resets := countMethod(invocations, modemInterface+".Reset")
				if hangups != 1 || state != callStateTerminated || resets != 0 {
					t.Fatalf("healthy modem: hangups=%d state=%d resets=%d", hangups, state, resets)
				}
				if test.hangupDelay == 2*time.Second && countInvocations(invocations, healthyCallPath, callInterface+".Hangup") != 1 {
					t.Fatal("enumeration on another modem cut off the normal two-second hangup reply")
				}
				assertATInvocation(t, invocations, quectelCallListQuery)
				assertATInvocation(t, invocations, quectelHangupCall)
			})
		})
	}
}

func TestEmergencyHangupReservesTimeForVerificationAndReset(t *testing.T) {
	t.Parallel()
	for _, timeout := range []time.Duration{15 * time.Second, time.Second} {
		t.Run(timeout.String(), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				objects := twoModemCallObjects()
				delete(objects[unreadableModemPath], voiceInterface)
				objects[unreadableModemPath][modemInterface]["Revision"] = dbus.MakeVariant("QDC507")
				caller := newFakeCaller(objects)
				caller.atResponses[quectelCallListQuery] = `+CLCC: 1,0,0,0,0,"123",129`
				caller.terminateATOnHangup = true
				var hungUp, verified int
				provider := newTestProvider(cleanupTestBus{caller, func(ctx context.Context, _ string, path dbus.ObjectPath, method string, _ []any) error {
					if path != healthyCallPath {
						return nil
					}
					switch method {
					case callInterface + ".Hangup":
						hungUp++
					case propertiesInterface + ".GetAll":
						verified++
					default:
						return nil
					}
					<-ctx.Done()
					return ctx.Err()
				}})
				ctx, cancel := context.WithTimeout(context.Background(), timeout)
				defer cancel()
				err := provider.EmergencyHangupAll(ctx, "test")
				invocations := caller.invocations()
				if err != nil || hungUp != 1 || verified != 1 || countInvocations(invocations, healthyModemPath, modemInterface+".Reset") != 1 {
					t.Fatalf("hangups=%d verifications=%d resets=%d error=%v", hungUp, verified, countMethod(invocations, modemInterface+".Reset"), err)
				}
				assertATInvocation(t, invocations, quectelHangupCall)
				if ctx.Err() != nil || countInvocations(invocations, unreadableModemPath, modemInterface+".Reset") != 0 {
					t.Fatal("healthy AT line was reset or round deadline exhausted")
				}
			})
		})
	}
}

func TestWatchdogReportsUnroutablePhysicalModemAndEndsHealthyCall(t *testing.T) {
	t.Parallel()
	for _, backend := range []string{"AT", "MM"} {
		t.Run(backend, func(t *testing.T) {
			objects := twoModemCallObjects()
			missingID := objects[unreadableModemPath][modemInterface]
			delete(missingID, "EquipmentIdentifier")
			delete(missingID, "Physdev")
			other := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/2")
			objects[other] = Interfaces{callInterface: Properties{"State": dbus.MakeVariant(int32(4))}}
			objects[unreadableModemPath][voiceInterface]["Calls"] = dbus.MakeVariant([]dbus.ObjectPath{other})
			if backend == "AT" {
				delete(objects[unreadableModemPath], voiceInterface)
				missingID["Revision"] = dbus.MakeVariant("QDC507")
			}
			caller := newFakeCaller(objects)
			caller.terminateOnHangup = true
			caller.atResponses[quectelCallListQuery] = `+CLCC: 1,0,0,0,0,"123",129`
			err := newTestProvider(caller).EmergencyHangupAll(context.Background(), "test")
			if err == nil || !strings.Contains(err.Error(), string(unreadableModemPath)) {
				t.Errorf("unroutable %s modem not reported: %v", backend, err)
			}
			if countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup") != 1 {
				t.Fatal("healthy modem did not receive its hangup")
			}
		})
	}
}
