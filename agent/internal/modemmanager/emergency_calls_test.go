package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"slices"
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
	for _, test := range []struct {
		round, wantReturnAt time.Duration
	}{
		{50 * time.Millisecond, 50 * time.Millisecond},
		{15 * time.Second, 5 * time.Second},
	} {
		t.Run(test.round.String(), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				caller := newWatchdogTestCaller()
				caller.terminateOnHangup = true
				provider := newTestProvider(blockedEnumerationCaller{caller, unreadableModemPath})
				ctx, cancel := context.WithTimeout(context.Background(), test.round)
				defer cancel()
				start := time.Now()
				err := provider.EmergencyHangupAll(ctx, "test")
				if !errors.Is(err, context.DeadlineExceeded) || !strings.Contains(err.Error(), string(unreadableModemPath)) ||
					!strings.Contains(err.Error(), "enumerate") || time.Since(start) != test.wantReturnAt {
					t.Fatalf("returned at %v, want enumeration timeout for A at %v, got %v", time.Since(start), test.wantReturnAt, err)
				}
				invocations := caller.invocations()
				if countInvocations(invocations, healthyCallPath, callInterface+".Hangup") != 1 ||
					countMethod(invocations, modemInterface+".Reset") != 0 {
					t.Fatalf("want one normal MM hangup and zero resets, got %+v", invocations)
				}
				assertWatchdogATLineCleared(t, caller)
			})
		})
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

const watchdogATModem = dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/2")

func newWatchdogTestCaller() *fakeCaller {
	objects := twoModemCallObjects()
	objects[watchdogATModem] = Interfaces{modemInterface: Properties{
		"EquipmentIdentifier": dbus.MakeVariant("867530900000002"),
		"Revision":            dbus.MakeVariant("QDC507"),
		"State":               dbus.MakeVariant(int32(8)),
	}}
	caller := newFakeCaller(objects)
	caller.terminateATOnHangup = true
	caller.atResponses[quectelCallListQuery] = `+CLCC: 1,0,0,0,0,"123",129`
	return caller
}

func assertWatchdogATLineCleared(t *testing.T, caller *fakeCaller) {
	t.Helper()
	var commands []string
	for _, invocation := range caller.invocations() {
		if invocation.Path != watchdogATModem {
			continue
		}
		if invocation.Method == modemInterface+".Reset" {
			t.Fatal("healthy AT modem was reset")
		}
		if invocation.Method == modemInterface+".Command" {
			commands = append(commands, invocation.Args[0].(string))
		}
	}
	if !slices.Equal(commands, []string{quectelCallListQuery, quectelHangupCall, quectelCallListQuery}) ||
		caller.atResponses[quectelCallListQuery] != "" {
		t.Fatalf("AT commands = %v, final CLCC = %q", commands, caller.atResponses[quectelCallListQuery])
	}
}

