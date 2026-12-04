package database

import (
	"context"
	"database/sql"
	"path/filepath"
	"reflect"
	"testing"
)

func TestOpenRepairsOrphanedMessageThreadState(t *testing.T) {
	t.Parallel()

	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "thread-state-repair.db")
	database, err := Open(ctx, Config{TargetPath: path})
	if err != nil {
		t.Fatalf("Open() error = %v", err)
	}
	// Orphans left behind by number canonicalization and peer upgrade before
	// user thread state followed the thread key.
	if _, err := database.Exec(`
		INSERT INTO modemdeck_users (id, username, password_hash, role)
		VALUES ('user_repair', 'repair-reader', 'hash', 'member');
		INSERT INTO modemdeck_lines (line_id, home_country_iso)
		VALUES ('line_cn', 'CN'), ('line_unknown', '');
		INSERT INTO sms (id, line_id, peer, reported_peer, type) VALUES
			(10, 'line_cn', '+8613900139000', '13900139000', 1),
			(20, 'line_unknown', '+447700900001', '07700900001', 1),
			(30, 'line_unknown', '+447700900002', '0123', 1),
			(31, 'line_unknown', '+447700900003', '0123', 1);
		INSERT INTO sms_contacts (line_id, imsi, peer) VALUES
			('line_cn', '', '+8613900139000'),
			('line_unknown', '', '+447700900001'),
			('line_unknown', '', '+447700900002'),
			('line_unknown', '', '+447700900003');
		INSERT INTO modemdeck_user_message_thread_state (
			user_id, line_id, peer, last_read_sms_id, marked_unread, is_favorite
		) VALUES
			('user_repair', 'line_cn', '13900139000', 10, 0, 1),
			('user_repair', 'line_cn', '+8613900139000', 0, 1, 0),
			('user_repair', 'line_unknown', '07700900001', 20, 0, 1),
			('user_repair', 'line_unknown', '0123', 31, 0, 1),
			('user_repair', 'line_cn', '10086', 5, 0, 1);
	`); err != nil {
		t.Fatal(err)
	}
	if err := database.Close(); err != nil {
		t.Fatal(err)
	}

	want := []threadStateRow{
		// Canonical form of the national peer exists: merged into it.
		{"line_cn", "+8613900139000", 10, true, true},
		// No canonical thread and no rewrite evidence: kept unchanged.
		{"line_cn", "10086", 5, false, true},
		// Peer upgrade recorded in reported_peer: moved to the upgraded thread.
		{"line_unknown", "+447700900001", 20, false, true},
		// Ambiguous: two threads report the orphaned peer: kept unchanged.
		{"line_unknown", "0123", 31, false, true},
	}
	for attempt := 1; attempt <= 2; attempt++ {
		database, err := Open(ctx, Config{TargetPath: path})
		if err != nil {
			t.Fatalf("Open() attempt %d error = %v", attempt, err)
		}
		got := readThreadStateRows(t, database)
		if err := database.Close(); err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("thread state after open %d = %+v, want %+v", attempt, got, want)
		}
	}
}

type threadStateRow struct {
	lineID       string
	peer         string
	lastReadID   int64
	markedUnread bool
	favorite     bool
}

func readThreadStateRows(t *testing.T, database *sql.DB) []threadStateRow {
	t.Helper()
	rows, err := database.Query(`
		SELECT line_id, peer, last_read_sms_id, marked_unread, is_favorite
		FROM modemdeck_user_message_thread_state
		WHERE user_id = 'user_repair'
		ORDER BY line_id, peer`)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	result := make([]threadStateRow, 0)
	for rows.Next() {
		var row threadStateRow
		if err := rows.Scan(
			&row.lineID,
			&row.peer,
			&row.lastReadID,
			&row.markedUnread,
			&row.favorite,
		); err != nil {
			t.Fatal(err)
		}
		result = append(result, row)
	}
	if err := rows.Err(); err != nil {
		t.Fatal(err)
	}
	return result
}
