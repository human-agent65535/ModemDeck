package store

import (
	"context"
	"database/sql"
	"fmt"
	"strings"

	"github.com/human-agent65535/modemdeck/internal/phone"
)

func establishStableLineHomeCountry(
	ctx context.Context,
	transaction *sql.Tx,
	lineID,
	observedRegion,
	canonicalPhone string,
) (string, bool, error) {
	lineID = strings.TrimSpace(lineID)
	observedRegion = phone.CanonicalRegion(observedRegion)
	if lineID == "" {
		return "", false, nil
	}
	storedRegion, err := stableLineHomeCountry(ctx, transaction, lineID)
	if err != nil {
		return "", false, err
	}
	if storedRegion != "" {
		return storedRegion, false, nil
	}
	if observedRegion == "" {
		if address, parseErr := phone.ParseSubscriber(canonicalPhone, ""); parseErr == nil {
			observedRegion = address.Region
		}
	}
	if observedRegion == "" {
		return "", false, nil
	}
	if _, err := transaction.ExecContext(
		ctx,
		`UPDATE modemdeck_lines
		 SET home_country_iso = ?, updated_at = CURRENT_TIMESTAMP
		 WHERE line_id = ? AND home_country_iso = ''`,
		observedRegion,
		lineID,
	); err != nil {
		return "", false, fmt.Errorf("save stable line home country: %w", err)
	}
	return observedRegion, true, nil
}

func stableLineHomeCountry(
	ctx context.Context,
	queryer stableLineQueryer,
	lineID string,
) (string, error) {
	lineID = strings.TrimSpace(lineID)
	if lineID == "" {
		return "", nil
	}
	var region string
	if err := queryer.QueryRowContext(
		ctx,
		`SELECT home_country_iso FROM modemdeck_lines WHERE line_id = ?`,
		lineID,
	).Scan(&region); err != nil {
		return "", fmt.Errorf("read stable line home country: %w", err)
	}
	return phone.CanonicalRegion(region), nil
}

func canonicalizeLinePhoneIdentities(
	ctx context.Context,
	transaction *sql.Tx,
	lineID,
	region string,
) error {
	lineID = strings.TrimSpace(lineID)
	region = strings.ToUpper(strings.TrimSpace(region))
	if lineID == "" || region == "" {
		return nil
	}
	if err := canonicalizeLineCallPhones(ctx, transaction, lineID, region); err != nil {
		return err
	}
	if err := canonicalizeLineMessagePhones(ctx, transaction, lineID, region); err != nil {
		return err
	}
	return canonicalizeLineMessageThreadPeers(ctx, transaction, lineID, region)
}

func canonicalizeLineCallPhones(
	ctx context.Context,
	transaction *sql.Tx,
	lineID,
	region string,
) error {
	rows, err := transaction.QueryContext(
		ctx,
		`SELECT id, remote_number, reported_remote_number, local_phone
		 FROM call_history
		 WHERE line_id = ?`,
		lineID,
	)
	if err != nil {
		return fmt.Errorf("read line call phone identities: %w", err)
	}
	type update struct {
		id       string
		remote   string
		reported string
		local    string
	}
	updates := make([]update, 0)
	for rows.Next() {
		var id, remote, reported, local string
		if err := rows.Scan(&id, &remote, &reported, &local); err != nil {
			_ = rows.Close()
			return fmt.Errorf("scan line call phone identity: %w", err)
		}
		nextReported := strings.TrimSpace(reported)
		if nextReported == "" {
			nextReported = strings.TrimSpace(remote)
		}
		nextRemote := canonicalSubscriberOrOriginal(remote, region)
		nextLocal := canonicalSubscriberOrOriginal(local, region)
		if nextRemote == remote && nextReported == reported && nextLocal == local {
			continue
		}
		updates = append(updates, update{
			id:       id,
			remote:   nextRemote,
			reported: nextReported,
			local:    nextLocal,
		})
	}
	if err := rows.Close(); err != nil {
		return fmt.Errorf("close line call phone identities: %w", err)
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("read line call phone identities: %w", err)
	}
	for _, update := range updates {
		if _, err := transaction.ExecContext(
			ctx,
			`UPDATE call_history
			 SET remote_number = ?, reported_remote_number = ?, local_phone = ?
			 WHERE id = ?`,
			update.remote,
			update.reported,
			update.local,
			update.id,
		); err != nil {
			return fmt.Errorf("update line call phone identity: %w", err)
		}
	}
	return nil
}

