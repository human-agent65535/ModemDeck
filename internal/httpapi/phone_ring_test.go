package httpapi

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/human-agent65535/modemdeck/internal/applepush"
	"github.com/human-agent65535/modemdeck/internal/callevents"
	"github.com/human-agent65535/modemdeck/internal/calllease"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/mobilepairing"
	platformdb "github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestPhoneRingsOncePerCall(t *testing.T) {
	const callID = "call-example"
	for _, test := range []struct {
		name    string
		offline bool
		ringing func(*testing.T, *ringingPhone, *calllease.Manager)
	}{
		{name: "the caller hangs up"},
		{name: "the caller hangs up and the phone cannot reach the server", offline: true},
		{name: "the user declines", ringing: func(_ *testing.T, phone *ringingPhone, _ *calllease.Manager) {
			phone.decline()
		}},
		{name: "another device answers", ringing: func(t *testing.T, _ *ringingPhone, leases *calllease.Manager) {
			if _, err := leases.ClaimFor(t.Context(), callID, calllease.Owner{HolderID: "another-device", SubjectID: "user"}); err != nil {
				t.Fatal(err)
			}
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx := t.Context()
				db, err := platformdb.Open(ctx, platformdb.Config{TargetPath: filepath.Join(t.TempDir(), "phone.db")})
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { _ = db.Close() })
				repository, err := store.New(db)
				if err != nil {
					t.Fatal(err)
				}
				line := store.HardwareLine{
					ID:                  "endpoint-line",
					EquipmentIdentifier: "990000000000001",
					ICCID:               "8901000000000000001",
					IMSI:                "440500000000001",
				}
				base, err := repository.ApplyHardwareSnapshotWithResult(ctx, store.HardwareSnapshot{
					BootEpoch: "boot", Revision: "line", ObservedAt: time.Now(), Lines: []store.HardwareLine{line},
				})
				if err != nil {
					t.Fatal(err)
				}
				lineID := base.LineIDsByEndpoint[line.ID]
				member, err := repository.CreateMember(ctx, store.CreateMemberInput{
					Username: "member", PasswordHash: "hash", IOSPairingEnabled: true, LineIDs: []string{lineID},
				})
				if err != nil {
					t.Fatal(err)
				}
				token, digest, err := mobilepairing.NewToken()
				if err != nil {
					t.Fatal(err)
				}
				if _, err := repository.CreateIOSPairingCredential(ctx, member.ID, digest); err != nil {
					t.Fatal(err)
				}
				if _, err := repository.ConfirmIOSPairingCredential(ctx, digest, mobilepairing.DeviceInfo{Name: "phone"}); err != nil {
					t.Fatal(err)
				}
				if err := repository.UpdateIOSPushRegistration(ctx, digest, mobilepairing.PushRegistration{
					VoIPToken: strings.Repeat("ab", 32), Environment: "production", BundleID: "com.example.modemdeck",
				}); err != nil {
					t.Fatal(err)
				}

				leases, err := calllease.New(repository, &fakeCommunications{}, calllease.Options{})
				if err != nil {
					t.Fatal(err)
				}
				if err := leases.ReconcileAuthoritativeCalls(ctx, nil); err != nil {
					t.Fatal(err)
				}
				phone := &ringingPhone{token: token, offline: test.offline}
				calls, state := callevents.NewBuffer(8), runtimeevents.NewHub()
				push, err := applepush.NewRuntime(repository, phone, messageevents.NewBuffer(8), calls, applepush.Options{
					Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
				})
				if err != nil {
					t.Fatal(err)
				}
				api, err := New(repository, Options{
					RuntimeEvents: state, CallLeases: leases, CallFollowers: push, disableAuthentication: true,
				})
				if err != nil {
					t.Fatal(err)
				}
				phone.server = httptest.NewTestServer(t, api)
				pushContext, stopPush := context.WithCancel(ctx)
				pushStopped := make(chan struct{})
				pushReady := make(chan struct{})
				go func() {
					defer close(pushStopped)
					push.RunReady(pushContext, pushReady)
				}()
				t.Cleanup(func() {
					stopPush()
					<-pushStopped
					phone.decline()
					api.CloseStreams()
				})
				<-pushReady

				call := store.HardwareCall{
					AppID: callID, LineID: lineID, EndpointLineID: line.ID, EndpointCallID: "endpoint-call",
					Number: "+12025550107", Direction: "incoming",
				}
				observe := func(phase string, event callevents.Kind) {
					t.Helper()
					call.Phase, call.ObservedAt = phase, time.Now()
					if _, err := repository.ApplyHardwareSnapshotWithResult(ctx, store.HardwareSnapshot{
						BootEpoch: "boot", Revision: phase, ObservedAt: call.ObservedAt,
						Lines: []store.HardwareLine{line}, Calls: []store.HardwareCall{call},
					}); err != nil {
						t.Fatal(err)
					}
					calls.Publish(callevents.Event{Kind: event, CallID: callID, LineID: lineID, Phase: phase})
					state.Publish(runtimeevents.Change{Sections: runtimeevents.SectionCalls})
				}

				observe("ringing", callevents.KindIncoming)
				time.Sleep(3 * time.Second)
				if rings, showing := phone.state(); rings != 1 || !showing {
					t.Fatalf("while the call rings: phone rang %d times, shows it = %t", rings, showing)
				}
				if test.ringing != nil {
					test.ringing(t, phone, leases)
					state.Publish(runtimeevents.Change{Sections: runtimeevents.SectionCalls})
					time.Sleep(3 * time.Second)
				}
				observe("ended", callevents.KindTerminal)
				time.Sleep(3 * time.Second)
				if rings, showing := phone.state(); rings != 1 || showing {
					t.Fatalf("after the call ended: phone rang %d times, still shows it = %t", rings, showing)
				}
			})
		})
	}
}

