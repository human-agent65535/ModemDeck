package store

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	platformdb "github.com/human-agent65535/modemdeck/internal/platform/database"
)

func TestCallFavoriteStatePersistsAndBatchFailureIsAtomic(t *testing.T) {
	t.Parallel()

	repository := newHardwareTestStore(t)
	ctx := context.Background()
	if _, err := repository.database.ExecContext(
		ctx,
		`INSERT INTO call_history (
			id, line_id, direction, remote_number, phase, created_at, ended_at
		 ) VALUES
			(
				'call-favorite-a', 'line-main', 'incoming', '+818011111111',
				'ended', '2026-07-29 05:00:00', '2026-07-29 05:00:10'
			),
			(
				'call-favorite-b', 'line-main', 'outgoing', '+818022222222',
				'ended', '2026-07-29 05:01:00', '2026-07-29 05:01:10'
			)`,
	); err != nil {
		t.Fatalf("insert calls: %v", err)
	}

	if err := repository.SetCallFavoritesByIDs(
		ctx,
		[]string{" call-favorite-a ", "call-favorite-a", "call-favorite-b"},
		true,
	); err != nil {
		t.Fatalf("SetCallFavoritesByIDs() error = %v", err)
	}
	calls, err := repository.Calls(ctx, CallQuery{})
	if err != nil {
		t.Fatalf("Calls() error = %v", err)
	}
	byID := make(map[string]Call, len(calls))
	for _, call := range calls {
		byID[call.ID] = call
	}
	if !byID["call-favorite-a"].Favorite || !byID["call-favorite-b"].Favorite {
		t.Fatalf("favorite calls = %+v", byID)
	}

	err = repository.SetCallFavoritesByIDs(
		ctx,
		[]string{"call-favorite-a", "call-does-not-exist"},
		false,
	)
	if !errors.Is(err, ErrCallNotFound) {
		t.Fatalf("failed batch error = %v, want ErrCallNotFound", err)
	}
	calls, err = repository.Calls(ctx, CallQuery{})
	if err != nil {
		t.Fatalf("Calls() after failed batch error = %v", err)
	}
	byID = make(map[string]Call, len(calls))
	for _, call := range calls {
		byID[call.ID] = call
	}
	if !byID["call-favorite-a"].Favorite || !byID["call-favorite-b"].Favorite {
		t.Fatalf("failed batch partially changed favorites: %+v", byID)
	}
}

func TestMissedCallReadStatePersistsAndExcludesLiveCalls(t *testing.T) {
	t.Parallel()

	repository := newHardwareTestStore(t)
	ctx := context.Background()
	if _, err := repository.database.ExecContext(
		ctx,
		`INSERT INTO call_history (
			id, line_id, direction, remote_number, phase,
			created_at, ended_at, end_reason
		 ) VALUES
			(
				'call-missed', 'line-main', 'incoming', '+818011111111', 'ended',
				'2026-07-28 05:00:00', '2026-07-28 05:00:10', 'not_present_in_snapshot'
			),
			(
				'call-ringing', 'line-main', 'incoming', '+818022222222', 'ringing',
				'2026-07-28 05:01:00', NULL, ''
			),
			(
				'call-rejected', 'line-main', 'incoming', '+818033333333', 'ended',
				'2026-07-28 05:02:00', '2026-07-28 05:02:02', 'rejected'
			)`,
	); err != nil {
		t.Fatalf("insert calls: %v", err)
	}

	calls, err := repository.Calls(ctx, CallQuery{})
	if err != nil {
		t.Fatalf("Calls() before read error = %v", err)
	}
	byID := make(map[string]Call, len(calls))
	for _, call := range calls {
		byID[call.ID] = call
	}
	if !byID["call-missed"].Missed || byID["call-missed"].Read {
		t.Fatalf("unread missed call = %+v", byID["call-missed"])
	}
	if byID["call-ringing"].Missed {
		t.Fatalf("ringing call was classified as missed: %+v", byID["call-ringing"])
	}
	if byID["call-rejected"].Missed {
		t.Fatalf("rejected call was classified as missed: %+v", byID["call-rejected"])
	}

	if err := repository.MarkMissedCallsRead(ctx); err != nil {
		t.Fatalf("MarkMissedCallsRead() error = %v", err)
	}
	calls, err = repository.Calls(ctx, CallQuery{})
	if err != nil {
		t.Fatalf("Calls() after read error = %v", err)
	}
	byID = make(map[string]Call, len(calls))
	for _, call := range calls {
		byID[call.ID] = call
	}
	if !byID["call-missed"].Read {
		t.Fatalf("missed call read state was not persisted: %+v", byID["call-missed"])
	}
	if byID["call-ringing"].Read || byID["call-rejected"].Read {
		t.Fatalf(
			"non-missed calls were marked read: ringing=%+v rejected=%+v",
			byID["call-ringing"],
			byID["call-rejected"],
		)
	}

	missed, err := repository.Calls(ctx, CallQuery{Kind: CallKindMissed})
	if err != nil {
		t.Fatalf("Calls(missed) error = %v", err)
	}
	if len(missed) != 1 || missed[0].ID != "call-missed" || !missed[0].Read {
		t.Fatalf("missed calls = %+v, want one persisted read call", missed)
	}
}

