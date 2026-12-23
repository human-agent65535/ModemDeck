package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/controllease"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

// Captured on idle QDC507 and EG25 hardware.
const idleCLCC = "+CLCC: 1,1,0,1,0,\"\",128\r\n+CLCC: 2,1,0,1,0,\"\",128"
const activeCLCC = idleCLCC + "\r\n+CLCC: 3,0,0,0,0,\"123\",129"

func TestLeaseRecoveryChecksHardwareWhenMMCallListIsEmpty(t *testing.T) {
	t.Parallel()
	caller := newFakeCaller(emptyLineObjects(true, false))
	caller.owner = true
	caller.atResponses[quectelCallListQuery] = activeCLCC
	provider := newTestProvider(caller)
	manager, err := controllease.New(provider, controllease.Options{})
	if err != nil {
		t.Fatal(err)
	}
	if err := manager.Recover(context.Background()); err != nil {
		t.Fatalf("one line kept the agent from starting: %v", err)
	}
	assertHandoverCommands(t, caller, quectelCallListQuery, "HangupAll", quectelCallListQuery)
	assertLineTakesCalls(t, provider, testModemPath, false)
}

func TestLeaseHandoverHardwareReadback(t *testing.T) {
	t.Parallel()
	readErr := errors.New("AT port unavailable")
	for _, test := range []struct {
		name    string
		initial string
		readErr error
		endErr  error
		atOnly  bool
		closed  bool
		want    []string
	}{
		{name: "empty reply", want: []string{quectelCallListQuery}},
		{name: "idle data bearers", initial: idleCLCC, want: []string{quectelCallListQuery}},
		{name: "idle with fax record", initial: idleCLCC + "\r\n+CLCC: 3,1,0,2,0", want: []string{quectelCallListQuery}},
		{name: "MM hangup", initial: activeCLCC, want: []string{quectelCallListQuery, "HangupAll", quectelCallListQuery}},
		{name: "AT hangup with cold probe cache", initial: activeCLCC, atOnly: true, want: []string{quectelCallListQuery, quectelHangupCall, quectelCallListQuery}},
		{name: "AT read error with cold probe cache", atOnly: true, readErr: readErr, closed: true, want: []string{quectelCallListQuery}},
		{name: "malformed data record", initial: idleCLCC + "\r\n+CLCC: 3,1,0,1,0,\"\",invalid", closed: true, want: []string{quectelCallListQuery}},
		{name: "duplicate data index", initial: idleCLCC + "\r\n+CLCC: 2,1,0,2,0", closed: true, want: []string{quectelCallListQuery}},
		{name: "invalid mode", initial: idleCLCC + "\r\n+CLCC: 3,1,0,10,0", closed: true, want: []string{quectelCallListQuery}},
		{name: "hangup error", initial: activeCLCC, endErr: errors.New("rejected"), closed: true, want: []string{quectelCallListQuery, "HangupAll"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			objects := emptyLineObjects(!test.atOnly, false)
			objects[testModemPath][modemInterface]["Revision"] = dbus.MakeVariant("QDC507GLEFM21")
			caller := newFakeCaller(objects)
			caller.owner = true
			caller.atResponses[quectelCallListQuery] = test.initial
			caller.atCommandErrors[quectelCallListQuery] = test.readErr
			caller.atResponsesAfter[quectelHangupCall] = idleCLCC
			caller.atResponsesAfter["ATD+818012345678;"] = idleCLCC + "\r\n+CLCC: 3,0,2,0,0,\"+818012345678\",145"
			caller.errors[voiceInterface+".HangupAll"] = test.endErr
			bus := cleanupTestBus{caller, func(_ context.Context, _ string, _ dbus.ObjectPath, method string, _ []any) error {
				if method == voiceInterface+".HangupAll" && test.endErr == nil {
					caller.atResponses[quectelCallListQuery] = idleCLCC
				}
				return nil
			}}
			provider := newTestProvider(bus)
			if err := provider.ClearCallsForHandover(context.Background(), time.Second); err != nil {
				t.Fatal(err)
			}
			assertHandoverCommands(t, caller, test.want...)
			assertLineTakesCalls(t, provider, testModemPath, !test.closed)
		})
	}
}

