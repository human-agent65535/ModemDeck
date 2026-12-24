package recording

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/iotest"
	"time"

	"github.com/human-agent65535/modemdeck/internal/callmedia"
	platformdb "github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
	"golang.org/x/sys/unix"
)

const recordingTestTimeout = 5 * time.Second

func TestServiceCreatesToggleSegmentsForEnabledIncomingCall(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-default", "", "incoming", true)
	if _, err := fixture.repository.SetCallRecordingEnabled(
		context.Background(),
		"call-default",
		true,
	); err != nil {
		t.Fatal(err)
	}

	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	firstWriter := receiveWriter(t, fixture.writers.created)
	receiveRecordingChange(t, fixture.changes)
	if got := fixture.endpoint.startCalls.Load(); got != 1 {
		t.Fatalf("endpoint starts = %d, want 1", got)
	}
	frame := make([]byte, fixture.endpoint.format.FrameBytes())
	frame[0] = 0x23
	fixture.endpoint.capture <- frame
	select {
	case <-firstWriter.writes:
	case <-time.After(recordingTestTimeout):
		t.Fatal("first recording frame was not written")
	}

	state, err := fixture.service.SetEnabled(context.Background(), "call-default", false)
	if err != nil {
		t.Fatal(err)
	}
	if state.Enabled || state.Status != store.RecordingStateOff {
		t.Fatalf("disabled state = %+v", state)
	}
	receiveRecordingChange(t, fixture.changes)
	receiveRecordingChange(t, fixture.changes)
	segments, err := fixture.repository.RecordingSegments(context.Background(), "call-default")
	if err != nil {
		t.Fatal(err)
	}
	if len(segments) != 1 ||
		segments[0].Status != store.RecordingSegmentReady ||
		segments[0].DurationMS != 20 ||
		segments[0].SizeBytes != 128 {
		t.Fatalf("first segments = %+v", segments)
	}

	state, err = fixture.service.SetEnabled(context.Background(), "call-default", true)
	if err != nil {
		t.Fatal(err)
	}
	if !state.Enabled || !recordingStarting(state.Status) {
		t.Fatalf("re-enabled state = %+v", state)
	}
	secondWriter := receiveWriter(t, fixture.writers.created)
	receiveRecordingChange(t, fixture.changes)
	receiveRecordingChange(t, fixture.changes)
	waitForRecordingStatus(t, fixture, "call-default", store.RecordingStateRecording)
	fixture.endpoint.capture <- frame
	select {
	case <-secondWriter.writes:
	case <-time.After(recordingTestTimeout):
		t.Fatal("second recording frame was not written")
	}
	if got := fixture.endpoint.startCalls.Load(); got != 1 {
		t.Fatalf("endpoint starts after second segment = %d, want 1", got)
	}
	segments, err = fixture.repository.RecordingSegments(context.Background(), "call-default")
	if err != nil {
		t.Fatal(err)
	}
	if len(segments) != 2 ||
		segments[0].Status != store.RecordingSegmentReady ||
		segments[1].Status != store.RecordingSegmentRecording {
		t.Fatalf("active toggle segments = %+v", segments)
	}
	if err := fixture.service.FinalizeCall(context.Background(), "call-default"); err != nil {
		t.Fatal(err)
	}
	segments, err = fixture.repository.RecordingSegments(context.Background(), "call-default")
	if err != nil {
		t.Fatal(err)
	}
	if len(segments) != 2 ||
		segments[0].SegmentIndex != 1 ||
		segments[1].SegmentIndex != 2 ||
		segments[1].Status != store.RecordingSegmentReady {
		t.Fatalf("toggle segments = %+v", segments)
	}
}

func TestServiceNotifiesWhenRecordingBecomesReady(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-change", "", "incoming", true)
	if _, err := fixture.repository.SetCallRecordingEnabled(
		context.Background(),
		"call-change",
		true,
	); err != nil {
		t.Fatal(err)
	}
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	writer := receiveWriter(t, fixture.writers.created)
	receiveRecordingChange(t, fixture.changes)

	fixture.endpoint.capture <- make([]byte, fixture.endpoint.format.FrameBytes())
	select {
	case <-writer.writes:
	case <-time.After(recordingTestTimeout):
		t.Fatal("recording frame was not written")
	}
	if err := fixture.service.FinalizeCall(context.Background(), "call-change"); err != nil {
		t.Fatal(err)
	}

	receiveRecordingChange(t, fixture.changes)
	segments, err := fixture.repository.RecordingSegments(
		context.Background(),
		"call-change",
	)
	if err != nil {
		t.Fatal(err)
	}
	if len(segments) != 1 || segments[0].Status != store.RecordingSegmentReady {
		t.Fatalf("recording segments = %+v", segments)
	}
}

func TestServiceKeepsActiveRecordingAcrossAuthoritativeReconcile(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-still-active", "", "incoming", true)
	if _, err := fixture.repository.SetCallRecordingEnabled(
		context.Background(),
		"call-still-active",
		true,
	); err != nil {
		t.Fatal(err)
	}
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	writer := receiveWriter(t, fixture.writers.created)

	first := make([]byte, fixture.endpoint.format.FrameBytes())
	first[0] = 1
	fixture.endpoint.capture <- first
	select {
	case <-writer.writes:
	case <-time.After(recordingTestTimeout):
		t.Fatal("first recording frame was not written")
	}

	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	second := make([]byte, fixture.endpoint.format.FrameBytes())
	second[0] = 2
	fixture.endpoint.capture <- second
	select {
	case <-writer.writes:
	case <-time.After(recordingTestTimeout):
		t.Fatal("recording stopped during an active authoritative reconcile")
	}
}

func TestServiceOutgoingOverrideCanDisableRecording(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	requestID, err := fixture.service.PrepareOutgoing(
		context.Background(),
		"request-no-recording",
		false,
	)
	if err != nil {
		t.Fatal(err)
	}
	applyServiceTestCall(
		t,
		fixture.repository,
		"call-override",
		requestID,
		"outgoing",
		true,
	)
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	select {
	case writer := <-fixture.writers.created:
		t.Fatalf("unexpected writer = %+v", writer)
	case <-time.After(50 * time.Millisecond):
	}
	state, err := fixture.repository.CallRecordingState(context.Background(), "call-override")
	if err != nil {
		t.Fatal(err)
	}
	if state.Preference != store.RecordingPreferenceOverride || state.Enabled {
		t.Fatalf("override state = %+v", state)
	}
	if got := fixture.opener.opens.Load(); got != 0 {
		t.Fatalf("media opens = %d, want 0", got)
	}
}

func TestServicePersistsDialingToggleBeforeCallBecomesActive(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCallPhase(
		t,
		fixture.repository,
		"call-dialing-toggle",
		"",
		"outgoing",
		"dialing",
		false,
	)

	state, err := fixture.service.SetEnabled(
		context.Background(),
		"call-dialing-toggle",
		true,
	)
	if err != nil {
		t.Fatal(err)
	}
	if !state.Enabled || state.Status != store.RecordingStatePending {
		t.Fatalf("dialing state = %+v", state)
	}
	select {
	case writer := <-fixture.writers.created:
		t.Fatalf("recording started before the call was active: %+v", writer)
	case <-time.After(50 * time.Millisecond):
	}

	applyServiceTestCallPhase(
		t,
		fixture.repository,
		"call-dialing-toggle",
		"",
		"outgoing",
		"active",
		true,
	)
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	receiveWriter(t, fixture.writers.created)
	waitForRecordingStatus(t, fixture, "call-dialing-toggle", store.RecordingStateRecording)
	state, err = fixture.repository.CallRecordingState(
		context.Background(),
		"call-dialing-toggle",
	)
	if err != nil {
		t.Fatal(err)
	}
	if !state.Enabled || state.Status != store.RecordingStateRecording {
		t.Fatalf("active state = %+v", state)
	}
}