func TestMarkMissedCallsReadByIDsOnlyMarksRequestedMissedCalls(t *testing.T) {
	t.Parallel()

	repository := newHardwareTestStore(t)
	ctx := context.Background()
	if _, err := repository.database.ExecContext(
		ctx,
		`INSERT INTO call_history (
			id, line_id, direction, remote_number, phase,
			created_at, ended_at, end_reason
		 ) VALUES
			(
				'call-requested', 'line-main', 'incoming', '+818011111111', 'ended',
				'2026-07-28 06:00:00', '2026-07-28 06:00:10', 'not_present_in_snapshot'
			),
			(
				'call-not-requested', 'line-other', 'incoming', '+818022222222', 'ended',
				'2026-07-28 06:01:00', '2026-07-28 06:01:10', 'not_present_in_snapshot'
			),
			(
				'call-outgoing', 'line-main', 'outgoing', '+818033333333', 'ended',
				'2026-07-28 06:02:00', '2026-07-28 06:02:10', 'completed'
			)`,
	); err != nil {
		t.Fatalf("insert calls: %v", err)
	}

	if err := repository.MarkMissedCallsReadByIDs(ctx, []string{
		"",
		"call-requested",
		"call-requested",
		"call-outgoing",
	}); err != nil {
		t.Fatalf("MarkMissedCallsReadByIDs() error = %v", err)
	}

	calls, err := repository.Calls(ctx, CallQuery{})
	if err != nil {
		t.Fatalf("Calls() error = %v", err)
	}
	byID := make(map[string]Call, len(calls))
	for _, call := range calls {
		byID[call.ID] = call
	}
	if !byID["call-requested"].Read {
		t.Fatalf("requested missed call remains unread: %+v", byID["call-requested"])
	}
	if byID["call-not-requested"].Read {
		t.Fatalf("unrequested missed call was marked read: %+v", byID["call-not-requested"])
	}
	if byID["call-outgoing"].Read {
		t.Fatalf("requested outgoing call was marked read: %+v", byID["call-outgoing"])
	}

	if err := repository.MarkMissedCallsUnreadByIDs(ctx, []string{
		"call-requested",
		"call-outgoing",
	}); err != nil {
		t.Fatalf("MarkMissedCallsUnreadByIDs() error = %v", err)
	}
	calls, err = repository.Calls(ctx, CallQuery{})
	if err != nil {
		t.Fatalf("Calls() after unread error = %v", err)
	}
	byID = make(map[string]Call, len(calls))
	for _, call := range calls {
		byID[call.ID] = call
	}
	if byID["call-requested"].Read {
		t.Fatalf("requested missed call remains read: %+v", byID["call-requested"])
	}
	if byID["call-outgoing"].Read {
		t.Fatalf("requested outgoing call was changed: %+v", byID["call-outgoing"])
	}
}