func TestLeaseHandoverRetiresATCallIDBeforeNextIncomingCall(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name string
		idle bool
	}{
		{name: "already idle", idle: true},
		{name: "idle after hangup"},
	} {
		t.Run(test.name, func(t *testing.T) {
			const incoming = idleCLCC + "\r\n+CLCC: 3,1,4,0,0,\"+818012345678\",145"
			objects := emptyLineObjects(false, false)
			objects[testModemPath][modemInterface]["Revision"] = dbus.MakeVariant("QDC507GLEFM21")
			caller := newFakeCaller(objects)
			caller.owner = true
			caller.atResponses[quectelCallListQuery] = incoming
			caller.atResponsesAfter[quectelHangupCall] = idleCLCC
			provider := newTestProvider(caller)
			manager, err := controllease.New(provider, controllease.Options{})
			if err != nil {
				t.Fatal(err)
			}
			if _, err := manager.Renew("first"); err != nil {
				t.Fatal(err)
			}
			ctx := context.Background()
			first, err := provider.Snapshot(ctx)
			if err != nil || len(first.Calls) != 1 || first.Calls[0].ID == "" || first.Calls[0].State != "ringing-in" {
				t.Fatalf("first incoming call = %+v, error = %v", first.Calls, err)
			}
			if test.idle {
				caller.atResponses[quectelCallListQuery] = idleCLCC
			}
			caller.resetInvocations()
			changes, err := provider.SubscribeChanges(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			if err := manager.Release(ctx, "first"); err != nil {
				t.Fatal(err)
			}
			if len(changes) != 1 {
				t.Error("the end of the AT call was not announced")
			}
			if test.idle {
				assertHandoverCommands(t, caller, quectelCallListQuery)
			} else {
				assertHandoverCommands(t, caller, quectelCallListQuery, quectelHangupCall, quectelCallListQuery)
			}
			if _, err := manager.Renew("second"); err != nil {
				t.Fatal(err)
			}
			caller.atResponses[quectelCallListQuery] = incoming
			second, err := provider.Snapshot(ctx)
			if err != nil || len(second.Calls) != 1 || second.Calls[0].ID == "" || second.Calls[0].State != "ringing-in" {
				t.Fatalf("next incoming call = %+v, error = %v", second.Calls, err)
			}
			oldID := first.Calls[0].ID
			if second.Calls[0].ID == oldID {
				t.Errorf("next incoming call reused the old call ID %s", oldID)
			}
			caller.resetInvocations()
			_, err = provider.HangupCall(ctx, domain.CallCommandRequest{RequestID: "hangup-old-at-call", CallID: oldID})
			if operationErr, ok := domain.AsOperationError(err); !ok || operationErr.Code != domain.ErrorNotFound {
				t.Errorf("hangup with the old call ID returned %v, want not found", err)
			}
			if commands := countMethod(caller.invocations(), modemInterface+".Command"); commands != 0 {
				t.Errorf("modem commands for the old call ID = %d, want 0", commands)
			}
		})
	}
}

func TestLeaseHandoverTreatsModesThreeThroughNineAsCalls(t *testing.T) {
	t.Parallel()
	for mode := 3; mode <= 9; mode++ {
		t.Run(fmt.Sprint(mode), func(t *testing.T) {
			objects := emptyLineObjects(false, false)
			objects[testModemPath][modemInterface]["Revision"] = dbus.MakeVariant("EG25GGCR07A02M1G")
			caller := newFakeCaller(objects)
			caller.owner = true
			caller.atResponses[quectelCallListQuery] = fmt.Sprintf("%s\r\n+CLCC: 3,0,0,%d,0", idleCLCC, mode)
			caller.atResponsesAfter[quectelHangupCall] = idleCLCC
			if calls, err := parseQuectelCLCC(caller.atResponses[quectelCallListQuery]); err != nil || len(calls) != 0 {
				t.Fatalf("ordinary voice list = %v, %v, want empty", calls, err)
			}
			if err := newTestProvider(caller).ClearCallsForHandover(context.Background(), time.Second); err != nil {
				t.Fatal(err)
			}
			assertHandoverCommands(t, caller, quectelCallListQuery, quectelHangupCall, quectelCallListQuery)
		})
	}
}