func TestCallRecordingsDoesNotCreateStateForHistoricalCall(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-history-only", "", "incoming", false)
	if err := fixture.repository.ApplyHardwareSnapshot(context.Background(), store.HardwareSnapshot{
		BootEpoch:  "boot-service-recording",
		Revision:   "snapshot-history-ended",
		ObservedAt: time.Date(2026, time.July, 23, 16, 1, 0, 0, time.UTC),
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := fixture.database.ExecContext(
		context.Background(),
		"DELETE FROM modemdeck_call_recording_state WHERE call_id = ?",
		"call-history-only",
	); err != nil {
		t.Fatal(err)
	}
	recordings, err := fixture.service.CallRecordings(
		context.Background(),
		"call-history-only",
	)
	if err != nil {
		t.Fatal(err)
	}
	if recordings.State.Status != store.RecordingStateOff ||
		recordings.State.Enabled ||
		len(recordings.Segments) != 0 {
		t.Fatalf("historical recordings = %+v", recordings)
	}
	if _, err := fixture.repository.CallRecordingState(
		context.Background(),
		"call-history-only",
	); !errors.Is(err, store.ErrRecordingNotFound) {
		t.Fatalf("CallRecordingState() error = %v, want ErrRecordingNotFound", err)
	}
}

func TestDeleteRecordingRemovesFileButKeepsCall(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-delete-segment", "", "incoming", false)
	path := createReadyRecordingFile(
		t,
		fixture,
		"call-delete-segment",
		"segment-delete",
	)

	if err := fixture.service.DeleteRecording(
		context.Background(),
		"call-delete-segment",
		"segment-delete",
	); err != nil {
		t.Fatalf("DeleteRecording() error = %v", err)
	}
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("recording file still exists: %v", err)
	}
	if _, err := os.Stat(filepath.Dir(path)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("empty call recording directory still exists: %v", err)
	}
	if _, err := fixture.repository.CallByID(
		context.Background(),
		"call-delete-segment",
	); err != nil {
		t.Fatalf("call was deleted with recording: %v", err)
	}
	if _, err := fixture.repository.RecordingSegment(
		context.Background(),
		"call-delete-segment",
		"segment-delete",
	); !errors.Is(err, store.ErrRecordingNotFound) {
		t.Fatalf("RecordingSegment() error = %v, want ErrRecordingNotFound", err)
	}
}

func TestDeleteRecordingKeepsFileWhenMetadataDeletionFails(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-delete-fails", "", "incoming", false)
	path := createReadyRecordingFile(
		t,
		fixture,
		"call-delete-fails",
		"segment-delete-fails",
	)
	failure := errors.New("delete metadata")
	fixture.service.repository = &failingDeleteRepository{
		Repository:       fixture.repository,
		deleteSegmentErr: failure,
	}

	if err := fixture.service.DeleteRecording(
		context.Background(),
		"call-delete-fails",
		"segment-delete-fails",
	); !errors.Is(err, failure) {
		t.Fatalf("DeleteRecording() error = %v, want %v", err, failure)
	}
	if _, err := os.Stat(path); err != nil {
		t.Fatalf("recording file was removed before metadata committed: %v", err)
	}
	if _, err := fixture.repository.RecordingSegment(
		context.Background(),
		"call-delete-fails",
		"segment-delete-fails",
	); err != nil {
		t.Fatalf("recording metadata changed after failed deletion: %v", err)
	}
}

func TestDeleteCallRemovesRecordingFilesAndCascadesMetadata(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-delete-history", "", "incoming", false)
	path := createReadyRecordingFile(
		t,
		fixture,
		"call-delete-history",
		"segment-cascade",
	)
	if err := fixture.repository.ApplyHardwareSnapshot(
		context.Background(),
		store.HardwareSnapshot{
			BootEpoch:  "boot-service-recording",
			Revision:   "snapshot-call-delete-ended",
			ObservedAt: time.Date(2026, time.July, 23, 16, 5, 0, 0, time.UTC),
		},
	); err != nil {
		t.Fatal(err)
	}

	if err := fixture.service.DeleteCall(
		context.Background(),
		"call-delete-history",
	); err != nil {
		t.Fatalf("DeleteCall() error = %v", err)
	}
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("recording file still exists: %v", err)
	}
	if _, err := os.Stat(filepath.Dir(path)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("empty call recording directory still exists: %v", err)
	}
	if _, err := fixture.repository.CallByID(
		context.Background(),
		"call-delete-history",
	); !errors.Is(err, store.ErrCallNotFound) {
		t.Fatalf("CallByID() error = %v, want ErrCallNotFound", err)
	}
	if _, err := fixture.repository.RecordingSegment(
		context.Background(),
		"call-delete-history",
		"segment-cascade",
	); !errors.Is(err, store.ErrRecordingNotFound) {
		t.Fatalf("RecordingSegment() error = %v, want ErrRecordingNotFound", err)
	}
}

func TestDeleteCallKeepsFilesWhenMetadataDeletionFails(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-delete-history-fails", "", "incoming", false)
	path := createReadyRecordingFile(
		t,
		fixture,
		"call-delete-history-fails",
		"segment-cascade-fails",
	)
	if err := fixture.repository.ApplyHardwareSnapshot(
		context.Background(),
		store.HardwareSnapshot{
			BootEpoch:  "boot-service-recording",
			Revision:   "snapshot-call-delete-fails-ended",
			ObservedAt: time.Date(2026, time.July, 23, 16, 5, 0, 0, time.UTC),
		},
	); err != nil {
		t.Fatal(err)
	}
	failure := errors.New("delete call metadata")
	fixture.service.repository = &failingDeleteRepository{
		Repository:    fixture.repository,
		deleteCallErr: failure,
	}

	if err := fixture.service.DeleteCall(
		context.Background(),
		"call-delete-history-fails",
	); !errors.Is(err, failure) {
		t.Fatalf("DeleteCall() error = %v, want %v", err, failure)
	}
	if _, err := os.Stat(path); err != nil {
		t.Fatalf("recording file was removed before call metadata committed: %v", err)
	}
	if _, err := fixture.repository.CallByID(
		context.Background(),
		"call-delete-history-fails",
	); err != nil {
		t.Fatalf("call metadata changed after failed deletion: %v", err)
	}
}

func TestDeleteRejectsActiveCallAndRecordingSegment(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-delete-active", "", "incoming", false)
	if err := fixture.service.DeleteCall(
		context.Background(),
		"call-delete-active",
	); !errors.Is(err, ErrConflict) {
		t.Fatalf("DeleteCall() error = %v, want ErrConflict", err)
	}
	if _, err := fixture.repository.CreateRecordingSegment(
		context.Background(),
		store.RecordingSegment{
			ID:           "segment-pending",
			CallID:       "call-delete-active",
			RelativePath: "call-delete-active/segment-pending.ogg",
		},
	); err != nil {
		t.Fatal(err)
	}
	if err := fixture.service.DeleteRecording(
		context.Background(),
		"call-delete-active",
		"segment-pending",
	); !errors.Is(err, ErrConflict) {
		t.Fatalf("DeleteRecording() error = %v, want ErrConflict", err)
	}
}

func TestServiceMediaUnavailableRemainsPendingUntilCallEnds(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-no-media", "", "incoming", false)
	state, err := fixture.service.SetEnabled(context.Background(), "call-no-media", true)
	if err != nil {
		t.Fatal(err)
	}
	if state.Status != store.RecordingStatePending || state.LastErrorCode != "" {
		t.Fatalf("pending state = %+v", state)
	}
	segments, listErr := fixture.repository.RecordingSegments(
		context.Background(),
		"call-no-media",
	)
	if listErr != nil {
		t.Fatal(listErr)
	}
	if len(segments) != 0 {
		t.Fatalf("segments before media becomes available = %+v", segments)
	}
	if err := fixture.publish(context.Background(), nil); err != nil {
		t.Fatal(err)
	}
	state, err = fixture.repository.CallRecordingState(context.Background(), "call-no-media")
	if err != nil {
		t.Fatal(err)
	}
	if state.Status != store.RecordingStateFailed ||
		state.LastErrorCode != "call_ended_before_recording" {
		t.Fatalf("terminal state = %+v", state)
	}
}

