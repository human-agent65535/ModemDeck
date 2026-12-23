package communication

import (
	"context"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/agentclient"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func messageHistory(
	t *testing.T,
	agent Agent,
) (refresh func(), history func() []store.Message, repository *store.Store, state *runtimeevents.Hub) {
	t.Helper()
	ctx := context.Background()
	db, err := database.Open(ctx, database.Config{TargetPath: filepath.Join(t.TempDir(), "modemdeck.db")})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	repository, err = store.New(db)
	if err != nil {
		t.Fatal(err)
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatal(err)
	}
	state = runtimeevents.NewHub()
	if err := service.SetRuntimeEventPublisher(state); err != nil {
		t.Fatal(err)
	}
	refresh = func() {
		t.Helper()
		if _, err := service.Refresh(ctx); err != nil {
			t.Fatalf("Refresh() error = %v", err)
		}
	}
	history = func() []store.Message {
		t.Helper()
		messages, err := repository.Messages(ctx, store.MessageQuery{Chronological: true})
		if err != nil {
			t.Fatalf("Messages() error = %v", err)
		}
		return messages
	}
	return refresh, history, repository, state
}

func TestOutgoingMessageJoinsTheHistoryOnceTheModemSentIt(t *testing.T) {
	t.Parallel()
	agent := connectedAgent(time.Date(2026, time.December, 23, 5, 0, 0, 0, time.UTC))
	agent.snapshot.Messages = []agentclient.Message{{
		ID:        "message-outgoing",
		LineID:    "line-1",
		Number:    "+818012345678",
		Text:      "on my way",
		Direction: "outgoing",
	}}
	refresh, history, _, pages := messageHistory(t, agent)

	for _, state := range []string{"unknown", "stored", "sending"} {
		agent.snapshot.Messages[0].State = state
		agent.snapshot.Revision = "revision-" + state
		refresh()
		if messages := history(); len(messages) != 0 {
			t.Fatalf("history while the modem reports %q = %+v, want none", state, messages)
		}
	}

	agent.snapshot.Messages[0].State = "sent"
	agent.snapshot.Revision = "revision-sent"
	loaded := pages.Current().DataRevision
	refresh()
	messages := history()
	if len(messages) != 1 ||
		messages[0].Content != "on my way" ||
		messages[0].DeliveryStatus != store.MessageDeliverySubmitted {
		t.Fatalf("history after the modem sent it = %+v", messages)
	}
	if pages.Current().DataRevision == loaded {
		t.Fatal("open pages were not told to load it")
	}
}

func TestMessageWithoutTextIsStoredUnreadAndRemovedFromTheModem(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.December, 23, 5, 0, 0, 0, time.UTC)
	base := connectedAgent(now)
	for id, text := range map[string]string{"picture-notice": "", "blank": "  "} {
		base.snapshot.Messages = append(base.snapshot.Messages, agentclient.Message{
			ID:        id,
			LineID:    "line-1",
			Number:    "+818012345678",
			Text:      text,
			Direction: "incoming",
			State:     "received",
			Timestamp: now.Format(time.RFC3339),
		})
	}
	agent := &messageDeletingAgent{fakeAgent: base, deleted: make(chan string, 4)}
	refresh, history, repository, _ := messageHistory(t, agent)

	refresh()

	if messages := history(); len(messages) != 2 ||
		messages[0].Content != "" || messages[1].Content != "" {
		t.Fatalf("history = %+v, want both messages without text", messages)
	}
	threads, err := repository.MessageThreads(context.Background(), store.ThreadQuery{})
	if err != nil {
		t.Fatal(err)
	}
	if len(threads) != 1 || threads[0].UnreadCount != 2 {
		t.Fatalf("threads = %+v, want one with two unread messages", threads)
	}
	var deleted []string
	for len(deleted) < 2 {
		select {
		case id := <-agent.deleted:
			deleted = append(deleted, id)
		case <-time.After(5 * time.Second):
			t.Fatalf("removed from the modem = %v, want both messages", deleted)
		}
	}
	slices.Sort(deleted)
	if !slices.Equal(deleted, []string{"blank", "picture-notice"}) {
		t.Fatalf("removed from the modem = %v", deleted)
	}
}