func TestCallsAssociateContactsOnlyByUnambiguousCanonicalNumber(t *testing.T) {
	t.Parallel()

	repository := newHardwareTestStore(t)
	ctx := context.Background()
	if _, err := repository.database.ExecContext(
		ctx,
		`INSERT INTO contacts (id, display_name) VALUES
			('contact-jp', 'Japan'),
			('contact-cn', 'China'),
			('contact-shared-a', 'Shared A'),
			('contact-shared-b', 'Shared B');
		 INSERT INTO contact_phones (
			id, contact_id, original_number, canonical_e164, region, is_primary
		 ) VALUES
			('phone-jp', 'contact-jp', '09012345678', '+819011111111', 'JP', 1),
			('phone-cn', 'contact-cn', '09012345678', '+8613800138000', 'CN', 1),
			('phone-shared-a', 'contact-shared-a', '08011112222', '+819022222222', 'JP', 1),
			('phone-shared-b', 'contact-shared-b', '08033334444', '+819022222222', 'JP', 1);
		 INSERT INTO call_history (
			id, direction, remote_number, phase, created_at, ended_at
		 ) VALUES
			(
				'call-raw-local', 'incoming', '09012345678', 'ended',
				'2026-07-29 01:00:00', '2026-07-29 01:00:01'
			),
			(
				'call-unique-canonical', 'incoming', '+819011111111', 'ended',
				'2026-07-29 01:01:00', '2026-07-29 01:01:01'
			),
			(
				'call-ambiguous-canonical', 'incoming', '+819022222222', 'ended',
				'2026-07-29 01:02:00', '2026-07-29 01:02:01'
			);`,
	); err != nil {
		t.Fatalf("seed contact identity calls: %v", err)
	}

	calls, err := repository.Calls(ctx, CallQuery{})
	if err != nil {
		t.Fatalf("Calls() error = %v", err)
	}
	byID := make(map[string]Call, len(calls))
	for _, call := range calls {
		byID[call.ID] = call
	}
	if byID["call-raw-local"].ContactID != "" ||
		byID["call-raw-local"].ContactName != "" {
		t.Fatalf("raw local call matched a contact: %+v", byID["call-raw-local"])
	}
	if byID["call-unique-canonical"].ContactID != "contact-jp" ||
		byID["call-unique-canonical"].ContactName != "Japan" {
		t.Fatalf(
			"unique canonical call = %+v, want contact-jp",
			byID["call-unique-canonical"],
		)
	}
	if byID["call-ambiguous-canonical"].ContactID != "" ||
		byID["call-ambiguous-canonical"].ContactName != "" {
		t.Fatalf(
			"ambiguous canonical call matched a contact: %+v",
			byID["call-ambiguous-canonical"],
		)
	}
}

// The device keeps listing a call after it ended, so every deletion is followed
// by snapshots that still contain the deleted call.
func TestDeletedCallStaysDeletedWhileDeviceStillListsIt(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name      string
		direction string
		phase     string
		missed    bool
	}{
		{name: "missed", direction: "incoming", phase: "ringing", missed: true},
		{name: "answered", direction: "incoming", phase: "active"},
		{name: "outgoing", direction: "outgoing", phase: "active"},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()

			repository := newHardwareTestStore(t)
			ctx := context.Background()
			observed := time.Date(2026, time.December, 20, 10, 0, 0, 0, time.UTC)
			line := hardwareLifecycleTestLine("endpoint-delete-call", "990000000000041")
			call := hardwareLifecycleTestCall("call-deleted", line.ID, observed)
			call.Direction, call.Phase = test.direction, test.phase
			apply := func(snapshot HardwareSnapshot) {
				t.Helper()
				observed = observed.Add(5 * time.Second)
				snapshot.BootEpoch = "boot-delete-call"
				snapshot.Revision = observed.String()
				snapshot.ObservedAt = observed
				snapshot.Lines = []HardwareLine{line}
				for index := range snapshot.Calls {
					snapshot.Calls[index].ObservedAt = observed
				}
				if err := repository.ApplyHardwareSnapshot(ctx, snapshot); err != nil {
					t.Fatalf("ApplyHardwareSnapshot() error = %v", err)
				}
			}

			apply(HardwareSnapshot{Calls: []HardwareCall{call}})
			call.Phase, call.StateReason = "ended", "terminated"
			apply(HardwareSnapshot{Calls: []HardwareCall{call}})
			history, err := repository.Calls(ctx, CallQuery{})
			if err != nil || len(history) != 1 || history[0].Missed != test.missed {
				t.Fatalf("history before deletion = %+v, %v", history, err)
			}
			if err := repository.DeleteCall(ctx, call.AppID); err != nil {
				t.Fatalf("DeleteCall() error = %v", err)
			}

			next := hardwareLifecycleTestCall("call-next", line.ID, observed)
			next.Phase = "ringing"
			apply(HardwareSnapshot{
				Calls: []HardwareCall{call, next},
				Messages: []HardwareMessage{{
					LineID:            line.ID,
					EndpointMessageID: "message-next",
					Number:            "+818012345678",
					Text:              "after the deletion",
					Direction:         "incoming",
					State:             "received",
					Timestamp:         observed,
					ObservedAt:        observed,
				}},
			})
			messages, err := repository.Messages(ctx, MessageQuery{})
			if err != nil || len(messages) != 1 {
				t.Fatalf("messages after deletion = %+v, %v", messages, err)
			}
			history, err = repository.Calls(ctx, CallQuery{})
			if err != nil || len(history) != 1 || history[0].ID != next.AppID {
				t.Fatalf("history after deletion = %+v, %v; want only the next call", history, err)
			}
		})
	}
}

