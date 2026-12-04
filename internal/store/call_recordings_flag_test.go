package store

import (
	"context"
	"testing"
)

func TestCallRecordsReportKeptRecordings(t *testing.T) {
	t.Parallel()

	repository := newHardwareTestStore(t)
	ctx := context.Background()
	if _, err := repository.database.ExecContext(ctx, `
		INSERT INTO call_history (
			id, line_id, direction, remote_number, phase, created_at, ended_at
		) VALUES
			('call-recorded', 'line-main', 'incoming', '+818011111111',
				'ended', '2026-12-04 05:00:00', '2026-12-04 05:00:10'),
			('call-plain', 'line-main', 'outgoing', '+818022222222',
				'ended', '2026-12-04 05:01:00', '2026-12-04 05:01:10');
		INSERT INTO modemdeck_call_recordings (
			id, call_id, segment_index, status, relative_path
		) VALUES
			('segment-1', 'call-recorded', 1, 'ready', 'one.ogg'),
			('segment-2', 'call-recorded', 2, 'ready', 'two.ogg');
	`); err != nil {
		t.Fatalf("insert calls: %v", err)
	}
	assertHasRecordings := func(stage string, want map[string]bool) {
		t.Helper()
		calls, err := repository.Calls(ctx, CallQuery{})
		if err != nil {
			t.Fatalf("%s: Calls() error = %v", stage, err)
		}
		if len(calls) != len(want) {
			t.Fatalf("%s: calls = %+v", stage, calls)
		}
		for _, call := range calls {
			if call.HasRecordings != want[call.ID] {
				t.Fatalf(
					"%s: listed %s has_recordings = %t, want %t",
					stage, call.ID, call.HasRecordings, want[call.ID],
				)
			}
			single, err := repository.CallByID(ctx, call.ID)
			if err != nil {
				t.Fatalf("%s: CallByID(%s) error = %v", stage, call.ID, err)
			}
			if single.HasRecordings != want[call.ID] {
				t.Fatalf(
					"%s: single %s has_recordings = %t, want %t",
					stage, call.ID, single.HasRecordings, want[call.ID],
				)
			}
		}
	}

	assertHasRecordings("two segments", map[string]bool{"call-recorded": true, "call-plain": false})
	if err := repository.DeleteRecordingSegment(ctx, "call-recorded", "segment-1"); err != nil {
		t.Fatalf("DeleteRecordingSegment(segment-1) error = %v", err)
	}
	assertHasRecordings("one segment left", map[string]bool{"call-recorded": true, "call-plain": false})
	if err := repository.DeleteRecordingSegment(ctx, "call-recorded", "segment-2"); err != nil {
		t.Fatalf("DeleteRecordingSegment(segment-2) error = %v", err)
	}
	assertHasRecordings("all deleted", map[string]bool{"call-recorded": false, "call-plain": false})
}
