package database

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"sort"

	"github.com/human-agent65535/modemdeck/internal/phone"
)

// repairOrphanedMessageThreadState reattaches user thread state whose thread
// key was rewritten (number canonicalization or peer upgrade) without the
// state following it. A state row moves only when exactly one existing thread
// is its rewritten form; any other orphan is kept unchanged. The repair is
// idempotent: a repaired row no longer exists and an unmatched row stays
// unmatched.
func repairOrphanedMessageThreadState(ctx context.Context, database *sql.DB) error {
	transaction, err := database.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin message thread state repair: %w", err)
	}
	defer transaction.Rollback()

	type orphan struct {
		lineID string
		peer   string
		region string
	}
	rows, err := transaction.QueryContext(ctx, `
		SELECT DISTINCT state.line_id, state.peer,
			COALESCE(line.home_country_iso, '')
		FROM modemdeck_user_message_thread_state AS state
		LEFT JOIN modemdeck_lines AS line ON line.line_id = state.line_id
		WHERE NOT EXISTS (
			SELECT 1 FROM sms_contacts AS thread
			WHERE thread.line_id = state.line_id AND thread.peer = state.peer
		)
		ORDER BY state.line_id, state.peer`)
	if err != nil {
		return fmt.Errorf("read orphaned message thread state: %w", err)
	}
	orphans := make([]orphan, 0)
	for rows.Next() {
		var item orphan
		if err := rows.Scan(&item.lineID, &item.peer, &item.region); err != nil {
			_ = rows.Close()
			return fmt.Errorf("scan orphaned message thread state: %w", err)
		}
		orphans = append(orphans, item)
	}
	if err := rows.Close(); err != nil {
		return fmt.Errorf("close orphaned message thread state: %w", err)
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("read orphaned message thread state: %w", err)
	}
	if len(orphans) == 0 {
		return nil
	}

	for _, item := range orphans {
		target, found, err := orphanedMessageThreadTarget(
			ctx,
			transaction,
			item.lineID,
			item.peer,
			item.region,
		)
		if err != nil {
			return err
		}
		if !found {
			continue
		}
		if _, err := transaction.ExecContext(ctx, `
			INSERT INTO modemdeck_user_message_thread_state (
				user_id, line_id, peer, last_read_sms_id,
				marked_unread, is_favorite, updated_at
			)
			SELECT
				user_id, line_id, ?, last_read_sms_id,
				marked_unread, is_favorite, updated_at
			FROM modemdeck_user_message_thread_state
			WHERE line_id = ? AND peer = ?
			ON CONFLICT(user_id, line_id, peer) DO UPDATE SET
				last_read_sms_id = MAX(
					modemdeck_user_message_thread_state.last_read_sms_id,
					excluded.last_read_sms_id
				),
				marked_unread = MAX(
					modemdeck_user_message_thread_state.marked_unread,
					excluded.marked_unread
				),
				is_favorite = MAX(
					modemdeck_user_message_thread_state.is_favorite,
					excluded.is_favorite
				),
				updated_at = MAX(
					modemdeck_user_message_thread_state.updated_at,
					excluded.updated_at
				)`,
			target,
			item.lineID,
			item.peer,
		); err != nil {
			return fmt.Errorf("merge orphaned message thread state: %w", err)
		}
		if _, err := transaction.ExecContext(ctx, `
			DELETE FROM modemdeck_user_message_thread_state
			WHERE line_id = ? AND peer = ?`,
			item.lineID,
			item.peer,
		); err != nil {
			return fmt.Errorf("remove repaired message thread state: %w", err)
		}
	}
	if err := transaction.Commit(); err != nil {
		return fmt.Errorf("commit message thread state repair: %w", err)
	}
	return nil
}

// orphanedMessageThreadTarget finds the existing thread an orphaned state key
// was rewritten to. Evidence is the line's canonical form of the peer and the
// peers of messages that still report the orphaned key; the target must be
// the only existing thread among them.
func orphanedMessageThreadTarget(
	ctx context.Context,
	transaction *sql.Tx,
	lineID,
	peer,
	region string,
) (string, bool, error) {
	candidates := make(map[string]struct{})
	if region = phone.CanonicalRegion(region); region != "" {
		if canonical := phone.NetworkSubscriberE164(peer, region); canonical != "" &&
			canonical != peer {
			candidates[canonical] = struct{}{}
		}
	}
	rows, err := transaction.QueryContext(ctx, `
		SELECT DISTINCT peer FROM sms
		WHERE line_id = ? AND reported_peer = ? AND peer <> ?`,
		lineID,
		peer,
		peer,
	)
	if err != nil {
		return "", false, fmt.Errorf("read rewritten message thread peers: %w", err)
	}
	for rows.Next() {
		var rewritten string
		if err := rows.Scan(&rewritten); err != nil {
			_ = rows.Close()
			return "", false, fmt.Errorf("scan rewritten message thread peer: %w", err)
		}
		candidates[rewritten] = struct{}{}
	}
	if err := rows.Close(); err != nil {
		return "", false, fmt.Errorf("close rewritten message thread peers: %w", err)
	}
	if err := rows.Err(); err != nil {
		return "", false, fmt.Errorf("read rewritten message thread peers: %w", err)
	}

	ordered := make([]string, 0, len(candidates))
	for candidate := range candidates {
		ordered = append(ordered, candidate)
	}
	sort.Strings(ordered)
	existing := make([]string, 0, 1)
	for _, candidate := range ordered {
		var found int
		err := transaction.QueryRowContext(ctx, `
			SELECT 1 FROM sms_contacts WHERE line_id = ? AND peer = ?`,
			lineID,
			candidate,
		).Scan(&found)
		if errors.Is(err, sql.ErrNoRows) {
			continue
		}
		if err != nil {
			return "", false, fmt.Errorf("read rewritten message thread: %w", err)
		}
		existing = append(existing, candidate)
	}
	if len(existing) != 1 {
		return "", false, nil
	}
	return existing[0], true, nil
}
