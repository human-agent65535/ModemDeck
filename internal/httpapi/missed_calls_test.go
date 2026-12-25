package httpapi

import (
	"encoding/json"
	"net/http"
	"slices"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/callmedia"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/store"
)

const friend = "+12025550106"

func missedCall(line store.HardwareLine, id, number string, minutesAgo int) store.HardwareCall {
	ended := time.Now().UTC().Add(-time.Duration(minutesAgo) * time.Minute)
	return store.HardwareCall{
		LineID: line.ID, AppID: id, EndpointCallID: "endpoint-" + id, Number: number,
		Direction: "incoming", Phase: "ended", StateReason: "terminated", TerminatedAt: ended, ObservedAt: ended,
	}
}

// unseen lists the missed calls that a person has not seen, newest first.
func (home *household) unseen(t *testing.T, person auth.Principal) []string {
	t.Helper()
	home.api.testPrincipal = person
	var list struct {
		Calls []struct {
			ID   string `json:"id"`
			Read bool   `json:"read"`
		} `json:"calls"`
	}
	home.get(t, "/api/v1/calls?kind=missed", &list)
	unseen := []string{}
	for _, call := range list.Calls {
		if !call.Read {
			unseen = append(unseen, call.ID)
		}
	}
	var summary struct {
		MissedCalls int `json:"missed_calls"`
	}
	home.get(t, "/api/v1/unread-summary", &summary)
	if summary.MissedCalls != len(unseen) {
		t.Fatalf("the badge says %d, the list has %q", summary.MissedCalls, unseen)
	}
	return unseen
}

func (home *household) person(t *testing.T, username string, lineIDs ...string) auth.Principal {
	t.Helper()
	member, err := home.repository.CreateMember(t.Context(), store.CreateMemberInput{
		Username: username, PasswordHash: "fixture-hash", LineIDs: lineIDs,
	})
	if err != nil {
		t.Fatal(err)
	}
	return auth.Principal{UserID: member.ID, Username: username, Role: auth.RoleMember, AllowedLineIDs: lineIDs}
}

func TestSeeingAMissedCallSettlesTheOthersFromThatNumber(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	privateID := home.sync(t, store.HardwareSnapshot{}).LineIDsByEndpoint[home.private.ID]
	child, parent := home.api.testPrincipal, home.person(t, "parent", home.sharedID, privateID)
	home.sync(t, store.HardwareSnapshot{Calls: []store.HardwareCall{
		missedCall(home.private, "friend-private", friend, 6),
		missedCall(home.shared, "friend-1", friend, 5),
		missedCall(home.shared, "friend-2", friend, 4),
		missedCall(home.shared, "bank", bank, 3),
		missedCall(home.shared, "hidden-1", "", 2),
		missedCall(home.shared, "hidden-2", "", 1),
	}})
	expect := func(step string, person auth.Principal, want ...string) {
		t.Helper()
		if got := home.unseen(t, person); !slices.Equal(got, want) {
			t.Fatalf("%s: %s has not seen %q, want %q", step, person.Username, got, want)
		}
	}

	expect("the calls came", child, "hidden-2", "hidden-1", "bank", "friend-2", "friend-1")
	home.send(t, http.MethodPatch, "/api/v1/calls/friend-1/read", "")
	expect("the child opened a call from the friend", child, "hidden-2", "hidden-1", "bank")
	expect("the child opened a call from the friend", parent,
		"hidden-2", "hidden-1", "bank", "friend-2", "friend-1", "friend-private")

	home.send(t, http.MethodPatch, "/api/v1/calls/batch", `{"action":"read","ids":["friend-2"]}`)
	expect("the parent opened one, too", parent, "hidden-2", "hidden-1", "bank")
	home.send(t, http.MethodPatch, "/api/v1/calls/batch", `{"action":"unread","ids":["friend-1"]}`)
	expect("the parent marked one unread", parent, "hidden-2", "hidden-1", "bank", "friend-1")
	home.send(t, http.MethodPatch, "/api/v1/calls/hidden-1/read", "")
	expect("the parent opened a call without a number", parent, "hidden-2", "bank", "friend-1")
}

func TestCallingBackSettlesTheMissedCalls(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	f := outgoingHTTP(t)
	events := runtimeevents.NewHub()
	f.api.repository, f.api.runtimeEvents = home.repository, events
	f.api.testPrincipal, home.api = home.api.testPrincipal, f.api
	caller, somebodyElse := f.api.testPrincipal, home.person(t, "somebody-else", home.sharedID)
	home.sync(t, store.HardwareSnapshot{Calls: []store.HardwareCall{
		missedCall(home.shared, "friend-1", friend, 3),
		missedCall(home.shared, "friend-2", friend, 2),
		missedCall(home.shared, "bank", bank, 1),
	}})
	f.communications.call.LineID = home.sharedID
	accept := f.communications.onStart
	f.communications.onStart = func() {
		accept()
		home.sync(t, store.HardwareSnapshot{Calls: []store.HardwareCall{{
			LineID: home.shared.ID, AppID: f.communications.call.ID, EndpointCallID: "dialled", Number: friend,
			Direction: "outgoing", Phase: "dialing", ObservedAt: time.Now().UTC(),
		}}})
	}

	prepared := f.request(t, http.MethodPost, "/api/v1/calls/prepare",
		`{"request_id":"call-back","line_id":"`+home.sharedID+`","number":"202-555-0106"}`, http.StatusCreated)
	var preparation struct {
		ID string `json:"preparation_id"`
	}
	if err := json.Unmarshal(prepared.Body.Bytes(), &preparation); err != nil {
		t.Fatal(err)
	}
	conn := f.socket(t, preparation.ID)
	if err := conn.WriteMessage(websocket.BinaryMessage, callmedia.SocketFrame(0, 0, validOutgoingOpus(t))); err != nil {
		t.Fatal(err)
	}
	var ready map[string]any
	if err := conn.ReadJSON(&ready); err != nil || ready["type"] != "uplink_ready" {
		t.Fatal(ready, err)
	}
	if got, want := home.unseen(t, caller), []string{"bank", "friend-2", "friend-1"}; !slices.Equal(got, want) {
		t.Fatalf("before the call, not seen = %q, want %q", got, want)
	}

	before := events.Current().DataRevision
	f.request(t, http.MethodPost, "/api/v1/calls/preparations/"+preparation.ID+"/commit",
		`{"audio_running":true}`, http.StatusCreated)
	if got, want := home.unseen(t, caller), []string{"bank"}; !slices.Equal(got, want) {
		t.Fatalf("after calling back, not seen = %q, want %q", got, want)
	}
	if events.Current().DataRevision == before {
		t.Fatal("open pages do not hear that the missed calls are settled")
	}
	if got, want := home.unseen(t, somebodyElse), []string{"bank", "friend-2", "friend-1"}; !slices.Equal(got, want) {
		t.Fatalf("somebody else has not seen %q, want %q", got, want)
	}
}