func TestServiceRecordsAgainAfterInterruptionDuringCall(t *testing.T) {
	for _, interruption := range []struct {
		name  string
		calls func(store.Call) []store.Call
	}{
		{"audio unavailable", func(call store.Call) []store.Call {
			call.MediaAvailable = false
			return []store.Call{call}
		}},
		{"call missing from the snapshot", func(store.Call) []store.Call { return nil }},
	} {
		t.Run(interruption.name, func(t *testing.T) {
			fixture := newServiceFixture(t, nil)
			ctx := context.Background()
			applyServiceTestCall(t, fixture.repository, "call-interruption", "", "incoming", true)
			if _, err := fixture.repository.SetCallRecordingEnabled(ctx, "call-interruption", true); err != nil {
				t.Fatal(err)
			}
			calls, err := fixture.repository.ActiveCalls(ctx)
			if err != nil {
				t.Fatal(err)
			}
			recordFrame := func() {
				t.Helper()
				if err := fixture.publish(ctx, calls); err != nil {
					t.Fatal(err)
				}
				writer := receiveWriter(t, fixture.writers.created)
				endpoint := fixture.opener.endpoint
				endpoint.capture <- make([]byte, endpoint.format.FrameBytes())
				select {
				case <-writer.writes:
				case <-time.After(recordingTestTimeout):
					t.Fatal("recording frame was not written")
				}
			}

			recordFrame()
			if err := fixture.publish(ctx, interruption.calls(calls[0])); err != nil {
				t.Fatal(err)
			}
			recordFrame()
			if err := fixture.publish(ctx, nil); err != nil {
				t.Fatal(err)
			}

			segments, err := fixture.repository.RecordingSegments(ctx, "call-interruption")
			if err != nil {
				t.Fatal(err)
			}
			if len(segments) != 2 ||
				segments[0].Status != store.RecordingSegmentReady || segments[0].DurationMS != 20 ||
				segments[1].Status != store.RecordingSegmentReady || segments[1].DurationMS != 20 {
				t.Fatalf("segments = %+v, want the audio from before and after the interruption", segments)
			}
		})
	}
}

func TestServiceWriterBackpressureFailsSegmentWithoutRetry(t *testing.T) {
	fixture := newServiceFixture(t, ErrBackpressure)
	applyServiceTestCall(t, fixture.repository, "call-backpressure", "", "incoming", true)
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := fixture.service.SetEnabled(
		context.Background(),
		"call-backpressure",
		true,
	); err != nil {
		t.Fatal(err)
	}
	receiveWriter(t, fixture.writers.created)
	frame := make([]byte, fixture.endpoint.format.FrameBytes())
	fixture.endpoint.capture <- frame

	eventuallyRecording(t, func() bool {
		segments, err := fixture.repository.RecordingSegments(
			context.Background(),
			"call-backpressure",
		)
		return err == nil &&
			len(segments) == 1 &&
			segments[0].Status == store.RecordingSegmentFailed &&
			segments[0].FailureCode == "backpressure"
	})
	select {
	case workerErr := <-fixture.reports:
		if !errors.Is(workerErr, ErrBackpressure) {
			t.Fatalf("worker report = %v, want ErrBackpressure", workerErr)
		}
	case <-time.After(recordingTestTimeout):
		t.Fatal("recording worker error was not reported")
	}
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := fixture.writers.count(); got != 1 {
		t.Fatalf("writer attempts = %d, want 1", got)
	}
}

func TestServiceDoesNotRetryInterruptedGeneration(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-interrupted", "", "incoming", true)
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	state, err := fixture.repository.SetCallRecordingEnabled(
		context.Background(),
		"call-interrupted",
		true,
	)
	if err != nil {
		t.Fatal(err)
	}
	segment, err := fixture.repository.CreateRecordingSegment(
		context.Background(),
		store.RecordingSegment{
			ID:           "segment-interrupted",
			CallID:       "call-interrupted",
			RelativePath: "call-interrupted/segment-interrupted.ogg",
		},
	)
	if err != nil {
		t.Fatal(err)
	}
	if err := fixture.repository.MarkRecordingSegmentStarted(
		context.Background(),
		segment.CallID,
		segment.ID,
		time.Now().UTC(),
	); err != nil {
		t.Fatal(err)
	}
	if err := fixture.repository.FailInterruptedRecordingSegments(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	returned, err := fixture.service.SetEnabled(
		context.Background(),
		"call-interrupted",
		true,
	)
	if err != nil {
		t.Fatal(err)
	}
	if returned.Generation != state.Generation ||
		returned.Status != store.RecordingStateFailed {
		t.Fatalf("same generation state = %+v", returned)
	}
	select {
	case writer := <-fixture.writers.created:
		t.Fatalf("interrupted generation retried with writer %+v", writer)
	case <-time.After(50 * time.Millisecond):
	}
	if got := fixture.opener.opens.Load(); got != 0 {
		t.Fatalf("media opens for interrupted generation = %d, want 0", got)
	}

	if _, err := fixture.service.SetEnabled(
		context.Background(),
		"call-interrupted",
		false,
	); err != nil {
		t.Fatal(err)
	}
	retried, err := fixture.service.SetEnabled(
		context.Background(),
		"call-interrupted",
		true,
	)
	if err != nil {
		t.Fatal(err)
	}
	if retried.Generation != state.Generation+2 ||
		!recordingStarting(retried.Status) {
		t.Fatalf("explicit retry state = %+v", retried)
	}
	receiveWriter(t, fixture.writers.created)
	waitForRecordingStatus(t, fixture, "call-interrupted", store.RecordingStateRecording)
}

func TestServiceRemoteCallRemovalFinalizesRecording(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-remote-end", "", "incoming", true)
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := fixture.service.SetEnabled(
		context.Background(),
		"call-remote-end",
		true,
	); err != nil {
		t.Fatal(err)
	}
	writer := receiveWriter(t, fixture.writers.created)
	waitForRecordingStatus(t, fixture, "call-remote-end", store.RecordingStateRecording)
	fixture.endpoint.capture <- make([]byte, fixture.endpoint.format.FrameBytes())
	select {
	case <-writer.writes:
	case <-time.After(recordingTestTimeout):
		t.Fatal("recording frame was not written")
	}
	if err := fixture.publish(context.Background(), nil); err != nil {
		t.Fatal(err)
	}
	eventuallyRecording(t, func() bool {
		segments, err := fixture.repository.RecordingSegments(
			context.Background(),
			"call-remote-end",
		)
		return err == nil && len(segments) == 1 &&
			segments[0].Status == store.RecordingSegmentReady
	})
	if got := fixture.endpoint.closeCalls.Load(); got != 1 {
		t.Fatalf("endpoint closes = %d, want 1", got)
	}
}

func TestServiceReconcileDoesNotWaitForEndpointStart(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	gate := make(chan struct{})
	fixture.endpoint.startGate = gate
	var releaseOnce sync.Once
	release := func() { releaseOnce.Do(func() { close(gate) }) }
	t.Cleanup(release)
	applyServiceTestCall(t, fixture.repository, "call-slow-start", "", "incoming", true)
	if _, err := fixture.repository.SetCallRecordingEnabled(
		context.Background(),
		"call-slow-start",
		true,
	); err != nil {
		t.Fatal(err)
	}

	reconciled := make(chan error, 1)
	go func() {
		reconciled <- fixture.reconcile(context.Background())
	}()
	select {
	case err := <-reconciled:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(recordingTestTimeout):
		t.Fatal("reconcile waited for the endpoint START")
	}
	eventuallyRecording(t, func() bool {
		return fixture.endpoint.startCalls.Load() == 1
	})
	state, err := fixture.repository.CallRecordingState(context.Background(), "call-slow-start")
	if err != nil {
		t.Fatal(err)
	}
	if state.Status != store.RecordingStatePending {
		t.Fatalf("state while endpoint starts = %+v", state)
	}
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}

	release()
	writer := receiveWriter(t, fixture.writers.created)
	waitForRecordingStatus(t, fixture, "call-slow-start", store.RecordingStateRecording)
	fixture.endpoint.capture <- make([]byte, fixture.endpoint.format.FrameBytes())
	select {
	case <-writer.writes:
	case <-time.After(recordingTestTimeout):
		t.Fatal("recording frame was not written after the endpoint started")
	}
	if got := fixture.writers.count(); got != 1 {
		t.Fatalf("writer attempts = %d, want 1", got)
	}
}

