package store

import (
	"context"
	"testing"
	"time"
)

func TestConversationStartsAnewAfterItWasDeleted(t *testing.T) {
	t.Parallel()
	repository, database := newContactTestStore(t)
	insertTestLine(t, database, "line_review", "+819011111111")
	user, err := repository.CreateMember(t.Context(), CreateMemberInput{Username: "review", PasswordHash: "hash", LineIDs: []string{"line_review"}})
	if err != nil {
		t.Fatal(err)
	}
	userCtx := memberTestContext(user)
	conversation := []MessageThreadIdentity{{LineID: "line_review", Peer: "+819012345678"}}
	receive := func(id string) {
		t.Helper()
		now := time.Now().UTC()
		if _, _, err := repository.UpsertHardwareMessage(t.Context(), HardwareMessage{
			LineID: "line_review", EndpointLineID: "endpoint-review", EndpointMessageID: id, Number: "+819012345678",
			Text: id, Direction: "incoming", State: "received", Timestamp: now, ObservedAt: now,
		}); err != nil {
			t.Fatal(err)
		}
	}

	receive("first")
	for _, action := range []MessageThreadAction{MessageThreadFavorite, MessageThreadMarkUnread, MessageThreadDelete} {
		if err := repository.UpdateMessageThreads(userCtx, conversation, action); err != nil {
			t.Fatal(err)
		}
	}
	receive("second")
	threads, err := repository.MessageThreads(userCtx, ThreadQuery{})
	if err != nil {
		t.Fatal(err)
	}
	if len(threads) != 1 || threads[0].UnreadCount != 1 || threads[0].Favorite || threads[0].MarkedUnread {
		t.Fatalf("conversation after a new message = %+v, want one unread message and no old marks", threads)
	}
}

func TestFavoritePreservesUnreadInNewThread(t *testing.T) {
	repository, database := newContactTestStore(t)
	ctx := context.Background()
	insertTestLine(t, database, "line_review", "+819011111111")
	user, err := repository.CreateMember(ctx, CreateMemberInput{Username: "review", PasswordHash: "hash", LineIDs: []string{"line_review"}})
	if err != nil {
		t.Fatal(err)
	}
	userCtx := memberTestContext(user)
	now := time.Now().UTC()
	_, _, err = repository.UpsertHardwareMessage(ctx, HardwareMessage{LineID: "line_review", EndpointLineID: "endpoint-review", EndpointMessageID: "sms-review", Number: "+819012345678", Text: "unread", Direction: "incoming", State: "received", Timestamp: now, ObservedAt: now})
	if err != nil {
		t.Fatal(err)
	}
	before, err := repository.MessageUnreadSummary(userCtx)
	if err != nil {
		t.Fatal(err)
	}
	if before.UnreadMessageCount != 1 {
		t.Fatalf("setup unread = %+v", before)
	}
	err = repository.UpdateMessageThreads(userCtx, []MessageThreadIdentity{{LineID: "line_review", Peer: "+819012345678"}}, MessageThreadFavorite)
	if err != nil {
		t.Fatal(err)
	}
	after, err := repository.MessageUnreadSummary(userCtx)
	if err != nil {
		t.Fatal(err)
	}
	if after.UnreadMessageCount != before.UnreadMessageCount {
		t.Fatalf("favorite changed unread count: before=%+v after=%+v", before, after)
	}
}