func canonicalizeLineMessagePhones(
	ctx context.Context,
	transaction *sql.Tx,
	lineID,
	region string,
) error {
	rows, err := transaction.QueryContext(
		ctx,
		`SELECT id, peer, reported_peer, local_phone, sender, recipient, type
		 FROM sms
		 WHERE line_id = ?`,
		lineID,
	)
	if err != nil {
		return fmt.Errorf("read line message phone identities: %w", err)
	}
	type update struct {
		id        int64
		reported  string
		local     string
		sender    string
		recipient string
	}
	updates := make([]update, 0)
	for rows.Next() {
		var (
			id                                       int64
			peer, reported, local, sender, recipient string
			messageType                              int64
		)
		if err := rows.Scan(
			&id,
			&peer,
			&reported,
			&local,
			&sender,
			&recipient,
			&messageType,
		); err != nil {
			_ = rows.Close()
			return fmt.Errorf("scan line message phone identity: %w", err)
		}
		nextReported := strings.TrimSpace(reported)
		if nextReported == "" {
			nextReported = strings.TrimSpace(peer)
		}
		nextPeer := canonicalSubscriberOrOriginal(peer, region)
		nextLocal := canonicalSubscriberOrOriginal(local, region)
		nextSender, nextRecipient := sender, recipient
		switch messageType {
		case 1:
			nextSender, nextRecipient = nextPeer, nextLocal
		case 2:
			nextSender, nextRecipient = nextLocal, nextPeer
		}
		if nextReported == reported &&
			nextLocal == local &&
			nextSender == sender &&
			nextRecipient == recipient {
			continue
		}
		updates = append(updates, update{
			id:        id,
			reported:  nextReported,
			local:     nextLocal,
			sender:    nextSender,
			recipient: nextRecipient,
		})
	}
	if err := rows.Close(); err != nil {
		return fmt.Errorf("close line message phone identities: %w", err)
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("read line message phone identities: %w", err)
	}
	for _, update := range updates {
		if _, err := transaction.ExecContext(
			ctx,
			`UPDATE sms
			 SET reported_peer = ?, local_phone = ?,
				sender = ?, recipient = ?
			 WHERE id = ?`,
			update.reported,
			update.local,
			update.sender,
			update.recipient,
			update.id,
		); err != nil {
			return fmt.Errorf("update line message phone identity: %w", err)
		}
	}
	return nil
}

// canonicalizeLineMessageThreadPeers moves every thread key of a line to its
// canonical peer. A key can exist in sms, sms_contacts and user thread state
// independently, so all three are scanned.
func canonicalizeLineMessageThreadPeers(
	ctx context.Context,
	transaction *sql.Tx,
	lineID,
	region string,
) error {
	rows, err := transaction.QueryContext(
		ctx,
		`SELECT peer FROM sms WHERE line_id = ?
		 UNION
		 SELECT peer FROM sms_contacts WHERE line_id = ?
		 UNION
		 SELECT peer FROM modemdeck_user_message_thread_state WHERE line_id = ?
		 ORDER BY peer`,
		lineID,
		lineID,
		lineID,
	)
	if err != nil {
		return fmt.Errorf("read line message thread identities: %w", err)
	}
	peers := make([]string, 0)
	for rows.Next() {
		var peer string
		if err := rows.Scan(&peer); err != nil {
			_ = rows.Close()
			return fmt.Errorf("scan line message thread identity: %w", err)
		}
		peers = append(peers, peer)
	}
	if err := rows.Close(); err != nil {
		return fmt.Errorf("close line message thread identities: %w", err)
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("read line message thread identities: %w", err)
	}
	for _, peer := range peers {
		canonicalPeer := canonicalSubscriberOrOriginal(peer, region)
		if canonicalPeer == peer {
			continue
		}
		if err := rewriteLineMessageThreadPeer(
			ctx,
			transaction,
			lineID,
			peer,
			canonicalPeer,
		); err != nil {
			return err
		}
	}
	return nil
}

