package database

import (
	"context"
	"database/sql"
	"errors"
	"fmt"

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
	rewritten, err := rewrittenMessageThreadPeers(ctx, transaction)
	if err != nil {
		return err
	}

	for _, item := range orphans {
		target, found, err := orphanedMessageThreadTarget(
			ctx,
			transaction,
			messageThreadKey{item.lineID, item.peer},
			item.region,
			rewritten,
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

type messageThreadKey struct{ lineID, peer string }

// rewrittenMessageThreadPeers returns, by the key that messages still report,
// the peers they now have. It reads every message once, however many states
// are orphaned: reported_peer has no index.
func rewrittenMessageThreadPeers(
	ctx context.Context,
	transaction *sql.Tx,
) (map[messageThreadKey][]string, error) {
	rows, err := transaction.QueryContext(ctx, `
		SELECT DISTINCT line_id, reported_peer, peer FROM sms
		WHERE reported_peer <> peer`)
	if err != nil {
		return nil, fmt.Errorf("read rewritten message thread peers: %w", err)
	}
	defer rows.Close()
	rewritten := make(map[messageThreadKey][]string)
	for rows.Next() {
		var key messageThreadKey
		var peer string
		if err := rows.Scan(&key.lineID, &key.peer, &peer); err != nil {
			return nil, fmt.Errorf("scan rewritten message thread peer: %w", err)
		}
		rewritten[key] = append(rewritten[key], peer)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("read rewritten message thread peers: %w", err)
	}
	return rewritten, nil
}

// orphanedMessageThreadTarget finds the existing thread an orphaned state key
// was rewritten to. Evidence is the line's canonical form of the peer and the
// peers of messages that still report the orphaned key; the target must be
// the only existing thread among them.
func orphanedMessageThreadTarget(
	ctx context.Context,
	transaction *sql.Tx,
	orphan messageThreadKey,
	region string,
	rewritten map[messageThreadKey][]string,
) (string, bool, error) {
	candidates := make(map[string]struct{})
	if region = phone.CanonicalRegion(region); region != "" {
		if canonical := phone.NetworkSubscriberE164(orphan.peer, region); canonical != "" &&
			canonical != orphan.peer {
			candidates[canonical] = struct{}{}
		}
	}
	for _, peer := range rewritten[orphan] {
		candidates[peer] = struct{}{}
	}

	existing := make([]string, 0, 1)
	for candidate := range candidates {
		var found int
		err := transaction.QueryRowContext(ctx, `
			SELECT 1 FROM sms_contacts WHERE line_id = ? AND peer = ?`,
			orphan.lineID,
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
