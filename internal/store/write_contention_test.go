package store

import (
	"context"
	"testing"
	"time"
)

// The pool has several connections, so two operations can write at the same
// time. The second one has to wait for the first instead of failing: a sent SMS
// that cannot be recorded is reported as failed and gets sent twice.
func TestWritesWaitForAnotherWriter(t *testing.T) {
	t.Parallel()

	repository := newHardwareTestStore(t)
	ctx := context.Background()
	observed := time.Date(2026, time.December, 20, 10, 0, 0, 0, time.UTC)
	line := hardwareLifecycleTestLine("endpoint-contention", "990000000000051")
	incoming := HardwareMessage{
		LineID:            line.ID,
		EndpointMessageID: "message-contention",
		Number:            "+818012345678",
		Text:              "unread",
		Direction:         "incoming",
		State:             "received",
		Timestamp:         observed,
		ObservedAt:        observed,
	}
	snapshot := HardwareSnapshot{
		BootEpoch:  "boot-contention",
		Revision:   "contention-1",
		ObservedAt: observed,
		Lines:      []HardwareLine{line},
		Messages:   []HardwareMessage{incoming},
	}
	if err := repository.ApplyHardwareSnapshot(ctx, snapshot); err != nil {
		t.Fatal(err)
	}
	lineID := stableLineIDForICCID(t, repository, line.ICCID)
	member, err := repository.CreateMember(ctx, CreateMemberInput{
		Username:     "contention",
		PasswordHash: "hash",
		LineIDs:      []string{lineID},
	})
	if err != nil {
		t.Fatal(err)
	}
	memberContext := memberTestContext(member)

	for _, test := range []struct {
		name  string
		write func() error
	}{
		{name: "record a sent message", write: func() error {
			_, _, err := repository.UpsertHardwareMessage(ctx, HardwareMessage{
				RequestID:         "request-contention",
				LineID:            lineID,
				EndpointLineID:    line.ID,
				EndpointMessageID: "sent-contention",
				Number:            "+818012345678",
				Text:              "sent",
				Direction:         "outgoing",
				State:             "unknown",
				Timestamp:         observed,
				ObservedAt:        observed,
			})
			return err
		}},
		{name: "store a snapshot", write: func() error {
			next := snapshot
			next.Revision = "contention-2"
			next.ObservedAt = observed.Add(time.Minute)
			return repository.ApplyHardwareSnapshot(ctx, next)
		}},
		{name: "mark a conversation read", write: func() error {
			return repository.UpdateMessageThreads(memberContext, []MessageThreadIdentity{{
				LineID: lineID,
				Peer:   incoming.Number,
			}}, MessageThreadMarkRead)
		}},
		{name: "save a contact", write: func() error {
			_, err := repository.CreateContact(memberContext, ContactInput{
				DisplayName: "Contention",
				Phones: []ContactPhoneInput{{
					Label: "mobile", Number: incoming.Number, Primary: true,
				}},
			})
			return err
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			other, err := repository.database.BeginTx(ctx, nil)
			if err != nil {
				t.Fatal(err)
			}
			defer other.Rollback()
			if _, err := other.ExecContext(
				ctx,
				`UPDATE modemdeck_line_settings SET updated_at = CURRENT_TIMESTAMP`,
			); err != nil {
				t.Fatal(err)
			}
			released := make(chan error, 1)
			go func() {
				time.Sleep(50 * time.Millisecond)
				released <- other.Commit()
			}()
			if err := test.write(); err != nil {
				t.Errorf("write during another write error = %v", err)
			}
			if err := <-released; err != nil {
				t.Fatal(err)
			}
		})
	}
}