// rewriteLineMessageThreadPeer is the single place that changes a message
// thread key (line_id, peer). Messages, the shared thread summary and every
// user's thread state move together; a key collision merges both sides.
func rewriteLineMessageThreadPeer(
	ctx context.Context,
	transaction *sql.Tx,
	lineID,
	previousPeer,
	canonicalPeer string,
) error {
	lineID = strings.TrimSpace(lineID)
	previousPeer = strings.TrimSpace(previousPeer)
	canonicalPeer = strings.TrimSpace(canonicalPeer)
	if lineID == "" || previousPeer == "" || canonicalPeer == "" ||
		previousPeer == canonicalPeer {
		return nil
	}
	if _, err := transaction.ExecContext(
		ctx,
		`UPDATE sms
		 SET peer = ?,
			sender = CASE WHEN type = 1 THEN ? ELSE sender END,
			recipient = CASE WHEN type = 2 THEN ? ELSE recipient END
		 WHERE line_id = ? AND peer = ?`,
		canonicalPeer,
		canonicalPeer,
		canonicalPeer,
		lineID,
		previousPeer,
	); err != nil {
		return fmt.Errorf("rewrite line message peer identity: %w", err)
	}
	if _, err := transaction.ExecContext(
		ctx,
		`INSERT INTO sms_contacts (
			line_id, imsi, iccid, peer, last_sms_id, last_timestamp,
			last_content, last_type, unread_count, marked_unread, is_favorite,
			created_at, updated_at
		 )
		 SELECT line_id, imsi, iccid, ?, last_sms_id, last_timestamp,
			last_content, last_type, unread_count, marked_unread, is_favorite,
			created_at, updated_at
		 FROM sms_contacts
		 WHERE line_id = ? AND peer = ?
		 ON CONFLICT(line_id, peer) DO UPDATE SET
			imsi = CASE
				WHEN COALESCE(excluded.last_timestamp, '') >=
					COALESCE(sms_contacts.last_timestamp, '')
				THEN excluded.imsi ELSE sms_contacts.imsi
			END,
			iccid = CASE
				WHEN COALESCE(excluded.last_timestamp, '') >=
					COALESCE(sms_contacts.last_timestamp, '')
				THEN excluded.iccid ELSE sms_contacts.iccid
			END,
			last_sms_id = CASE
				WHEN COALESCE(excluded.last_timestamp, '') >=
					COALESCE(sms_contacts.last_timestamp, '')
				THEN excluded.last_sms_id ELSE sms_contacts.last_sms_id
			END,
			last_timestamp = CASE
				WHEN COALESCE(excluded.last_timestamp, '') >=
					COALESCE(sms_contacts.last_timestamp, '')
				THEN excluded.last_timestamp ELSE sms_contacts.last_timestamp
			END,
			last_content = CASE
				WHEN COALESCE(excluded.last_timestamp, '') >=
					COALESCE(sms_contacts.last_timestamp, '')
				THEN excluded.last_content ELSE sms_contacts.last_content
			END,
			last_type = CASE
				WHEN COALESCE(excluded.last_timestamp, '') >=
					COALESCE(sms_contacts.last_timestamp, '')
				THEN excluded.last_type ELSE sms_contacts.last_type
			END,
			unread_count = sms_contacts.unread_count + excluded.unread_count,
			marked_unread = MAX(sms_contacts.marked_unread, excluded.marked_unread),
			is_favorite = MAX(sms_contacts.is_favorite, excluded.is_favorite),
			created_at = CASE
				WHEN sms_contacts.created_at IS NULL THEN excluded.created_at
				WHEN excluded.created_at IS NULL THEN sms_contacts.created_at
				WHEN excluded.created_at < sms_contacts.created_at THEN excluded.created_at
				ELSE sms_contacts.created_at
			END,
			updated_at = CASE
				WHEN sms_contacts.updated_at IS NULL THEN excluded.updated_at
				WHEN excluded.updated_at IS NULL THEN sms_contacts.updated_at
				WHEN excluded.updated_at > sms_contacts.updated_at THEN excluded.updated_at
				ELSE sms_contacts.updated_at
			END`,
		canonicalPeer,
		lineID,
		previousPeer,
	); err != nil {
		return fmt.Errorf("merge message thread phone identity: %w", err)
	}
	if _, err := transaction.ExecContext(
		ctx,
		`DELETE FROM sms_contacts
		 WHERE line_id = ? AND peer = ?`,
		lineID,
		previousPeer,
	); err != nil {
		return fmt.Errorf("remove superseded message thread phone identity: %w", err)
	}
	if _, err := transaction.ExecContext(
		ctx,
		`INSERT INTO modemdeck_user_message_thread_state (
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
		canonicalPeer,
		lineID,
		previousPeer,
	); err != nil {
		return fmt.Errorf("merge user message thread state phone identity: %w", err)
	}
	if _, err := transaction.ExecContext(
		ctx,
		`DELETE FROM modemdeck_user_message_thread_state
		 WHERE line_id = ? AND peer = ?`,
		lineID,
		previousPeer,
	); err != nil {
		return fmt.Errorf("remove superseded user message thread state: %w", err)
	}
	return nil
}

func canonicalSubscriberOrOriginal(value, region string) string {
	value = strings.TrimSpace(value)
	if canonical := phone.NetworkSubscriberE164(value, region); canonical != "" {
		return canonical
	}
	return value
}
