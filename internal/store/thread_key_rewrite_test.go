package store

import (
	"context"
	"testing"
	"time"
)

type threadKeyRewriteFixture struct {
	repository   *Store
	line         HardwareLine
	messages     []HardwareMessage
	stableLineID string
	userCtx      context.Context
}

// newThreadKeyRewriteFixture stores a line without a home country, so one
// subscriber has a national thread and an E.164 thread. A member reads and
// favorites the national thread and marks the E.164 thread unread.
func newThreadKeyRewriteFixture(t *testing.T) threadKeyRewriteFixture {
	t.Helper()
	repository := newHardwareTestStore(t)
	ctx := context.Background()
	observed := time.Date(2026, time.December, 4, 10, 0, 0, 0, time.UTC)
	line := HardwareLine{
		ID:                  "line-thread-key",
		EquipmentIdentifier: "990000000000913",
		ReportedPhoneNumber: "13800138000",
		ICCID:               "8986000000000000913",
		IMSI:                "460010000000913",
	}
	message := func(id, number string, offset time.Duration) HardwareMessage {
		return HardwareMessage{
			LineID:            line.ID,
			EndpointMessageID: "thread-key:/sms/" + id,
			IMSI:              line.IMSI,
			ICCID:             line.ICCID,
			LocalPhone:        line.ReportedPhoneNumber,
			Number:            number,
			Text:              "message " + id,
			Direction:         "incoming",
			State:             "received",
			StateCode:         3,
			Timestamp:         observed.Add(offset),
			ObservedAt:        observed.Add(offset),
		}
	}
	messages := []HardwareMessage{
		message("1", "13900139000", 0),
		message("2", "+8613900139000", time.Second),
		message("3", "13900139000", 2*time.Second),
	}
	if err := repository.ApplyHardwareSnapshot(ctx, HardwareSnapshot{
		BootEpoch:  "thread-key",
		Revision:   "thread-key-1",
		ObservedAt: observed,
		Lines:      []HardwareLine{line},
		Messages:   messages,
	}); err != nil {
		t.Fatalf("ApplyHardwareSnapshot() error = %v", err)
	}
	stableLineID := stableLineIDForICCID(t, repository, line.ICCID)
	user, err := repository.CreateMember(ctx, CreateMemberInput{
		Username:     "thread-key-reader",
		PasswordHash: "thread-key-reader-hash",
		LineIDs:      []string{stableLineID},
	})
	if err != nil {
		t.Fatalf("CreateMember() error = %v", err)
	}
	userCtx := memberTestContext(user)
	national := MessageThreadIdentity{LineID: stableLineID, Peer: "13900139000"}
	global := MessageThreadIdentity{LineID: stableLineID, Peer: "+8613900139000"}
	for _, update := range []struct {
		identity MessageThreadIdentity
		action   MessageThreadAction
	}{
		{national, MessageThreadMarkRead},
		{national, MessageThreadFavorite},
		{global, MessageThreadMarkUnread},
	} {
		if err := repository.UpdateMessageThreads(
			userCtx,
			[]MessageThreadIdentity{update.identity},
			update.action,
		); err != nil {
			t.Fatalf("UpdateMessageThreads(%s, %s) error = %v", update.identity.Peer, update.action, err)
		}
	}
	return threadKeyRewriteFixture{
		repository:   repository,
		line:         line,
		messages:     messages,
		stableLineID: stableLineID,
		userCtx:      userCtx,
	}
}

func (fixture threadKeyRewriteFixture) assertMergedUserState(t *testing.T) {
	t.Helper()
	threads, err := fixture.repository.MessageThreads(fixture.userCtx, ThreadQuery{})
	if err != nil {
		t.Fatalf("MessageThreads() error = %v", err)
	}
	if len(threads) != 1 || threads[0].Peer != "+8613900139000" {
		t.Fatalf("threads = %+v, want one E.164 thread", threads)
	}
	// The national read watermark covers every message, the national favorite
	// and the E.164 marked-unread flag both survive the merge.
	if threads[0].UnreadCount != 0 || !threads[0].Favorite || !threads[0].MarkedUnread {
		t.Fatalf("merged user thread state = %+v, want read, favorite, marked unread", threads[0])
	}
	var orphaned int
	if err := fixture.repository.database.QueryRow(
		`SELECT COUNT(*) FROM modemdeck_user_message_thread_state
		 WHERE line_id = ? AND peer = '13900139000'`,
		fixture.stableLineID,
	).Scan(&orphaned); err != nil {
		t.Fatal(err)
	}
	if orphaned != 0 {
		t.Fatalf("superseded user thread state rows = %d, want 0", orphaned)
	}
}

func TestPeerUpgradeMovesUserThreadState(t *testing.T) {
	t.Parallel()

	fixture := newThreadKeyRewriteFixture(t)
	upgraded := fixture.messages[0]
	upgraded.Number = "+8613900139000"
	upgraded.ObservedAt = upgraded.ObservedAt.Add(time.Minute)
	if _, _, err := fixture.repository.UpsertHardwareMessage(
		context.Background(),
		upgraded,
	); err != nil {
		t.Fatalf("UpsertHardwareMessage() error = %v", err)
	}
	fixture.assertMergedUserState(t)
}

func TestHomeCountryCanonicalizationMovesUserThreadState(t *testing.T) {
	t.Parallel()

	fixture := newThreadKeyRewriteFixture(t)
	fixture.line.HomeCountryISO = "CN"
	if err := fixture.repository.ApplyHardwareSnapshot(context.Background(), HardwareSnapshot{
		BootEpoch:  "thread-key",
		Revision:   "thread-key-2",
		ObservedAt: time.Date(2026, time.December, 4, 10, 5, 0, 0, time.UTC),
		Lines:      []HardwareLine{fixture.line},
	}); err != nil {
		t.Fatalf("ApplyHardwareSnapshot() error = %v", err)
	}
	fixture.assertMergedUserState(t)
}