func TestDeletedCallListedAsLiveAgainCanBeControlled(t *testing.T) {
	t.Parallel()

	repository := newHardwareTestStore(t)
	ctx := context.Background()
	observed := time.Date(2026, time.December, 20, 10, 0, 0, 0, time.UTC)
	line := hardwareLifecycleTestLine("endpoint-returning-call", "990000000000042")
	call := hardwareLifecycleTestCall("call-returning", line.ID, observed)
	call.Phase = "ringing"
	apply := func(calls ...HardwareCall) {
		t.Helper()
		observed = observed.Add(5 * time.Second)
		for index := range calls {
			calls[index].ObservedAt = observed
		}
		if err := repository.ApplyHardwareSnapshot(ctx, HardwareSnapshot{
			BootEpoch:  "boot-returning-call",
			Revision:   observed.String(),
			ObservedAt: observed,
			Lines:      []HardwareLine{line},
			Calls:      calls,
		}); err != nil {
			t.Fatalf("ApplyHardwareSnapshot() error = %v", err)
		}
	}

	apply(call)
	apply() // One snapshot without the call records it as ended.
	if err := repository.DeleteCall(ctx, call.AppID); err != nil {
		t.Fatalf("DeleteCall() error = %v", err)
	}
	apply(call)
	active, err := repository.ActiveCalls(ctx)
	if err != nil || len(active) != 1 || active[0].ID != call.AppID {
		t.Fatalf("active calls = %+v, %v; want the returning call", active, err)
	}

	call.Phase, call.StateReason = "ended", "terminated"
	apply(call)
	history, err := repository.Calls(ctx, CallQuery{})
	if err != nil || len(history) != 1 || !history[0].Missed {
		t.Fatalf("history = %+v, %v; want the returning call as missed", history, err)
	}
	if err := repository.DeleteCall(ctx, call.AppID); err != nil {
		t.Fatalf("second DeleteCall() error = %v", err)
	}
	apply(call)
	history, err = repository.Calls(ctx, CallQuery{})
	if err != nil || len(history) != 0 {
		t.Fatalf("history after second deletion = %+v, %v; want none", history, err)
	}
}

func TestCallMissingFromOneSnapshotIsLiveAgainWhenItReturns(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name          string
		direction     string
		phase         string
		notifications int
	}{
		{name: "in progress", direction: "outgoing", phase: "active"},
		{name: "ringing", direction: "incoming", phase: "ringing", notifications: 1},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()

			repository := newHardwareTestStore(t)
			ctx := context.Background()
			observed := time.Date(2026, time.December, 20, 10, 0, 0, 0, time.UTC)
			line := hardwareLifecycleTestLine("endpoint-missing-once", "990000000000043")
			call := hardwareLifecycleTestCall("call-missing-once", line.ID, observed)
			call.Direction, call.Phase = test.direction, test.phase
			apply := func(calls ...HardwareCall) HardwareSnapshotResult {
				t.Helper()
				observed = observed.Add(5 * time.Second)
				for index := range calls {
					calls[index].ObservedAt = observed
				}
				result, err := repository.ApplyHardwareSnapshotWithResult(ctx, HardwareSnapshot{
					BootEpoch:  "boot-missing-once",
					Revision:   observed.String(),
					ObservedAt: observed,
					Lines:      []HardwareLine{line},
					Calls:      calls,
				})
				if err != nil {
					t.Fatalf("ApplyHardwareSnapshotWithResult() error = %v", err)
				}
				return result
			}

			apply(call)
			apply()
			apply(call)
			active, err := repository.ActiveCalls(ctx)
			if err != nil || len(active) != 1 || active[0].ID != call.AppID ||
				active[0].Phase != test.phase || active[0].EndedAt != "" || active[0].EndReason != "" {
				t.Fatalf("active calls = %+v, %v; want the call without an end", active, err)
			}

			call.Phase, call.StateReason = "ended", "terminated"
			result := apply(call)
			if len(result.TerminalCalls) != 1 || result.TerminalCalls[0].ID != call.AppID ||
				result.TerminalCalls[0].EndedAt != databaseTime(observed) ||
				result.TerminalCalls[0].EndReason != "terminated" {
				t.Fatalf("terminal calls = %+v, want the call ended now", result.TerminalCalls)
			}
			var notifications int
			if err := repository.database.QueryRowContext(
				ctx,
				"SELECT COUNT(*) FROM modemdeck_notification_events WHERE event_type = ?",
				NotificationMissedCall,
			).Scan(&notifications); err != nil || notifications != test.notifications {
				t.Fatalf("missed-call notifications = %d, %v; want %d", notifications, err, test.notifications)
			}
		})
	}
}