func watchdogReplyAfter(ctx context.Context, delay time.Duration) error {
	select {
	case <-time.After(delay):
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func TestEmergencyHangupWaitsForHealthyModemBesideSlowEnumeration(t *testing.T) {
	t.Parallel()
	const delayed = 1850 * time.Millisecond
	for _, test := range []struct {
		name             string
		enumerationDelay time.Duration
		hangupDelay      time.Duration
		stateReplyDelay  time.Duration
		wantVerifiedAt   time.Duration // from round start, B's terminal reply; zero resets in every row
	}{
		{"fast A, 2s hangup, immediate state", 0, 2 * time.Second, 0, 2 * time.Second},
		{"slow A, 2s hangup, immediate state", 4 * time.Second, 2 * time.Second, 0, 2 * time.Second},
		{"fast A, 2s hangup, delayed state", 0, 2 * time.Second, delayed, 3850 * time.Millisecond},
		{"slow A, 2s hangup, delayed state", 4 * time.Second, 2 * time.Second, delayed, 3850 * time.Millisecond},
		{"fast A, 3s hangup, immediate state", 0, 3 * time.Second, 0, 3 * time.Second},
		{"slow A, 3s hangup, immediate state", 4 * time.Second, 3 * time.Second, 0, 3 * time.Second},
		{"fast A, 3s hangup, delayed state", 0, 3 * time.Second, delayed, 4850 * time.Millisecond},
		{"slow A, 3s hangup, delayed state", 4 * time.Second, 3 * time.Second, delayed, 4850 * time.Millisecond},
	} {
		t.Run(test.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				caller := newWatchdogTestCaller()
				var endsAt time.Time
				var verifiedAt time.Duration
				var hangups int
				start := time.Now()
				bus := cleanupTestBus{caller, func(ctx context.Context, _ string, path dbus.ObjectPath, method string, _ []any) error {
					switch {
					case path == unreadableModemPath && method == voiceInterface+".ListCalls":
						if err := watchdogReplyAfter(ctx, test.enumerationDelay); err != nil {
							return err
						}
						return errors.New("modem A unavailable")
					case path == healthyCallPath && method == callInterface+".Hangup":
						hangups++
						endsAt = time.Now().Add(test.hangupDelay)
						return watchdogReplyAfter(ctx, test.hangupDelay)
					case path == healthyCallPath && method == propertiesInterface+".GetAll":
						// GetAll samples state on arrival, even if its reply is delayed.
						terminated := !endsAt.IsZero() && !time.Now().Before(endsAt)
						if err := watchdogReplyAfter(ctx, test.stateReplyDelay); err != nil {
							return err
						}
						if terminated {
							caller.mu.Lock()
							terminateTestCall(caller.objects[path])
							caller.mu.Unlock()
							verifiedAt = time.Since(start)
						}
					}
					return nil
				}}
				ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
				defer cancel()
				err := newTestProvider(bus).EmergencyHangupAll(ctx, "test")
				if err == nil || !strings.Contains(err.Error(), string(unreadableModemPath)) || strings.Contains(err.Error(), string(healthyModemPath)) {
					t.Fatalf("want only modem A's enumeration error, got %v", err)
				}
				invocations := caller.invocations()
				if hangups != 1 || countInvocations(invocations, healthyCallPath, callInterface+".Hangup") != 1 ||
					verifiedAt != test.wantVerifiedAt || countMethod(invocations, modemInterface+".Reset") != 0 {
					t.Fatalf("B hangups=%d, terminal reply at %v (want %v), resets=%d", hangups, verifiedAt, test.wantVerifiedAt, countMethod(invocations, modemInterface+".Reset"))
				}
				assertWatchdogATLineCleared(t, caller)
			})
		})
	}
}

func TestEmergencyHangupFaultyModemDeadlines(t *testing.T) {
	t.Parallel()
	const sec = time.Second
	const blocked = time.Hour
	for _, test := range []struct {
		name             string
		round            time.Duration
		enumerationDelay time.Duration
		aFails           bool
		hangupDelay      time.Duration
		resetDelay       time.Duration
		wantVerify       int
		wantResetAt      time.Duration // zero means no reset delivered
		wantReturnAt     time.Duration
		wantBError       string
	}{
		{"1s round ends during hangup", sec, 0, true, blocked, 0, 0, 0, sec, "hangup"},
		{"1s round ends during verification", sec, 0, false, 0, 0, 1, 0, sec, "verif"},
		{"15s round recovers blocked hangup", 15 * sec, 0, true, blocked, 0, 1, 7 * sec, 7 * sec, ""},
		{"fast A, delayed reset reply", 15 * sec, 0, true, 2 * sec, 1750 * time.Millisecond, 1, 4 * sec, 5750 * time.Millisecond, ""},
		{"slow A, delayed reset reply", 15 * sec, 4 * sec, true, 2 * sec, 1750 * time.Millisecond, 1, 4 * sec, 5750 * time.Millisecond, ""},
		{"slow readable A, delayed reset reply", 15 * sec, 3600 * time.Millisecond, false, 2 * sec, 1750 * time.Millisecond, 1, 4 * sec, 5750 * time.Millisecond, ""},
		{"15s round ends during reset", 15 * sec, 0, false, blocked, blocked, 1, 7 * sec, 15 * sec, "reset"},
		{"reset has its own 10s limit", 15 * sec, 0, false, 0, blocked, 1, 2 * sec, 12 * sec, "reset"},
	} {
		t.Run(test.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				caller := newWatchdogTestCaller()
				var hangups, verifications, resets int
				var resetAt time.Duration
				start := time.Now()
				provider := newTestProvider(cleanupTestBus{caller, func(ctx context.Context, _ string, path dbus.ObjectPath, method string, _ []any) error {
					switch {
					case path == unreadableModemPath && method == voiceInterface+".ListCalls":
						if err := watchdogReplyAfter(ctx, test.enumerationDelay); err != nil {
							return err
						}
						if test.aFails {
							return errors.New("modem A unavailable")
						}
					case path == healthyCallPath && method == callInterface+".Hangup":
						hangups++
						return watchdogReplyAfter(ctx, test.hangupDelay)
					case path == healthyCallPath && method == propertiesInterface+".GetAll":
						verifications++
						<-ctx.Done()
						return ctx.Err()
					case path == healthyModemPath && method == modemInterface+".Reset":
						resets++
						resetAt = time.Since(start)
						return watchdogReplyAfter(ctx, test.resetDelay)
					}
					return nil
				}})
				ctx, cancel := context.WithTimeout(context.Background(), test.round)
				defer cancel()
				err := provider.EmergencyHangupAll(ctx, "test")
				if got := time.Since(start); got != test.wantReturnAt {
					t.Errorf("returned at %v, want %v", got, test.wantReturnAt)
				}
				msg := fmt.Sprint(err)
				if (err != nil) != (test.aFails || test.wantBError != "") ||
					strings.Contains(msg, string(unreadableModemPath)) != test.aFails ||
					strings.Contains(msg, string(healthyModemPath)) != (test.wantBError != "") ||
					!strings.Contains(msg, test.wantBError) {
					t.Errorf("A failed=%v, B failed at %q, got %v", test.aFails, test.wantBError, err)
				}
				if test.wantBError != "" && !errors.Is(err, context.DeadlineExceeded) {
					t.Errorf("missing deadline error: %v", err)
				}
				wantResets := 0
				if test.wantResetAt != 0 {
					wantResets = 1
				}
				if hangups != 1 || verifications != test.wantVerify || resets != wantResets || resetAt != test.wantResetAt {
					t.Errorf("hangups=%d, verifications=%d, resets=%d at %v", hangups, verifications, resets, resetAt)
				}
				gotReplies := countInvocations(caller.invocations(), healthyModemPath, modemInterface+".Reset")
				if (gotReplies == 1) != (test.wantResetAt != 0 && test.wantBError == "") {
					t.Errorf("received %d reset replies, error=%v", gotReplies, err)
				}
				assertWatchdogATLineCleared(t, caller)
			})
		})
	}
}

