package httpapi

import (
	"fmt"
	"net/http"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestUnreadSummaryCountsWhatTheSignedInPersonHasNotSeen(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	now := time.Now().UTC().Add(-time.Hour)
	var snapshot store.HardwareSnapshot
	addMessage := func(line store.HardwareLine, number string) {
		at := now.Add(time.Duration(len(snapshot.Messages)) * time.Second)
		snapshot.Messages = append(snapshot.Messages, store.HardwareMessage{
			LineID: line.ID, EndpointMessageID: fmt.Sprintf("message-%d", len(snapshot.Messages)),
			Number: number, Text: "hello", Direction: "incoming", State: "received", Timestamp: at, ObservedAt: at,
		})
	}
	addCall := func(line store.HardwareLine, direction string, answered bool) {
		at := now.Add(time.Duration(len(snapshot.Calls)) * time.Minute)
		call := store.HardwareCall{
			LineID: line.ID, AppID: fmt.Sprintf("call-%d", len(snapshot.Calls)),
			EndpointCallID: fmt.Sprintf("endpoint-call-%d", len(snapshot.Calls)),
			Number:         "+12025550107", Direction: direction, Phase: "ended", StateReason: "terminated",
			TerminatedAt: at.Add(30 * time.Second), ObservedAt: at.Add(30 * time.Second),
		}
		if answered {
			call.ConnectedAt = at.Add(5 * time.Second)
		}
		snapshot.Calls = append(snapshot.Calls, call)
	}
	expect := func(step string, messages, missedCalls int64) {
		t.Helper()
		var summary struct {
			Messages    *int64 `json:"messages"`
			MissedCalls *int64 `json:"missed_calls"`
		}
		home.get(t, "/api/v1/unread-summary", &summary)
		if summary.Messages == nil || summary.MissedCalls == nil {
			t.Fatalf("%s: summary = %+v, want both counts", step, summary)
		}
		if *summary.Messages != messages || *summary.MissedCalls != missedCalls {
			t.Fatalf("%s: %d messages and %d missed calls, want %d and %d",
				step, *summary.Messages, *summary.MissedCalls, messages, missedCalls)
		}
	}
	expect("a new server", 0, 0)

	const friend, bank = "+12025550106", "+12025550109"
	addMessage(home.shared, friend)
	addMessage(home.shared, friend)
	addMessage(home.shared, bank)
	addMessage(home.private, friend)
	addCall(home.shared, "incoming", false)
	addCall(home.shared, "incoming", false)
	addCall(home.shared, "incoming", true)
	addCall(home.shared, "outgoing", false)
	addCall(home.private, "incoming", false)
	home.sync(t, snapshot)
	expect("three messages and two missed calls on the member's line", 3, 2)

	thread := func(peer string) string { return fmt.Sprintf(`{"line_id":%q,"peer":%q}`, home.sharedID, peer) }
	home.send(t, http.MethodPatch, "/api/v1/messages/read", thread(friend))
	expect("the conversation with the friend is read", 1, 2)
	home.send(t, http.MethodPatch, "/api/v1/messages/threads/state", `{"action":"unread","threads":[`+thread(friend)+`]}`)
	expect("the conversation with the friend is marked unread", 2, 2)
	home.send(t, http.MethodPatch, "/api/v1/calls/missed/read", "")
	expect("the calls page was opened", 2, 0)
}