// ringingPhone receives VoIP pushes as the iOS app does. An incoming call is
// shown and followed over its event stream. iOS requires a call to be reported
// for every push, so a push about a call that is no longer shown rings again.
type ringingPhone struct {
	server  *httptest.Server
	token   mobilepairing.Token
	offline bool

	mu          sync.Mutex
	rings       int
	showing     bool
	closeStream context.CancelFunc
}

func (phone *ringingPhone) BundleID() string { return "com.example.modemdeck" }

// Send accepts a push as Apple does, which then takes a moment to deliver it.
func (phone *ringingPhone) Send(_ context.Context, notification applepush.Notification) error {
	contents, err := json.Marshal(notification.Payload)
	if err != nil {
		return err
	}
	var push struct {
		Incoming struct {
			CallID string `json:"call_id"`
		} `json:"modemdeck_call"`
	}
	if err := json.Unmarshal(contents, &push); err != nil {
		return err
	}
	time.AfterFunc(time.Second, func() { phone.receive(push.Incoming.CallID) })
	return nil
}

func (phone *ringingPhone) receive(incomingCallID string) {
	phone.mu.Lock()
	defer phone.mu.Unlock()
	if incomingCallID == "" && phone.showing {
		phone.dismissLocked()
		return
	}
	phone.rings++
	if incomingCallID != "" {
		phone.showing = true
		if !phone.offline {
			ctx, cancel := context.WithCancel(context.Background())
			phone.closeStream = cancel
			go phone.follow(ctx, incomingCallID)
		}
	}
}

func (phone *ringingPhone) follow(ctx context.Context, callID string) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://modemdeck.example.com/api/v1/runtime/events?call_id="+callID, nil)
	if err != nil {
		return
	}
	request.Header.Set("Authorization", "Bearer "+string(phone.token))
	response, err := phone.server.Client().Do(request)
	if err != nil {
		return
	}
	defer response.Body.Close()
	lines := bufio.NewScanner(response.Body)
	for lines.Scan() {
		data, found := strings.CutPrefix(lines.Text(), "data: ")
		var state runtimeCallStateResponse
		if !found || json.Unmarshal([]byte(data), &state) != nil || state.ID != callID {
			continue
		}
		if state.Ended || state.ControlState == string(calllease.ControlOccupied) {
			phone.decline()
			return
		}
	}
}

func (phone *ringingPhone) decline() {
	phone.mu.Lock()
	defer phone.mu.Unlock()
	phone.dismissLocked()
}

func (phone *ringingPhone) dismissLocked() {
	phone.showing = false
	if phone.closeStream != nil {
		phone.closeStream()
	}
}

func (phone *ringingPhone) state() (rings int, showing bool) {
	phone.mu.Lock()
	defer phone.mu.Unlock()
	return phone.rings, phone.showing
}