func TestServiceCallEndingDuringEndpointStartCleansUp(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	fixture.endpoint.startGate = make(chan struct{})
	applyServiceTestCall(t, fixture.repository, "call-ends-starting", "", "incoming", true)
	if _, err := fixture.repository.SetCallRecordingEnabled(
		context.Background(),
		"call-ends-starting",
		true,
	); err != nil {
		t.Fatal(err)
	}
	if err := fixture.reconcile(context.Background()); err != nil {
		t.Fatal(err)
	}
	writer := receiveWriter(t, fixture.writers.created)
	eventuallyRecording(t, func() bool {
		return fixture.endpoint.startCalls.Load() == 1
	})

	ended := make(chan error, 1)
	go func() {
		ended <- fixture.publish(context.Background(), nil)
	}()
	select {
	case err := <-ended:
		// The worker may finish before the reconcile reaches it; either way
		// the stop must not surface anything but the empty recording.
		if err != nil && !errors.Is(err, ErrNoAudio) {
			t.Fatalf("publish() error = %v, want nil or ErrNoAudio", err)
		}
	case <-time.After(recordingTestTimeout):
		t.Fatal("ending the call waited for the endpoint START")
	}

	segments, err := fixture.repository.RecordingSegments(
		context.Background(),
		"call-ends-starting",
	)
	if err != nil {
		t.Fatal(err)
	}
	if len(segments) != 1 ||
		segments[0].Status != store.RecordingSegmentFailed ||
		segments[0].FailureCode != "no_audio" {
		t.Fatalf("segments after call ended during start = %+v", segments)
	}
	state, err := fixture.repository.CallRecordingState(
		context.Background(),
		"call-ends-starting",
	)
	if err != nil {
		t.Fatal(err)
	}
	if state.Status != store.RecordingStateFailed || state.ActiveSegmentID != "" {
		t.Fatalf("state after call ended during start = %+v", state)
	}
	writer.mu.Lock()
	finished := writer.finished
	writer.mu.Unlock()
	if !finished {
		t.Fatal("writer was not aborted")
	}
	if got := fixture.endpoint.closeCalls.Load(); got != 1 {
		t.Fatalf("endpoint closes = %d, want 1", got)
	}
	fixture.service.mu.Lock()
	workers := len(fixture.service.workers)
	fixture.service.mu.Unlock()
	if workers != 0 {
		t.Fatalf("recording workers after call ended = %d, want 0", workers)
	}
}

func TestServiceRequestCleanupUsesBoundedBatches(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	ctx := context.Background()
	transaction, err := fixture.database.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	for index := 0; index < requestCleanupBatch+1; index++ {
		if _, err := transaction.ExecContext(
			ctx,
			`INSERT INTO modemdeck_call_recording_requests (request_id, enabled, created_at)
			 VALUES (?, 1, '2000-01-01 00:00:00')`,
			fmt.Sprintf("expired-request-%03d", index),
		); err != nil {
			_ = transaction.Rollback()
			t.Fatal(err)
		}
	}
	if _, err := transaction.ExecContext(
		ctx,
		`INSERT INTO modemdeck_call_recording_requests (request_id, enabled, created_at)
		 VALUES ('recent-request', 0, CURRENT_TIMESTAMP)`,
	); err != nil {
		_ = transaction.Rollback()
		t.Fatal(err)
	}
	if err := transaction.Commit(); err != nil {
		t.Fatal(err)
	}

	if err := fixture.service.Recover(ctx); err != nil {
		t.Fatal(err)
	}
	if got := countServiceRequests(t, fixture.database, "created_at < '2020-01-01'"); got != 1 {
		t.Fatalf("expired rows after first bounded cleanup = %d, want 1", got)
	}
	if err := fixture.reconcile(ctx); err != nil {
		t.Fatal(err)
	}
	if got := countServiceRequests(t, fixture.database, "created_at < '2020-01-01'"); got != 0 {
		t.Fatalf("expired rows after backlog cleanup = %d, want 0", got)
	}
	if got := countServiceRequests(t, fixture.database, "request_id = 'recent-request'"); got != 1 {
		t.Fatalf("recent request rows = %d, want 1", got)
	}
}

func TestRecoverRemovesTruncatedPublishedFileForInterruptedSegment(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	ctx := context.Background()
	applyServiceTestCall(t, fixture.repository, "call-recover-file", "", "incoming", true)
	if _, err := fixture.repository.EnsureCallRecordingState(ctx, "call-recover-file"); err != nil {
		t.Fatal(err)
	}
	if _, err := fixture.repository.SetCallRecordingEnabled(ctx, "call-recover-file", true); err != nil {
		t.Fatal(err)
	}
	segment, err := fixture.repository.CreateRecordingSegment(ctx, store.RecordingSegment{
		ID:           "segment-recover-file",
		CallID:       "call-recover-file",
		RelativePath: "call-recover-file/segment-recover-file.ogg",
	})
	if err != nil {
		t.Fatal(err)
	}
	callDirectory := filepath.Join(fixture.service.files.root, segment.CallID)
	if err := os.Mkdir(callDirectory, 0o700); err != nil {
		t.Fatal(err)
	}
	final := filepath.Join(callDirectory, segment.ID+".ogg")
	pages := createPagesForSerial(
		generateChecksumTable(), []byte{0x08, 0x00}, pageHeaderTypeEndOfStream, 960, 1, 0,
	)
	page := pages[0].data
	if err := os.WriteFile(final, page[:len(page)-1], 0o600); err != nil {
		t.Fatal(err)
	}

	if err := fixture.service.Recover(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(final); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("interrupted published file still exists: %v", err)
	}
	stored, err := fixture.repository.RecordingSegment(ctx, segment.CallID, segment.ID)
	if err != nil {
		t.Fatal(err)
	}
	if stored.Status != store.RecordingSegmentFailed ||
		stored.FailureCode != "interrupted" {
		t.Fatalf("recovered segment = %+v", stored)
	}
}

func TestRecoverRemovesReadyFileWithoutMetadata(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	applyServiceTestCall(t, fixture.repository, "call-orphaned-file", "", "incoming", false)
	path := createReadyRecordingFile(
		t,
		fixture,
		"call-orphaned-file",
		"segment-orphaned-file",
	)
	if err := fixture.repository.DeleteRecordingSegment(
		context.Background(),
		"call-orphaned-file",
		"segment-orphaned-file",
	); err != nil {
		t.Fatal(err)
	}

	if err := fixture.service.Recover(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("orphaned ready file still exists: %v", err)
	}
}