func TestLeaseHandoverHoldsBackOnlyTheLineItCouldNotClear(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		caller := newFakeCaller(twoModemCallObjects())
		caller.owner = true
		callList := func(response string) {
			caller.mu.Lock()
			defer caller.mu.Unlock()
			caller.atResponses[quectelCallListQuery] = response
		}
		callList(activeCLCC)
		var silent atomic.Bool
		silent.Store(true)
		provider := newTestProvider(cleanupTestBus{caller, func(ctx context.Context, _ string, path dbus.ObjectPath, method string, args []any) error {
			switch {
			case method == voiceInterface+".HangupAll":
				callList(idleCLCC)
				if path == healthyModemPath {
					caller.mu.Lock()
					defer caller.mu.Unlock()
					delete(caller.objects, healthyCallPath)
					caller.objects[path][voiceInterface]["Calls"] = dbus.MakeVariant([]dbus.ObjectPath{})
				}
			case method == modemInterface+".Command" && path == unreadableModemPath && silent.Load():
				<-ctx.Done()
				return ctx.Err()
			}
			return nil
		}})
		manager, err := controllease.New(provider, controllease.Options{})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := manager.Renew("first"); err != nil {
			t.Fatal(err)
		}
		if err := manager.Release(t.Context(), "first"); err != nil {
			t.Fatalf("release beside a silent modem: %v", err)
		}
		if _, err := manager.Renew("second"); err != nil {
			t.Fatalf("a silent modem blocked the handover: %v", err)
		}
		assertLineTakesCalls(t, provider, unreadableModemPath, false)

		changes, err := provider.SubscribeChanges(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		go provider.RunHandoverRetry(t.Context())
		time.Sleep(handoverRetryInterval + time.Second)
		started := time.Now()
		assertLineTakesCalls(t, provider, healthyModemPath, true)
		if waited := time.Since(started); waited != 0 {
			t.Errorf("the healthy line waited %v for the silent modem", waited)
		}

		callList(activeCLCC)
		silent.Store(false)
		time.Sleep(3 * handoverRetryInterval)
		if len(changes) != 1 {
			t.Error("the cleared line was not announced")
		}
		assertLineTakesCalls(t, provider, unreadableModemPath, true)
		for _, path := range []dbus.ObjectPath{healthyModemPath, unreadableModemPath} {
			if hangups := countInvocations(caller.invocations(), path, voiceInterface+".HangupAll"); hangups != 1 {
				t.Errorf("hangups on %s = %d, want 1", path, hangups)
			}
		}
	})
}

// assertLineTakesCalls checks both what the application is shown and what a
// dial on the line does.
func assertLineTakesCalls(t *testing.T, provider *Provider, path dbus.ObjectPath, want bool) {
	t.Helper()
	snapshot, err := provider.Snapshot(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := provider.snapshotContent(t.Context(), "test")
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range snapshot.Lines {
		if parsed.LinePaths[line.ID] != path {
			continue
		}
		if line.Capabilities.Dial != want || line.Capabilities.AnswerCall != want {
			t.Errorf("%s capabilities = %+v, want dial and answer %t", path, line.Capabilities, want)
		}
		_, err := provider.StartCall(t.Context(), domain.StartCallRequest{
			RequestID:             "request-dial-after-handover",
			LineID:                line.ID,
			Number:                "+818012345678",
			ExpectedSIMIdentifier: line.SIMIdentifier,
		})
		if (err == nil) != want {
			t.Errorf("StartCall() on %s error = %v, want accepted %t", path, err, want)
		}
		return
	}
	t.Fatalf("%s has no line in %+v", path, snapshot.Lines)
}

func TestLeaseHandoverCannotHangUpThroughReplacementOwner(t *testing.T) {
	t.Parallel()
	caller := newFakeCaller(emptyLineObjects(true, false))
	caller.owner = true
	caller.atResponses[quectelCallListQuery] = activeCLCC
	var attemptedDestination string
	bus := cleanupTestBus{caller, func(_ context.Context, destination string, _ dbus.ObjectPath, method string, _ []any) error {
		if method == voiceInterface+".HangupAll" {
			caller.setOwnerName(":1.42")
			attemptedDestination = destination
			if destination == ":1.41" {
				return dbus.NewError(dbusErrorPrefix+"NameHasNoOwner", nil)
			}
		}
		return nil
	}}
	provider := newTestProvider(bus)
	if err := provider.ClearCallsForHandover(context.Background(), time.Second); err != nil {
		t.Fatal(err)
	}
	if attemptedDestination != ":1.41" {
		t.Fatalf("hangup requested from %q, want the owner that listed the modem", attemptedDestination)
	}
	assertHandoverCommands(t, caller, quectelCallListQuery)
	assertLineTakesCalls(t, provider, testModemPath, false)
}

func assertHandoverCommands(t *testing.T, caller *fakeCaller, commands ...string) {
	t.Helper()
	invocations := caller.invocations()
	methods := []string{busInterface + ".GetNameOwner", objectManagerInterface + ".GetManagedObjects"}
	for _, command := range commands {
		method := modemInterface + ".Command"
		if command == "HangupAll" {
			method = voiceInterface + ".HangupAll"
		}
		methods = append(methods, method)
	}
	assertMethods(t, invocations, methods...)
	for _, invocation := range invocations[1:] {
		if invocation.Destination != ":1.41" {
			t.Errorf("%s destination = %q, want :1.41", invocation.Method, invocation.Destination)
		}
	}
	for index, command := range commands {
		invocation := invocations[index+2]
		if invocation.Method == modemInterface+".Command" &&
			(len(invocation.Args) != 2 || invocation.Args[0] != command || invocation.Args[1] != modemCommandTimeoutSeconds) {
			t.Errorf("AT command args = %v, want [%s 5]", invocation.Args, command)
		}
	}
}
