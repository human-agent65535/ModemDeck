package store

import (
	"bytes"
	"context"
	"errors"
	"slices"
	"testing"
	"time"
)

func TestOnlyOldNotificationsCommandsAndRepliesAreRemoved(t *testing.T) {
	t.Parallel()
	repository := newHardwareTestStore(t)
	unit, err := repository.CreateTelegramUnit(t.Context(), TelegramUnitRecord{
		ID: "unit", DisplayName: "Unit", Enabled: true, BotID: 100001, ChatID: 1, AdminID: 2,
		BotTokenNonce: []byte("nonce"), BotTokenCiphertext: []byte("ciphertext"), IncomingSMS: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	cutoff := time.Date(2026, time.September, 25, 12, 0, 0, 0, time.UTC)
	const sqliteTime = "2006-01-02 15:04:05"
	// Rows carry the time format of the statement that wrote them.
	created := map[string]string{
		"old": cutoff.Add(-time.Minute).Format(sqliteTime), "old-too": databaseTime(cutoff.Add(-time.Minute)),
		"new": cutoff.Add(time.Minute).Format(sqliteTime), "new-too": databaseTime(cutoff.Add(time.Minute)),
	}
	messageIDs := map[string]int64{"old": 1, "old-too": 2, "new": 3, "new-too": 4}
	for name, createdAt := range created {
		for statement, arguments := range map[string][]any{
			`INSERT INTO modemdeck_hardware_commands (request_id, operation, payload_digest, status, created_at)
			 VALUES (?, 'send_message', X'00', 'completed', ?)`: {name, createdAt},
			`INSERT INTO modemdeck_telegram_reply_bindings (bot_id, chat_id, message_id, line_id, phone_number, created_at)
			 VALUES (100001, 1, ?, 'line-1', '+12025550123', ?)`: {messageIDs[name], createdAt},
		} {
			if _, err := repository.database.ExecContext(t.Context(), statement, arguments...); err != nil {
				t.Fatal(err)
			}
		}
		if _, err := repository.database.ExecContext(t.Context(),
			`INSERT INTO modemdeck_notification_events (event_key, event_type, resource_id, line_id, occurred_at, created_at)
			 VALUES (?, 'incoming_sms', '1', 'line-1', ?, ?)`, name, createdAt, createdAt); err != nil {
			t.Fatal(err)
		}
		if _, err := repository.database.ExecContext(t.Context(),
			`INSERT INTO modemdeck_notification_deliveries (event_key, unit_id, created_at) VALUES (?, ?, ?)`,
			name, unit.ID, createdAt); err != nil {
			t.Fatal(err)
		}
	}

	if err := repository.PurgeOldRecords(t.Context(), cutoff); err != nil {
		t.Fatal(err)
	}

	pending, err := repository.PendingTelegramNotificationDeliveries(t.Context(), []string{unit.ID}, 10)
	if err != nil {
		t.Fatal(err)
	}
	undelivered := []string{}
	for _, delivery := range pending {
		undelivered = append(undelivered, delivery.EventKey)
	}
	slices.Sort(undelivered)
	if !slices.Equal(undelivered, []string{"new", "new-too"}) {
		t.Fatalf("notifications left to deliver = %v", undelivered)
	}
	for name, messageID := range messageIDs {
		old := name == "old" || name == "old-too"
		_, err := repository.ResolveTelegramReply(t.Context(), unit.BotID, unit.ChatID, messageID)
		if errors.Is(err, ErrTelegramReplyBindingNotFound) != old {
			t.Errorf("reply to the %s message: %v", name, err)
		}
		_, err = repository.HardwareCommand(t.Context(), name)
		if errors.Is(err, ErrHardwareCommandConflict) != old {
			t.Errorf("the %s command: %v", name, err)
		}
	}
	for table, want := range map[string]int{
		"modemdeck_notification_events": 2, "modemdeck_notification_deliveries": 2,
		"modemdeck_hardware_commands": 2, "modemdeck_telegram_reply_bindings": 2,
	} {
		var rows int
		if err := repository.database.QueryRowContext(t.Context(), "SELECT COUNT(*) FROM "+table).Scan(&rows); err != nil {
			t.Fatal(err)
		}
		if rows != want {
			t.Errorf("%s has %d rows, want %d", table, rows, want)
		}
	}
}

func TestRecoverInterruptedCommunicationOperationsMarksHardwareCommandIndeterminate(
	t *testing.T,
) {
	t.Parallel()

	repository := newHardwareTestStore(t)
	ctx := context.Background()
	command, created, err := repository.BeginHardwareCommand(
		ctx,
		"request-interrupted",
		"start_call",
		bytes.Repeat([]byte{0x42}, 32),
	)
	if err != nil {
		t.Fatal(err)
	}
	if !created || command.Status != HardwareCommandPending {
		t.Fatalf("created command = %+v, created = %v", command, created)
	}
	if err := repository.RecoverInterruptedCommunicationOperations(ctx); err != nil {
		t.Fatal(err)
	}
	command, err = repository.HardwareCommand(ctx, command.RequestID)
	if err != nil {
		t.Fatal(err)
	}
	if command.Status != HardwareCommandIndeterminate ||
		command.ErrorCode != "process_interrupted" {
		t.Fatalf("recovered command = %+v", command)
	}
}
