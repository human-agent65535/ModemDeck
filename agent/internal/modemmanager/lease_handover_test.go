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

// Captured on idle QDC507 and EG25 hardware.
const idleCLCC = "+CLCC: 1,1,0,1,0,\"\",128\r\n+CLCC: 2,1,0,1,0,\"\",128"
const activeCLCC = idleCLCC + "\r\n+CLCC: 3,0,0,0,0,\"123\",129"

func TestLeaseRecoveryChecksHardwareWhenMMCallListIsEmpty(t *testing.T) {
	t.Parallel()
	caller := newFakeCaller(emptyLineObjects(true, false))
	caller.owner = true
	caller.atResponses[quectelCallListQuery] = activeCLCC
	manager, err := controllease.New(newTestProvider(caller), controllease.Options{})
	if err != nil {
		t.Fatal(err)
	}
	if err := manager.Recover(context.Background()); err == nil || !strings.Contains(err.Error(), "calls remain after hangup") {
		t.Fatalf("startup recovery error = %v, want calls remain after hangup", err)
	}
	assertHandoverCommands(t, caller, quectelCallListQuery, "HangupAll", quectelCallListQuery)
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
		wantErr string
		want    []string
	}{
		{name: "empty reply", want: []string{quectelCallListQuery}},
		{name: "idle data bearers", initial: idleCLCC, want: []string{quectelCallListQuery}},
		{name: "idle with fax record", initial: idleCLCC + "\r\n+CLCC: 3,1,0,2,0", want: []string{quectelCallListQuery}},
		{name: "MM hangup", initial: activeCLCC, want: []string{quectelCallListQuery, "HangupAll", quectelCallListQuery}},
		{name: "AT hangup with cold probe cache", initial: activeCLCC, atOnly: true, want: []string{quectelCallListQuery, quectelHangupCall, quectelCallListQuery}},
		{name: "AT read error with cold probe cache", atOnly: true, readErr: readErr, wantErr: "read calls", want: []string{quectelCallListQuery}},
		{name: "malformed data record", initial: idleCLCC + "\r\n+CLCC: 3,1,0,1,0,\"\",invalid", wantErr: "invalid number type", want: []string{quectelCallListQuery}},
		{name: "duplicate data index", initial: idleCLCC + "\r\n+CLCC: 2,1,0,2,0", wantErr: "repeated a call index", want: []string{quectelCallListQuery}},
		{name: "invalid mode", initial: idleCLCC + "\r\n+CLCC: 3,1,0,10,0", wantErr: "invalid fields", want: []string{quectelCallListQuery}},
		{name: "hangup error", initial: activeCLCC, endErr: errors.New("rejected"), wantErr: "hang up calls", want: []string{quectelCallListQuery, "HangupAll"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			objects := emptyLineObjects(!test.atOnly, false)
			objects[testModemPath][modemInterface]["Revision"] = dbus.MakeVariant("QDC507GLEFM21")
			caller := newFakeCaller(objects)
			caller.owner = true
			caller.atResponses[quectelCallListQuery] = test.initial
			caller.atCommandErrors[quectelCallListQuery] = test.readErr
			caller.atResponsesAfter[quectelHangupCall] = idleCLCC
			caller.errors[voiceInterface+".HangupAll"] = test.endErr
			bus := cleanupTestBus{caller, func(_ context.Context, _ string, _ dbus.ObjectPath, method string, _ []any) error {
				if method == voiceInterface+".HangupAll" && test.endErr == nil {
					caller.atResponses[quectelCallListQuery] = idleCLCC
				}
				return nil
			}}
			err := newTestProvider(bus).ClearCallsForHandover(context.Background(), time.Second)
			if test.wantErr == "" {
				if err != nil {
					t.Fatal(err)
				}
			} else if err == nil || !strings.Contains(err.Error(), test.wantErr) || !strings.Contains(err.Error(), string(testModemPath)) {
				t.Fatalf("cleanup error = %v, want %q on %s", err, test.wantErr, testModemPath)
			}
			assertHandoverCommands(t, caller, test.want...)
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

func TestLeaseReleaseWaitsForAllModemsAndRepeatsTheRound(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		caller := newFakeCaller(twoModemCallObjects())
		caller.owner = true
		caller.atResponses[quectelCallListQuery] = activeCLCC
		readErr := errors.New("modem A cannot read CLCC")
		healthyVerified := make(chan struct{})
		firstRound := true
		healthyReads, unreadableReads := 0, 0
		bus := cleanupTestBus{caller, func(ctx context.Context, _ string, path dbus.ObjectPath, method string, args []any) error {
			if method == voiceInterface+".HangupAll" {
				caller.atResponses[quectelCallListQuery] = idleCLCC
			}
			if method != modemInterface+".Command" || args[0] != quectelCallListQuery {
				return nil
			}
			if path == healthyModemPath {
				healthyReads++
				if healthyReads == 2 {
					close(healthyVerified)
				}
			} else {
				unreadableReads++
				if firstRound {
					select {
					case <-healthyVerified:
						return readErr
					case <-ctx.Done():
						return ctx.Err()
					}
				}
			}
			return nil
		}}
		manager, err := controllease.New(newTestProvider(bus), controllease.Options{CheckInterval: time.Second})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := manager.Renew("first"); err != nil {
			t.Fatal(err)
		}
		err = manager.Release(context.Background(), "first")
		operationErr, ok := domain.AsOperationError(err)
		if !errors.Is(err, readErr) || !ok || !strings.Contains(operationErr.Message, string(unreadableModemPath)) {
			t.Fatalf("release error = %v, want the failed modem after the healthy modem was verified", err)
		}
		if _, err := manager.Renew("second"); err == nil {
			t.Fatal("handover succeeded despite a failed read")
		}
		firstRound = false
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		go manager.Run(ctx)
		synctest.Wait()
		time.Sleep(time.Second)
		synctest.Wait()
		if _, err := manager.Renew("second"); err != nil {
			t.Fatalf("handover after both modems were verified: %v", err)
		}
		if healthyReads != 3 || unreadableReads != 2 {
			t.Fatalf("CLCC reads healthy=%d failed=%d, want 3 and 2", healthyReads, unreadableReads)
		}
		if calls := countInvocations(caller.invocations(), healthyModemPath, voiceInterface+".HangupAll"); calls != 1 {
			t.Fatalf("healthy modem hangups = %d, want 1", calls)
		}
	})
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
	err := newTestProvider(bus).ClearCallsForHandover(context.Background(), time.Second)
	if err == nil || attemptedDestination != ":1.41" {
		t.Fatalf("hangup requested from %q, cleanup error = %v", attemptedDestination, err)
	}
	assertHandoverCommands(t, caller, quectelCallListQuery)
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