func TestRecoverRemovesOrphanWithSameNameAsDeferredSegment(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	ctx := context.Background()
	root := fixture.service.files.root
	const segmentID = "sample"
	const name = segmentID + ".ogg"
	page := createPagesForSerial(
		generateChecksumTable(), []byte{0x08, 0x00}, pageHeaderTypeEndOfStream, 960, 1, 0,
	)[0].data
	for _, callID := range []string{"call-left", "call-right"} {
		directory := filepath.Join(root, callID)
		if err := os.Mkdir(directory, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(directory, name), page, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	// Give metadata to the first entry in filesystem order so it is deferred before the orphan is visited.
	entries, err := fixture.service.files.recoveryEntries()
	if err != nil || len(entries) != 2 {
		t.Fatalf("scan recordings = %+v, %v, want two entries", entries, err)
	}
	callID := entries[0].callID
	applyServiceTestCall(t, fixture.repository, callID, "", "incoming", true)
	segment, err := fixture.repository.CreateRecordingSegment(ctx, store.RecordingSegment{
		ID: segmentID, CallID: callID, RelativePath: callID + "/" + name,
	})
	if err != nil {
		t.Fatal(err)
	}
	fixture.service.durationOf = func(io.Reader) (time.Duration, error) {
		return oggOpusDuration(iotest.ErrReader(unix.EIO))
	}

	if err := fixture.service.Recover(ctx); err != nil {
		t.Fatal(err)
	}
	if got := len(fixture.reports); got != 1 {
		t.Fatalf("recovery reported %d failures, want 1", got)
	}
	if err := <-fixture.reports; !errors.Is(err, unix.EIO) || !strings.Contains(err.Error(), callID) {
		t.Errorf("recovery report = %v, want EIO for %s", err, callID)
	}
	deferredPath := filepath.Join(root, segment.RelativePath)
	if contents, err := os.ReadFile(deferredPath); err != nil || !bytes.Equal(contents, page) {
		t.Errorf("deferred recording %s was not preserved: %v", deferredPath, err)
	}
	orphan := filepath.Join(root, entries[1].callID, name)
	if _, err := os.Stat(orphan); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("orphaned recording %s still exists: %v", orphan, err)
	}
}

func TestRecoverDefersOnlyUnreadablePublishedSegment(t *testing.T) {
	for _, name := range []string{
		"open ENXIO", "open EACCES", "stat", "read", "unsafe file", "unsafe opened file", "unsafe call directory",
	} {
		t.Run(name, func(t *testing.T) {
			testRecoverDefersOnlyUnreadablePublishedSegment(t, name)
		})
	}
}

func testRecoverDefersOnlyUnreadablePublishedSegment(t *testing.T, failure string) {
	t.Helper()
	fixture := newServiceFixture(t, nil)
	ctx := context.Background()
	page := createPagesForSerial(
		generateChecksumTable(), []byte{0x08, 0x00}, pageHeaderTypeEndOfStream, 960, 1, 0,
	)[0].data
	createSegment := func(call, name string, published bool) store.RecordingSegment {
		t.Helper()
		callID, segmentID := "call-"+call, "segment-"+name
		applyServiceTestCall(t, fixture.repository, callID, "", "incoming", true)
		if _, err := fixture.repository.SetCallRecordingEnabled(ctx, callID, true); err != nil {
			t.Fatal(err)
		}
		segment, err := fixture.repository.CreateRecordingSegment(ctx, store.RecordingSegment{
			ID: segmentID, CallID: callID, RelativePath: callID + "/" + segmentID + ".ogg",
		})
		if err != nil {
			t.Fatal(err)
		}
		if published {
			path := filepath.Join(fixture.service.files.root, segment.RelativePath)
			if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(path, page, 0o600); err != nil {
				t.Fatal(err)
			}
		}
		return segment
	}
	healthyCall := "two"
	if failure == "unsafe file" {
		healthyCall = "one"
	}
	healthy := createSegment(healthyCall, "two", true)
	deferred := createSegment("one", "one", true)
	missing := createSegment("missing", "missing", false)
	protected := []store.RecordingSegment{deferred}
	if failure == "unsafe call directory" {
		// The initially unlistable directory says nothing about this row's file.
		protected = append(protected, createSegment("one", "unlisted", false))
	}
	active := protected[len(protected)-1]
	path := filepath.Join(fixture.service.files.root, deferred.RelativePath)

	var repair func()
	wantErr := ErrStorage
	switch failure {
	case "open ENXIO", "open EACCES":
		wantErr = unix.ENXIO
		if failure == "open EACCES" {
			wantErr = unix.EACCES
		}
		fixture.service.files.openRecordingAt = func(dir int, name string, flags int, mode uint32) (int, error) {
			if name == filepath.Base(path) {
				return -1, wantErr
			}
			return unix.Openat(dir, name, flags, mode)
		}
		repair = func() { fixture.service.files.openRecordingAt = unix.Openat }
	case "stat":
		wantErr = unix.EIO
		fixture.service.statFile = func(file *os.File) (os.FileInfo, error) {
			if file.Name() == filepath.Base(path) {
				return nil, unix.EIO
			}
			return file.Stat()
		}
		repair = func() { fixture.service.statFile = (*os.File).Stat }
	case "read":
		wantErr = unix.EIO
		fixture.service.durationOf = func(reader io.Reader) (time.Duration, error) {
			if reader.(*os.File).Name() == filepath.Base(path) {
				return oggOpusDuration(iotest.ErrReader(unix.EIO))
			}
			return oggOpusDuration(reader)
		}
		repair = func() { fixture.service.durationOf = oggOpusDuration }
	case "unsafe opened file":
		fixture.service.files.openRecordingAt = func(dir int, name string, flags int, mode uint32) (int, error) {
			if name == filepath.Base(path) {
				if err := os.Chmod(path, 0o644); err != nil {
					t.Fatal(err)
				}
			}
			return unix.Openat(dir, name, flags, mode)
		}
		repair = func() {
			fixture.service.files.openRecordingAt = unix.Openat
			if err := os.Chmod(path, 0o600); err != nil {
				t.Fatal(err)
			}
		}
	case "unsafe file", "unsafe call directory":
		target, mode := path, os.FileMode(0o644)
		if failure == "unsafe call directory" {
			target, mode = filepath.Dir(path), 0o600
		}
		info, err := os.Stat(target)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(target, mode); err != nil {
			t.Fatal(err)
		}
		repair = func() {
			if err := os.Chmod(target, info.Mode().Perm()); err != nil {
				t.Fatal(err)
			}
		}
		t.Cleanup(repair)
	}
	if failure != "read" {
		fixture.service.durationOf = func(reader io.Reader) (time.Duration, error) {
			if reader.(*os.File).Name() == filepath.Base(path) {
				t.Error("recovery read an unsafe or unreadable recording")
			}
			return oggOpusDuration(reader)
		}
	}
	if err := fixture.service.Recover(ctx); err != nil {
		t.Errorf("Recover() returned %v for one unreadable segment", err)
	}
	reports := make(map[string]error)
	if got := len(fixture.reports); got != len(protected) {
		t.Errorf("recovery reported %d failures, want %d", got, len(protected))
	}
	for len(fixture.reports) > 0 {
		err := <-fixture.reports
		for _, segment := range protected {
			if strings.Contains(err.Error(), "segment "+segment.ID+":") {
				if reports[segment.ID] != nil {
					t.Errorf("segment %s was reported twice", segment.ID)
				}
				reports[segment.ID] = err
			}
		}
	}
	readSegment := func(segment store.RecordingSegment) store.RecordingSegment {
		t.Helper()
		got, err := fixture.repository.RecordingSegment(ctx, segment.CallID, segment.ID)
		if err != nil {
			t.Fatal(err)
		}
		return got
	}
	for _, segment := range protected {
		if err := reports[segment.ID]; !errors.Is(err, wantErr) || !strings.Contains(err.Error(), segment.CallID) {
			t.Errorf("read failure report = %v, want %v for %s/%s", err, wantErr, segment.CallID, segment.ID)
		}
		if got := readSegment(segment); !reflect.DeepEqual(got, segment) {
			t.Errorf("deferred segment changed from %+v to %+v", segment, got)
		}
	}
	state, err := fixture.repository.CallRecordingState(ctx, active.CallID)
	if err != nil || state.ActiveSegmentID != active.ID || state.Status != store.RecordingStatePending {
		t.Errorf("deferred call state = %+v, %v", state, err)
	}
	assertReady := func(segment store.RecordingSegment) {
		t.Helper()
		got := readSegment(segment)
		if got.Status != store.RecordingSegmentReady || got.DurationMS != 20 ||
			got.SizeBytes != int64(len(page)) || got.FailureCode != "interrupted" {
			t.Errorf("recovered segment = %+v", got)
		}
	}
	assertReady(healthy)
	if got := readSegment(missing); got.Status != store.RecordingSegmentFailed || got.FailureCode != "interrupted" {
		t.Errorf("missing segment = %+v", got)
	}
	state, err = fixture.repository.CallRecordingState(ctx, missing.CallID)
	if err != nil || state.ActiveSegmentID != "" || state.LastErrorCode != "interrupted" {
		t.Errorf("interrupted call state = %+v, %v", state, err)
	}

	repair()
	fixture.service.durationOf = oggOpusDuration
	if contents, err := os.ReadFile(path); err != nil || !bytes.Equal(contents, page) {
		t.Errorf("deferred file after recovery = %x, %v", contents, err)
	}
	if err := fixture.service.Recover(ctx); err != nil {
		t.Fatal(err)
	}
	assertReady(deferred)
}

func TestRecoverReturnsRootDirectoryFailure(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	if err := os.Chmod(fixture.service.files.root, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := fixture.service.Recover(context.Background()); !errors.Is(err, ErrStorage) {
		t.Errorf("Recover() with an invalid recording directory returned %v, want ErrStorage", err)
	}
}

func TestRecoverKeepsRecordingsOfThousandsOfCalls(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	ctx := context.Background()
	const calls = 5_001
	if _, err := fixture.database.Exec(`
		WITH RECURSIVE kept(number) AS (
			SELECT 1 UNION ALL SELECT number + 1 FROM kept WHERE number < ?
		)
		INSERT INTO call_history (id, direction, phase, created_at, ended_at)
		SELECT printf('call-kept-%05d', number), 'incoming', 'ended',
			'2026-07-23 16:00:00', '2026-07-23 16:01:00'
		FROM kept`, calls); err != nil {
		t.Fatal(err)
	}
	if _, err := fixture.database.Exec(`
		INSERT INTO modemdeck_call_recordings (
			id, call_id, segment_index, status, started_at, ended_at,
			duration_ms, size_bytes, relative_path
		)
		SELECT 'segment-' || id, id, 1, 'ready', created_at, ended_at,
			1000, 8, id || '/segment-' || id || '.ogg'
		FROM call_history`); err != nil {
		t.Fatal(err)
	}
	for number := 1; number <= calls; number++ {
		callID := fmt.Sprintf("call-kept-%05d", number)
		directory := filepath.Join(fixture.service.files.root, callID)
		if err := os.Mkdir(directory, 0o700); err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(directory, "segment-"+callID+".ogg")
		if err := os.WriteFile(path, []byte("OggSdata"), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	if err := fixture.service.Recover(ctx); err != nil {
		t.Fatalf("Recover() with recordings of %d calls error = %v", calls, err)
	}
	for _, callID := range []string{"call-kept-00001", "call-kept-05001"} {
		download, err := fixture.service.Download(ctx, callID, "segment-"+callID)
		if err != nil {
			t.Fatalf("Download(%s) after startup error = %v", callID, err)
		}
		_ = download.File.Close()
	}
}

func TestRecoverReturnsDatabaseQueryFailure(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	// A local scan error still requires the database to identify affected segments.
	if err := os.Mkdir(filepath.Join(fixture.service.files.root, "call-insecure"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := fixture.database.Close(); err != nil {
		t.Fatal(err)
	}
	if err := fixture.service.Recover(context.Background()); err == nil || !strings.Contains(err.Error(), "query recording segments") {
		t.Errorf("Recover() returned %v, want recording segment query failure", err)
	}
}

func TestServiceKeepsPartialRecordingAfterMidCallFailure(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	useOggWriter(fixture, 3)
	ctx := context.Background()
	applyServiceTestCall(t, fixture.repository, "call-partial", "", "incoming", true)
	if err := fixture.reconcile(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := fixture.service.SetEnabled(ctx, "call-partial", true); err != nil {
		t.Fatal(err)
	}
	waitForRecordingStatus(t, fixture, "call-partial", store.RecordingStateRecording)
	for range 3 {
		fixture.endpoint.capture <- make([]byte, fixture.endpoint.format.FrameBytes())
	}

	var segment store.RecordingSegment
	eventuallyRecording(t, func() bool {
		segments, err := fixture.repository.RecordingSegments(ctx, "call-partial")
		if err != nil || len(segments) != 1 {
			return false
		}
		segment = segments[0]
		return segment.Status != store.RecordingSegmentRecording
	})
	if segment.Status != store.RecordingSegmentReady ||
		segment.FailureCode != "codec_failure" ||
		segment.DurationMS != 40 ||
		segment.SizeBytes <= 0 {
		t.Fatalf("partial segment = %+v", segment)
	}
	state, err := fixture.repository.CallRecordingState(ctx, "call-partial")
	if err != nil {
		t.Fatal(err)
	}
	if state.Status != store.RecordingStateFailed || state.LastErrorCode != "codec_failure" {
		t.Fatalf("partial state = %+v", state)
	}
	select {
	case workerErr := <-fixture.reports:
		if !errors.Is(workerErr, ErrCodec) {
			t.Fatalf("worker report = %v, want ErrCodec", workerErr)
		}
	case <-time.After(recordingTestTimeout):
		t.Fatal("mid-call recording error was not reported")
	}

	download, err := fixture.service.Download(ctx, "call-partial", segment.ID)
	if err != nil {
		t.Fatal(err)
	}
	defer download.File.Close()
	if download.Segment.FailureCode != "codec_failure" {
		t.Fatalf("download segment = %+v", download.Segment)
	}
	duration, err := oggOpusDuration(download.File)
	if err != nil || duration != 40*time.Millisecond {
		t.Fatalf("downloaded recording duration = %v, %v", duration, err)
	}
}

func TestRecoverCompletesPublishedSegmentAfterCompletionWriteFailed(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	codecs := useOggWriter(fixture, 0)
	failing := &failingCompleteRepository{
		Repository:  fixture.repository,
		completeErr: errors.New("database is locked"),
	}
	fixture.service.repository = failing
	ctx := context.Background()
	applyServiceTestCall(t, fixture.repository, "call-unrecorded", "", "incoming", true)
	if err := fixture.reconcile(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := fixture.service.SetEnabled(ctx, "call-unrecorded", true); err != nil {
		t.Fatal(err)
	}
	waitForRecordingStatus(t, fixture, "call-unrecorded", store.RecordingStateRecording)
	for range 2 {
		fixture.endpoint.capture <- make([]byte, fixture.endpoint.format.FrameBytes())
	}
	eventuallyRecording(t, func() bool { return codecs.encodes.Load() == 2 })
	if _, err := fixture.service.SetEnabled(ctx, "call-unrecorded", false); err == nil {
		t.Fatal("disabling did not report the failed completion")
	}
	segments, err := fixture.repository.RecordingSegments(ctx, "call-unrecorded")
	if err != nil {
		t.Fatal(err)
	}
	if len(segments) != 1 ||
		segments[0].Status != store.RecordingSegmentFailed ||
		segments[0].FailureCode != "database_write" {
		t.Fatalf("segments after failed completion = %+v", segments)
	}
	published := filepath.Join(fixture.service.files.root, segments[0].RelativePath)
	info, err := os.Stat(published)
	if err != nil {
		t.Fatalf("published recording was not kept: %v", err)
	}
	if err := fixture.service.Recover(ctx); !errors.Is(err, failing.completeErr) {
		t.Fatalf("recovery with failing database returned %v, want %v", err, failing.completeErr)
	}

	var reported error
	restarted, err := New(fixture.repository, fixture.core, Options{
		RootDirectory: fixture.service.files.root,
		CodecFactory:  unusedCodecFactory{},
		Report:        func(err error) { reported = err },
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = restarted.Close(context.Background()) })
	restarted.durationOf = func(io.Reader) (time.Duration, error) {
		return oggOpusDuration(iotest.ErrReader(unix.EIO))
	}
	if err := restarted.Recover(ctx); err != nil || !errors.Is(reported, unix.EIO) {
		t.Errorf("recovery with unreadable file returned %v, reported %v, want nil and EIO", err, reported)
	}
	kept, err := os.Stat(published)
	if err != nil || !os.SameFile(info, kept) {
		t.Fatalf("published file after read failure = %v, %v", kept, err)
	}
	pending, err := fixture.repository.RecordingSegment(ctx, segments[0].CallID, segments[0].ID)
	if err != nil || pending.Status != segments[0].Status || pending.FailureCode != "database_write" {
		t.Fatalf("segment after read failure = %+v, %v", pending, err)
	}
	restarted.durationOf = oggOpusDuration
	if err := restarted.Recover(ctx); err != nil {
		t.Fatal(err)
	}
	segment, err := fixture.repository.RecordingSegment(ctx, "call-unrecorded", segments[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if segment.Status != store.RecordingSegmentReady ||
		segment.FailureCode != "database_write" ||
		segment.DurationMS != 40 ||
		segment.SizeBytes != info.Size() {
		t.Fatalf("recovered segment = %+v", segment)
	}
	download, err := restarted.Download(ctx, "call-unrecorded", segment.ID)
	if err != nil {
		t.Fatal(err)
	}
	_ = download.File.Close()
}

func TestServiceKeepsPublishedRecordingAfterDirectorySyncFailure(t *testing.T) {
	fixture := newServiceFixture(t, nil)
	codecs := useOggWriter(fixture, 0)
	fixture.service.writers = unsyncableDirectoryWriterFactory{}
	ctx := context.Background()
	const callID = "call-directory-sync"
	applyServiceTestCall(t, fixture.repository, callID, "", "incoming", true)
	if err := fixture.reconcile(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := fixture.service.SetEnabled(ctx, callID, true); err != nil {
		t.Fatal(err)
	}
	waitForRecordingStatus(t, fixture, callID, store.RecordingStateRecording)
	fixture.endpoint.capture <- make([]byte, fixture.endpoint.format.FrameBytes())
	eventuallyRecording(t, func() bool { return codecs.encodes.Load() == 1 })
	_, err := fixture.service.SetEnabled(ctx, callID, false)
	if !errors.Is(err, unix.EBADF) || !errors.Is(err, ErrStorage) {
		t.Fatalf("finalization error = %v, want storage error from directory fsync", err)
	}
	segments, err := fixture.repository.RecordingSegments(ctx, callID)
	if err != nil || len(segments) != 1 ||
		segments[0].Status != store.RecordingSegmentFailed || segments[0].FailureCode != "storage_io" {
		t.Fatalf("segments after sync failure = %+v, %v", segments, err)
	}
	file, err := fixture.service.files.open(segments[0].RelativePath)
	if err != nil {
		t.Fatalf("published recording after sync failure: %v", err)
	}
	defer file.Close()
	if duration, err := oggOpusDuration(file); err != nil || duration != 20*time.Millisecond {
		t.Fatalf("published duration = %v, %v", duration, err)
	}
}

// An O_PATH directory descriptor supports renameat2 but fsync returns EBADF.
type unsyncableDirectoryWriterFactory struct{}

func (unsyncableDirectoryWriterFactory) New(
	files *fileStore,
	callID, segmentID string,
	format callmedia.PCMFormat,
	codecs callmedia.OpusCodecFactory,
) (segmentWriter, string, error) {
	writer, relative, err := (productionWriterFactory{}).New(files, callID, segmentID, format, codecs)
	if err != nil {
		return nil, "", err
	}
	segment := writer.(*oggSegmentWriter).segment
	directory := segment.directory
	fd, err := unix.Openat(int(directory.Fd()), ".", unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		_ = writer.Abort()
		return nil, "", err
	}
	segment.directory = os.NewFile(uintptr(fd), directory.Name())
	if err := directory.Close(); err != nil {
		_ = writer.Abort()
		return nil, "", err
	}
	return writer, relative, nil
}

// useOggWriter makes the fixture record real Ogg Opus files. The codec fails
// on frame failAt (0 never fails), as a mid-call codec error would.
func useOggWriter(fixture *serviceFixture, failAt int) *packetCodecFactory {
	codecs := &packetCodecFactory{failAt: failAt}
	fixture.service.writers = productionWriterFactory{}
	fixture.service.codecs = codecs
	return codecs
}

type packetCodecFactory struct {
	failAt  int
	encodes atomic.Int32
}

func (f *packetCodecFactory) New(format callmedia.PCMFormat) (callmedia.OpusCodec, error) {
	return &packetCodec{factory: f, format: format}, nil
}

// packetCodec encodes every frame as one 20 ms Opus packet (TOC config 1,
// SILK narrowband 20 ms, one frame).
type packetCodec struct {
	callmedia.OpusCodec
	factory *packetCodecFactory
	format  callmedia.PCMFormat
}

func (c *packetCodec) Format() callmedia.PCMFormat { return c.format }

func (c *packetCodec) Encode([]byte) ([]byte, error) {
	count := int(c.factory.encodes.Add(1))
	if c.factory.failAt != 0 && count >= c.factory.failAt {
		return nil, errors.New("encoder failed")
	}
	return []byte{0x08, 0x00}, nil
}

func (c *packetCodec) Close() error { return nil }

type failingCompleteRepository struct {
	Repository
	completeErr error
}

func (r *failingCompleteRepository) CompleteRecordingSegment(
	context.Context,
	string,
	string,
	time.Time,
	int64,
	int64,
	string,
) error {
	return r.completeErr
}

type serviceFixture struct {
	database   *sql.DB
	repository *store.Store
	service    *Service
	core       *callmedia.Core
	opener     *recordingEndpointOpener
	endpoint   *recordingEndpoint
	writers    *memoryWriterFactory
	reports    chan error
	changes    chan struct{}
}

type failingDeleteRepository struct {
	Repository
	deleteSegmentErr error
	deleteCallErr    error
}

func (r *failingDeleteRepository) DeleteRecordingSegment(
	ctx context.Context,
	callID string,
	segmentID string,
) error {
	if r.deleteSegmentErr != nil {
		return r.deleteSegmentErr
	}
	return r.Repository.DeleteRecordingSegment(ctx, callID, segmentID)
}

func (r *failingDeleteRepository) DeleteCall(ctx context.Context, callID string) error {
	if r.deleteCallErr != nil {
		return r.deleteCallErr
	}
	return r.Repository.DeleteCall(ctx, callID)
}

func newServiceFixture(t *testing.T, writerError error) *serviceFixture {
	t.Helper()
	directory := t.TempDir()
	database, err := platformdb.Open(context.Background(), platformdb.Config{
		TargetPath: filepath.Join(directory, "modemdeck.db"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = database.Close() })
	repository, err := store.New(database)
	if err != nil {
		t.Fatal(err)
	}
	format := callmedia.PCMFormat{
		Encoding:      callmedia.PCMEncodingS16LE,
		SampleRate:    8000,
		Channels:      1,
		FrameDuration: 20 * time.Millisecond,
	}
	endpoint := newRecordingEndpoint(format)
	opener := &recordingEndpointOpener{endpoint: endpoint}
	core, err := callmedia.New(callmedia.Options{
		EndpointOpener: opener,
		CodecFactory:   unusedCodecFactory{},
	})
	if err != nil {
		t.Fatal(err)
	}
	writers := &memoryWriterFactory{
		created:  make(chan *memoryWriter, 8),
		writeErr: writerError,
	}
	reports := make(chan error, 8)
	changes := make(chan struct{}, 16)
	randomBytes := make([]byte, 256)
	for index := range randomBytes {
		randomBytes[index] = byte(index)
	}
	service, err := New(repository, core, Options{
		RootDirectory: filepath.Join(directory, "recordings"),
		CodecFactory:  unusedCodecFactory{},
		Random:        bytes.NewReader(randomBytes),
		Report: func(err error) {
			reports <- err
		},
		OnChange: func() {
			select {
			case changes <- struct{}{}:
			default:
			}
		},
		writerFactory: writers,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), recordingTestTimeout)
		defer cancel()
		if err := service.Close(ctx); err != nil {
			t.Errorf("close recording service: %v", err)
		}
		if err := core.Close(ctx); err != nil {
			t.Errorf("close media core: %v", err)
		}
	})
	return &serviceFixture{
		database:   database,
		repository: repository,
		service:    service,
		core:       core,
		opener:     opener,
		endpoint:   endpoint,
		writers:    writers,
		reports:    reports,
		changes:    changes,
	}
}

func createReadyRecordingFile(
	t *testing.T,
	fixture *serviceFixture,
	callID, segmentID string,
) string {
	t.Helper()
	relative := callID + "/" + segmentID + ".ogg"
	if _, err := fixture.repository.CreateRecordingSegment(
		context.Background(),
		store.RecordingSegment{
			ID:           segmentID,
			CallID:       callID,
			RelativePath: relative,
		},
	); err != nil {
		t.Fatal(err)
	}
	endedAt := time.Date(2026, time.July, 23, 16, 4, 0, 0, time.UTC)
	if err := fixture.repository.CompleteRecordingSegment(
		context.Background(),
		callID,
		segmentID,
		endedAt,
		1000,
		8,
		"",
	); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(fixture.service.files.root, relative)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("OggSdata"), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func (f *serviceFixture) reconcile(ctx context.Context) error {
	calls, err := f.repository.ActiveCalls(ctx)
	if err != nil {
		return err
	}
	return f.publish(ctx, calls)
}

func (f *serviceFixture) publish(ctx context.Context, calls []store.Call) error {
	callIDs := make([]string, 0, len(calls))
	for _, call := range calls {
		callIDs = append(callIDs, call.ID)
	}
	if err := f.core.ReconcileActiveCalls(ctx, callIDs); err != nil {
		return err
	}
	return f.service.ReconcileAuthoritativeCalls(ctx, calls)
}

func countServiceRequests(t *testing.T, database *sql.DB, predicate string) int {
	t.Helper()
	var count int
	if err := database.QueryRowContext(
		context.Background(),
		"SELECT COUNT(*) FROM modemdeck_call_recording_requests WHERE "+predicate,
	).Scan(&count); err != nil {
		t.Fatal(err)
	}
	return count
}

type recordingEndpointOpener struct {
	endpoint *recordingEndpoint
	opens    atomic.Int32
}

func (o *recordingEndpointOpener) Open(
	context.Context,
	callmedia.ActiveCall,
) (callmedia.MediaEndpoint, error) {
	o.opens.Add(1)
	if o.endpoint.closeCalls.Load() > 0 {
		o.endpoint = newRecordingEndpoint(o.endpoint.format)
	}
	return o.endpoint, nil
}

type recordingEndpoint struct {
	format  callmedia.PCMFormat
	capture chan []byte
	started chan struct{}
	closed  chan struct{}
	// startGate, when set, holds Start until it is closed or the endpoint's
	// context ends, like a slow Agent START.
	startGate chan struct{}

	startOnce  sync.Once
	closeOnce  sync.Once
	startCalls atomic.Int32
	closeCalls atomic.Int32
}

func newRecordingEndpoint(format callmedia.PCMFormat) *recordingEndpoint {
	return &recordingEndpoint{
		format:  format,
		capture: make(chan []byte, 8),
		started: make(chan struct{}),
		closed:  make(chan struct{}),
	}
}

func (e *recordingEndpoint) Format() callmedia.PCMFormat {
	return e.format
}

func (e *recordingEndpoint) Start(ctx context.Context) error {
	e.startCalls.Add(1)
	if e.startGate != nil {
		select {
		case <-e.startGate:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	e.startOnce.Do(func() { close(e.started) })
	return nil
}

func (e *recordingEndpoint) ReadPCM(ctx context.Context, destination []byte) error {
	select {
	case <-e.started:
	case <-ctx.Done():
		return ctx.Err()
	case <-e.closed:
		return io.EOF
	}
	select {
	case frame := <-e.capture:
		copy(destination, frame)
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-e.closed:
		return io.EOF
	}
}

func (e *recordingEndpoint) WritePCM(context.Context, []byte) error {
	return nil
}

func (e *recordingEndpoint) Close() error {
	e.closeCalls.Add(1)
	e.closeOnce.Do(func() { close(e.closed) })
	return nil
}

type unusedCodecFactory struct{}

func (unusedCodecFactory) New(callmedia.PCMFormat) (callmedia.OpusCodec, error) {
	return nil, errors.New("unused test codec")
}

type memoryWriterFactory struct {
	mu       sync.Mutex
	writers  []*memoryWriter
	created  chan *memoryWriter
	writeErr error
}

func (f *memoryWriterFactory) New(
	_ *fileStore,
	callID, segmentID string,
	_ callmedia.PCMFormat,
	_ callmedia.OpusCodecFactory,
) (segmentWriter, string, error) {
	writer := &memoryWriter{
		writes:   make(chan struct{}, 8),
		writeErr: f.writeErr,
	}
	f.mu.Lock()
	f.writers = append(f.writers, writer)
	f.mu.Unlock()
	f.created <- writer
	return writer, callID + "/" + segmentID + ".ogg", nil
}

func (f *memoryWriterFactory) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.writers)
}

type memoryWriter struct {
	mu       sync.Mutex
	frames   int64
	finished bool
	writes   chan struct{}
	writeErr error
}

func (w *memoryWriter) Write(callmedia.DuplexFrame) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.finished {
		return ErrClosed
	}
	if w.writeErr != nil {
		return w.writeErr
	}
	w.frames++
	w.writes <- struct{}{}
	return nil
}

func (w *memoryWriter) Finalize() (time.Duration, int64, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.finished {
		return 0, 0, ErrClosed
	}
	w.finished = true
	if w.frames == 0 {
		return 0, 0, ErrNoAudio
	}
	return time.Duration(w.frames) * 20 * time.Millisecond, 128, nil
}

func (w *memoryWriter) Abort() error {
	w.mu.Lock()
	w.finished = true
	w.mu.Unlock()
	return nil
}

func receiveWriter(t *testing.T, writers <-chan *memoryWriter) *memoryWriter {
	t.Helper()
	select {
	case writer := <-writers:
		return writer
	case <-time.After(recordingTestTimeout):
		t.Fatal("timed out waiting for recording writer")
		return nil
	}
}

func receiveRecordingChange(t *testing.T, changes <-chan struct{}) {
	t.Helper()
	select {
	case <-changes:
	case <-time.After(recordingTestTimeout):
		t.Fatal("timed out waiting for recording change notification")
	}
}

// recordingStarting reports whether a call recording state is either waiting
// for its worker to start the endpoint or already recording.
func recordingStarting(status string) bool {
	return status == store.RecordingStatePending || status == store.RecordingStateRecording
}

func waitForRecordingStatus(
	t *testing.T,
	fixture *serviceFixture,
	callID, status string,
) {
	t.Helper()
	eventuallyRecording(t, func() bool {
		state, err := fixture.repository.CallRecordingState(context.Background(), callID)
		return err == nil && state.Status == status
	})
}

func eventuallyRecording(t *testing.T, condition func() bool) {
	t.Helper()
	deadline := time.Now().Add(recordingTestTimeout)
	for time.Now().Before(deadline) {
		if condition() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("recording condition was not satisfied before timeout")
}

func applyServiceTestCall(
	t *testing.T,
	repository *store.Store,
	callID, requestID, direction string,
	mediaAvailable bool,
) {
	applyServiceTestCallPhase(
		t,
		repository,
		callID,
		requestID,
		direction,
		"active",
		mediaAvailable,
	)
}

func applyServiceTestCallPhase(
	t *testing.T,
	repository *store.Store,
	callID, requestID, direction, phase string,
	mediaAvailable bool,
) {
	t.Helper()
	observed := time.Date(2026, time.July, 23, 16, 0, 0, 0, time.UTC)
	callRevision := int64(1)
	if phase == "active" {
		observed = observed.Add(time.Second)
		callRevision = 2
	}
	line := store.HardwareLine{
		ID:                  "line-service-recording",
		Model:               "Fixture modem",
		EquipmentIdentifier: "990000000000088",
		State:               "connected",
		ICCID:               "8901000000000000088",
		IMSI:                "440500000000088",
	}
	audioPort := ""
	if mediaAvailable {
		audioPort = "hw:8,0"
	}
	if err := repository.ApplyHardwareSnapshot(context.Background(), store.HardwareSnapshot{
		BootEpoch:  "boot-service-recording",
		Revision:   "snapshot-" + callID + "-" + phase,
		ObservedAt: observed,
		Lines:      []store.HardwareLine{line},
		Calls: []store.HardwareCall{{
			AppID:           callID,
			RequestID:       requestID,
			LineID:          line.ID,
			EndpointCallID:  "endpoint-" + callID,
			Number:          "+818000000088",
			Direction:       direction,
			Phase:           phase,
			AudioPort:       audioPort,
			AudioEncoding:   "pcm",
			AudioResolution: "s16le",
			AudioRate:       8000,
			MediaAvailable:  mediaAvailable,
			Revision:        callRevision,
			ObservedAt:      observed,
		}},
	}); err != nil {
		t.Fatalf("ApplyHardwareSnapshot() error = %v", err)
	}
}
