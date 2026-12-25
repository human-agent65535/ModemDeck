package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/agentclient"
	"github.com/human-agent65535/modemdeck/internal/communication"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	platformdb "github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestSMSCommandReplaysAgentOutcomesWithoutResubmitting(t *testing.T) {
	for _, test := range []struct {
		name, response, status, replayCode string
		agentStatus                        int
	}{
		{"Sms.Send timeout", `{"error":{"code":"unavailable","operation":"send_message","outcome":"unknown","message":"SMS send timeout"}}`, store.HardwareCommandIndeterminate, "request_indeterminate", 503},
		{"Sms.Send precondition error", `{"error":{"code":"failed_precondition","operation":"send_message","outcome":"unknown","message":"wrong state"}}`, store.HardwareCommandIndeterminate, "request_indeterminate", 412},
		{"legacy Agent error", `{"error":{"code":"unavailable","operation":"send_message","message":"SMS send timeout"}}`, store.HardwareCommandIndeterminate, "request_indeterminate", 503},
		{"unrecognized Agent outcome", `{"error":{"code":"unavailable","operation":"send_message","outcome":"unexpected"}}`, store.HardwareCommandIndeterminate, "request_indeterminate", 503},
		{"invalid Agent response", `{"error":{"outcome":"not_sent"}}`, store.HardwareCommandIndeterminate, "request_indeterminate", 503},
		{"Agent connection lost", "", store.HardwareCommandIndeterminate, "request_indeterminate", 0},
		{"refused before Sms.Send", `{"error":{"code":"unavailable","operation":"send_message","outcome":"not_sent","message":"modem unavailable"}}`, store.HardwareCommandFailed, "request_failed", 503},
	} {
		t.Run(test.name, func(t *testing.T) {
			ctx := context.Background()
			db, err := platformdb.Open(ctx, platformdb.Config{TargetPath: filepath.Join(t.TempDir(), "sms.db")})
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			repository, err := store.New(db)
			if err != nil {
				t.Fatal(err)
			}
			var agentRequests atomic.Int32
			socketPath := filepath.Join(t.TempDir(), "agent.sock")
			listener, err := net.Listen("unix", socketPath)
			if err != nil {
				t.Fatal(err)
			}
			server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				switch r.URL.Path {
				case "/v1/health":
					_ = json.NewEncoder(w).Encode(agentclient.Health{
						Status: "ok", APIVersion: agentclient.APIVersion, AgentVersion: "test",
						Provider: agentclient.ProviderHealth{Name: "test", Available: true, BootEpoch: "boot-1"},
					})
				case "/v1/snapshot":
					_ = json.NewEncoder(w).Encode(agentclient.Snapshot{
						Revision: "snapshot-1", ObservedAt: time.Now().UTC(),
						Lines: []agentclient.Line{{
							ID: "line-1", EquipmentIdentifier: "990000000000001",
							SIMIdentifier: "8901000000000000001", IMSI: "440500000000001",
							Capabilities: agentclient.LineCapabilities{MessagingInterface: true, SendMessage: true},
						}},
					})
				case "/v1/messages":
					agentRequests.Add(1)
					if test.agentStatus == 0 {
						panic(http.ErrAbortHandler)
					}
					w.WriteHeader(test.agentStatus)
					_, _ = io.WriteString(w, test.response)
				default:
					http.NotFound(w, r)
				}
			})}
			go func() { _ = server.Serve(listener) }()
			t.Cleanup(func() { _ = server.Close(); _ = listener.Close() })
			client, err := agentclient.New(socketPath, time.Second)
			if err != nil {
				t.Fatal(err)
			}
			service, err := communication.New(client, repository, messageevents.NewBuffer(8))
			if err != nil {
				t.Fatal(err)
			}
			status, err := service.Status(ctx)
			if err != nil || len(status.Lines) != 1 {
				t.Fatalf("live status = %+v, error = %v", status, err)
			}
			sender := testAdmin.Copy()
			sender.AllowedLineIDs = []string{status.Lines[0].ID}
			api, err := New(repository, Options{Communications: service, testPrincipal: sender})
			if err != nil {
				t.Fatal(err)
			}
			const requestID = "request-sms-outcome"
			post := func() *httptest.ResponseRecorder {
				body := fmt.Sprintf(`{"request_id":%q,"line_id":%q,"to":"+818012345678","content":"hello"}`, requestID, status.Lines[0].ID)
				request := httptest.NewRequest(http.MethodPost, "/api/v1/messages", strings.NewReader(body))
				request.Header.Set("Content-Type", "application/json")
				response := httptest.NewRecorder()
				api.ServeHTTP(response, request)
				return response
			}

			// The sender has to know whether trying again could deliver the message twice.
			outcome := "unknown"
			if test.status == store.HardwareCommandFailed {
				outcome = "not_sent"
			}
			expect := func(response *httptest.ResponseRecorder, status int, code string) {
				t.Helper()
				var body struct{ Outcome string }
				if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
					t.Fatal(err)
				}
				if body.Outcome != outcome {
					t.Fatalf("response %s has outcome %q, want %q", response.Body, body.Outcome, outcome)
				}
				assertAPIError(t, response, status, code)
			}
			expect(post(), http.StatusServiceUnavailable, "communications_unavailable")
			command, err := repository.HardwareCommand(ctx, requestID)
			if err != nil || command.Status != test.status {
				t.Fatalf("command = %+v, error = %v, want status %q", command, err, test.status)
			}
			expect(post(), http.StatusConflict, test.replayCode)
			if got := agentRequests.Load(); got != 1 {
				t.Fatalf("Agent received %d send requests, want 1", got)
			}
		})
	}
}

func TestSMSIsKnownNotToBeSentWhileTheAgentIsGone(t *testing.T) {
	home := newHousehold(t)
	client, err := agentclient.New(filepath.Join(t.TempDir(), "agent.sock"), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	home.api.communications, err = communication.New(client, home.repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(http.MethodPost, "/api/v1/messages", strings.NewReader(
		fmt.Sprintf(`{"request_id":"while-gone","line_id":%q,"to":"+818012345678","content":"hello"}`, home.sharedID)))
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()
	home.api.ServeHTTP(response, request)
	var body struct{ Outcome string }
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if body.Outcome != "not_sent" {
		t.Fatalf("response %d %s, want outcome not_sent", response.Code, response.Body)
	}
}

func TestSMSOutcomeIsToldForAnInternalErrorToo(t *testing.T) {
	for _, test := range []struct {
		name, outcome string
		err           error
	}{
		{"before the modem got the message", "not_sent", communication.ErrInternal},
		{"after the modem accepted it", "unknown", errors.Join(communication.ErrInternal, communication.ErrMessageUnconfirmed)},
	} {
		t.Run(test.name, func(t *testing.T) {
			api, err := New(&fakeRepository{}, Options{
				Communications: &fakeCommunications{messageError: test.err},
				testPrincipal:  testAdmin,
			})
			if err != nil {
				t.Fatal(err)
			}
			request := httptest.NewRequest(http.MethodPost, "/api/v1/messages", strings.NewReader(
				`{"request_id":"internal-error","line_id":"line-1","to":"+818012345678","content":"hello"}`))
			request.Header.Set("Content-Type", "application/json")
			response := httptest.NewRecorder()
			api.ServeHTTP(response, request)
			var body struct{ Outcome string }
			if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
				t.Fatal(err)
			}
			if response.Code != http.StatusInternalServerError || body.Outcome != test.outcome {
				t.Fatalf("response %d %s, want 500 with outcome %s", response.Code, response.Body, test.outcome)
			}
		})
	}
}
