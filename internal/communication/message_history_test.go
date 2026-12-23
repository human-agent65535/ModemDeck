package communication

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/agentclient"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func messageHistory(
	t *testing.T,
	agent Agent,
) (refresh func(), history func() []store.Message) {
	t.Helper()
	ctx := context.Background()
	db, err := database.Open(ctx, database.Config{TargetPath: filepath.Join(t.TempDir(), "modemdeck.db")})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	repository, err := store.New(db)
	if err != nil {
		t.Fatal(err)
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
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
	return refresh, history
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
	refresh, history := messageHistory(t, agent)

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
	refresh()
	messages := history()
	if len(messages) != 1 ||
		messages[0].Content != "on my way" ||
		messages[0].DeliveryStatus != store.MessageDeliverySubmitted {
		t.Fatalf("history after the modem sent it = %+v", messages)
	}
}