func TestUpgradeRecoversFromCallDeletedByEarlierVersion(t *testing.T) {
	t.Parallel()

	// v1.27.4 and earlier delete only the call row.
	const deleteCall = "DELETE FROM call_history WHERE id = 'call-deleted-before-upgrade';"
	for _, test := range []struct {
		name    string
		earlier string
	}{
		{name: "first upgrade", earlier: deleteCall + "DROP TABLE modemdeck_deleted_calls;"},
		{name: "upgrade after going back", earlier: deleteCall},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()

			ctx := context.Background()
			path := filepath.Join(t.TempDir(), "modemdeck.db")
			open := func() *Store {
				t.Helper()
				database, err := platformdb.Open(ctx, platformdb.Config{TargetPath: path})
				if err != nil {
					t.Fatalf("Open() error = %v", err)
				}
				t.Cleanup(func() { _ = database.Close() })
				repository, err := New(database)
				if err != nil {
					t.Fatalf("New() error = %v", err)
				}
				return repository
			}
			observed := time.Date(2026, time.December, 20, 10, 0, 0, 0, time.UTC)
			line := hardwareLifecycleTestLine("endpoint-upgrade-call", "990000000000043")
			kept := hardwareLifecycleTestCall("call-kept", line.ID, observed)
			deleted := hardwareLifecycleTestCall("call-deleted-before-upgrade", line.ID, observed)
			apply := func(repository *Store, phase string) error {
				observed = observed.Add(5 * time.Second)
				calls := []HardwareCall{kept, deleted}
				for index := range calls {
					calls[index].Phase = phase
					calls[index].ObservedAt = observed
				}
				return repository.ApplyHardwareSnapshot(ctx, HardwareSnapshot{
					BootEpoch:  "boot-upgrade-call",
					Revision:   observed.String(),
					ObservedAt: observed,
					Lines:      []HardwareLine{line},
					Calls:      calls,
				})
			}

			earlier := open()
			for _, phase := range []string{"ringing", "ended"} {
				if err := apply(earlier, phase); err != nil {
					t.Fatalf("ApplyHardwareSnapshot(%s) error = %v", phase, err)
				}
			}
			if _, err := earlier.database.ExecContext(ctx, test.earlier); err != nil {
				t.Fatal(err)
			}
			if err := earlier.database.Close(); err != nil {
				t.Fatal(err)
			}

			upgraded := open()
			if err := apply(upgraded, "ended"); err != nil {
				t.Fatalf("ApplyHardwareSnapshot() after upgrade error = %v", err)
			}
			history, err := upgraded.Calls(ctx, CallQuery{})
			if err != nil || len(history) != 1 || history[0].ID != kept.AppID {
				t.Fatalf("history after upgrade = %+v, %v; want only %s", history, err, kept.AppID)
			}
			// v1.27.4 stops syncing at such a notification when it runs again.
			var left int
			if err := upgraded.database.QueryRowContext(ctx, `
				SELECT COUNT(*) FROM modemdeck_notification_events
				WHERE resource_id = ?
			`, deleted.AppID).Scan(&left); err != nil || left != 0 {
				t.Fatalf("notifications of the deleted call = %d, %v; want none", left, err)
			}
		})
	}
}