func TestEmergencyHangupATDeadlineReportsInterruptedStep(t *testing.T) {
	t.Parallel()
	for _, step := range []string{"enumerate", "hangup", "verify", "reset"} {
		t.Run(step, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				caller := newWatchdogTestCaller()
				caller.terminateOnHangup = true
				delete(caller.objects, unreadableModemPath)
				var steps []string
				provider := newTestProvider(cleanupTestBus{caller, func(ctx context.Context, _ string, path dbus.ObjectPath, method string, args []any) error {
					if path != watchdogATModem {
						return nil
					}
					var stage string
					switch {
					case method == modemInterface+".Reset":
						stage = "reset"
					case args[0] == quectelHangupCall:
						stage = "hangup"
					case len(steps) == 0:
						stage = "enumerate"
					default:
						stage = "verify"
					}
					steps = append(steps, stage)
					if stage == step {
						<-ctx.Done()
						return ctx.Err()
					}
					if stage == "hangup" && step == "reset" {
						return errors.New("AT hangup rejected")
					}
					return nil
				}})
				start := time.Now()
				ctx, cancel := context.WithTimeout(context.Background(), time.Second)
				defer cancel()
				err := provider.EmergencyHangupAll(ctx, "test")
				if !errors.Is(err, context.DeadlineExceeded) || !strings.Contains(err.Error(), string(watchdogATModem)) ||
					!strings.Contains(err.Error(), step) || time.Since(start) != time.Second || steps[len(steps)-1] != step {
					t.Fatalf("AT steps %v, returned at %v with %v, want deadline during %s", steps, time.Since(start), err, step)
				}
				if countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup") != 1 {
					t.Fatal("healthy MM modem missed its hangup")
				}
			})
		})
	}
}

func TestEmergencyHangupSharedCallIsDeliveredOnceDuringBusSignals(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		caller := newWatchdogTestCaller()
		caller.callLists[unreadableModemPath] = []dbus.ObjectPath{healthyCallPath}
		caller.terminateOnHangup = true
		handler := newCallSignalHandler()
		defer handler.Terminate()
		provider := newTestProvider(cleanupTestBus{caller, func(_ context.Context, _ string, path dbus.ObjectPath, method string, _ []any) error {
			if method == callInterface+".Hangup" {
				// The receive callback must return before the bus delivers this reply.
				handler.DeliverSignal(callInterface, "StateChanged", callStateSignal(path, 4, 7))
			}
			return nil
		}})
		handler.provider.Store(provider)
		if err := provider.EmergencyHangupAll(context.Background(), "test"); err != nil {
			t.Fatal(err)
		}
		if got := countInvocations(caller.invocations(), healthyCallPath, callInterface+".Hangup"); got != 1 {
			t.Fatalf("hangups delivered to the shared call object = %d, want 1", got)
		}
		assertWatchdogATLineCleared(t, caller)
	})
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
