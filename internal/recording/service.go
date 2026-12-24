package recording

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/human-agent65535/modemdeck/internal/callmedia"
	"github.com/human-agent65535/modemdeck/internal/callphase"
	"github.com/human-agent65535/modemdeck/internal/store"
)

const (
	workerFinishTimeout = 10 * time.Second
	randomIDBytes       = 16
	pendingRequestTTL   = 24 * time.Hour
	requestCleanupEvery = time.Hour
	requestCleanupBatch = 256
)

type Service struct {
	repository Repository
	media      Media
	files      *fileStore
	codecs     callmedia.OpusCodecFactory
	writers    segmentWriterFactory
	statFile   func(*os.File) (os.FileInfo, error)
	durationOf func(io.Reader) (time.Duration, error)
	now        func() time.Time
	random     io.Reader
	report     func(error)
	onChange   func()

	ctx    context.Context
	cancel context.CancelFunc

	reconcileMu sync.Mutex
	cleanupMu   sync.Mutex
	nextCleanup time.Time
	mu          sync.Mutex
	closed      bool
	workers     map[string]*recordingWorker
	knownCalls  map[string]struct{}
}

type recordingWorker struct {
	callID       string
	segmentID    string
	relativePath string
	generation   int64
	cancel       context.CancelFunc
	done         chan struct{}
	result       error
}

func New(repository Repository, media Media, options Options) (*Service, error) {
	if repository == nil || media == nil {
		return nil, ErrInvalidArgument
	}
	files, err := newFileStore(options.RootDirectory)
	if err != nil {
		return nil, err
	}
	codecs := options.CodecFactory
	if codecs == nil {
		codecs, err = callmedia.NewProductionOpusFactory()
		if err != nil {
			_ = files.close()
			return nil, fmt.Errorf("create recording codec factory: %w", errors.Join(ErrCodec, err))
		}
	}
	writers := options.writerFactory
	if writers == nil {
		writers = productionWriterFactory{}
	}
	now := options.Now
	if now == nil {
		now = time.Now
	}
	randomSource := options.Random
	if randomSource == nil {
		randomSource = rand.Reader
	}
	ctx, cancel := context.WithCancel(context.Background())
	return &Service{
		repository: repository,
		media:      media,
		files:      files,
		codecs:     codecs,
		writers:    writers,
		statFile:   (*os.File).Stat,
		durationOf: oggOpusDuration,
		now:        now,
		random:     randomSource,
		report:     options.Report,
		onChange:   options.OnChange,
		ctx:        ctx,
		cancel:     cancel,
		workers:    make(map[string]*recordingWorker),
		knownCalls: make(map[string]struct{}),
	}, nil
}

func (s *Service) Settings(ctx context.Context) (store.RecordingSettings, error) {
	if s == nil {
		return store.RecordingSettings{}, ErrClosed
	}
	settings, err := s.repository.RecordingSettings(normalizeContext(ctx))
	return settings, translateStoreError(err)
}

func (s *Service) UpdateSettings(
	ctx context.Context,
	defaultEnabled bool,
	revision int64,
) (store.RecordingSettings, error) {
	if s == nil || revision <= 0 {
		return store.RecordingSettings{}, ErrInvalidArgument
	}
	settings, err := s.repository.UpdateRecordingSettings(
		normalizeContext(ctx),
		defaultEnabled,
		revision,
	)
	if err != nil {
		return settings, translateStoreError(err)
	}
	s.notifyChanged()
	return settings, nil
}

func (s *Service) PrepareOutgoing(
	ctx context.Context,
	requestID string,
	enabled bool,
) (string, error) {
	if s == nil {
		return "", ErrClosed
	}
	if requestID == "" {
		var err error
		requestID, err = s.randomID("recording_request")
		if err != nil {
			return "", err
		}
	}
	if err := s.repository.PrepareCallRecordingRequest(
		normalizeContext(ctx),
		requestID,
		enabled,
	); err != nil {
		return "", translateStoreError(err)
	}
	return requestID, nil
}

func (s *Service) CallRecordings(ctx context.Context, callID string) (CallRecordings, error) {
	if s == nil || !validOpaqueID(callID) {
		return CallRecordings{}, ErrInvalidArgument
	}
	state, err := s.repository.CallRecordingState(normalizeContext(ctx), callID)
	if errors.Is(err, store.ErrRecordingNotFound) {
		if _, callErr := s.repository.CallByID(normalizeContext(ctx), callID); callErr != nil {
			return CallRecordings{}, translateStoreError(callErr)
		}
		state = store.CallRecordingState{
			CallID:     callID,
			Preference: store.RecordingPreferenceDefault,
			Status:     store.RecordingStateOff,
		}
	} else if err != nil {
		return CallRecordings{}, translateStoreError(err)
	}
	segments, err := s.repository.RecordingSegments(normalizeContext(ctx), callID)
	if err != nil {
		return CallRecordings{}, translateStoreError(err)
	}
	return CallRecordings{State: state, Segments: segments}, nil
}

func (s *Service) SetEnabled(
	ctx context.Context,
	callID string,
	enabled bool,
) (store.CallRecordingState, error) {
	if s == nil || !validOpaqueID(callID) {
		return store.CallRecordingState{}, ErrInvalidArgument
	}
	s.reconcileMu.Lock()
	defer s.reconcileMu.Unlock()

	call, err := s.repository.CallByID(normalizeContext(ctx), callID)
	if err != nil {
		return store.CallRecordingState{}, translateStoreError(err)
	}
	if call.EndedAt != "" {
		return store.CallRecordingState{}, ErrCallNotActive
	}
	// The choice can be made for any live call; recording itself starts only
	// once the call is active.
	if !callphase.Live(call.Phase) {
		return store.CallRecordingState{}, ErrCallNotActive
	}
	s.mu.Lock()
	s.knownCalls[call.ID] = struct{}{}
	s.mu.Unlock()
	state, err := s.repository.SetCallRecordingEnabled(normalizeContext(ctx), callID, enabled)
	if err != nil {
		return store.CallRecordingState{}, translateStoreError(err)
	}
	s.notifyChanged()
	if call.Phase != callphase.Active {
		stopErr := s.stopWorker(normalizeContext(ctx), callID)
		authoritative, stateErr := s.repository.CallRecordingState(
			normalizeContext(ctx),
			callID,
		)
		return authoritative, errors.Join(stopErr, translateStoreError(stateErr))
	}
	if !enabled {
		stopErr := s.stopWorker(normalizeContext(ctx), callID)
		authoritative, stateErr := s.repository.CallRecordingState(
			normalizeContext(ctx),
			callID,
		)
		return authoritative, errors.Join(stopErr, translateStoreError(stateErr))
	}
	target := store.RecordingTarget{
		CallID:         call.ID,
		Phase:          call.Phase,
		MediaAvailable: call.MediaAvailable,
		State:          state,
	}
	if state.Status != store.RecordingStatePending {
		return state, nil
	}
	if !call.MediaAvailable {
		return state, nil
	}
	startErr := s.startTarget(target)
	authoritative, stateErr := s.repository.CallRecordingState(normalizeContext(ctx), callID)
	if stateErr != nil {
		return state, translateStoreError(stateErr)
	}
	return authoritative, startErr
}

func (s *Service) Download(
	ctx context.Context,
	callID, segmentID string,
) (Download, error) {
	if s == nil || !validOpaqueID(callID) || !validOpaqueID(segmentID) {
		return Download{}, ErrInvalidArgument
	}
	segment, err := s.repository.RecordingSegment(normalizeContext(ctx), callID, segmentID)
	if err != nil {
		return Download{}, translateStoreError(err)
	}
	if segment.Status != store.RecordingSegmentReady || segment.RelativePath == "" {
		return Download{}, errors.Join(ErrConflict, ErrNotReady)
	}
	file, err := s.files.open(segment.RelativePath)
	if err != nil {
		return Download{}, err
	}
	return Download{Segment: segment, File: file}, nil
}

func (s *Service) DeleteRecording(
	ctx context.Context,
	callID, segmentID string,
) error {
	if s == nil || !validOpaqueID(callID) || !validOpaqueID(segmentID) {
		return ErrInvalidArgument
	}
	s.reconcileMu.Lock()
	defer s.reconcileMu.Unlock()
	ctx = normalizeContext(ctx)

	segment, err := s.repository.RecordingSegment(ctx, callID, segmentID)
	if err != nil {
		return translateStoreError(err)
	}
	if segment.Status == store.RecordingSegmentPending ||
		segment.Status == store.RecordingSegmentRecording {
		return ErrConflict
	}
	if err := s.repository.DeleteRecordingSegment(ctx, callID, segmentID); err != nil {
		return translateStoreError(err)
	}
	if segment.RelativePath != "" {
		if err := s.files.remove(segment.RelativePath); err != nil {
			s.reportWorkerError(fmt.Errorf(
				"clean deleted recording %s segment %s: %w",
				callID,
				segmentID,
				err,
			))
		}
	}
	s.notifyChanged()
	return nil
}

func (s *Service) DeleteCall(ctx context.Context, callID string) error {
	if s == nil || !validOpaqueID(callID) {
		return ErrInvalidArgument
	}
	s.reconcileMu.Lock()
	defer s.reconcileMu.Unlock()
	ctx = normalizeContext(ctx)

	call, err := s.repository.CallByID(ctx, callID)
	if err != nil {
		return translateStoreError(err)
	}
	if (call.Phase != "ended" && call.Phase != "failed") && call.EndedAt == "" {
		return ErrConflict
	}
	if err := s.stopWorker(ctx, callID); err != nil {
		return err
	}
	segments, err := s.repository.RecordingSegments(ctx, callID)
	if err != nil {
		return translateStoreError(err)
	}
	for _, segment := range segments {
		if segment.Status == store.RecordingSegmentPending ||
			segment.Status == store.RecordingSegmentRecording {
			return ErrConflict
		}
	}
	if err := s.repository.DeleteCall(ctx, callID); err != nil {
		return translateStoreError(err)
	}
	for _, segment := range segments {
		if segment.RelativePath == "" {
			continue
		}
		if err := s.files.remove(segment.RelativePath); err != nil {
			s.reportWorkerError(fmt.Errorf(
				"clean deleted call %s recording %s: %w",
				callID,
				segment.ID,
				err,
			))
		}
	}
	s.mu.Lock()
	delete(s.knownCalls, callID)
	s.mu.Unlock()
	s.notifyChanged()
	return nil
}

func (s *Service) Recover(ctx context.Context) error {
	if s == nil {
		return ErrClosed
	}
	ctx = normalizeContext(ctx)
	entries, err := s.files.recoveryEntries()
	if err != nil {
		return err
	}
	deferred := make(map[string]struct{})
	handleFailure := func(callID, segmentID string, err error) error {
		if !errors.Is(err, errDeferredSegmentRead) {
			return err
		}
		target := "call " + callID
		if segmentID != "" {
			if _, exists := deferred[segmentID]; exists {
				return nil
			}
			deferred[segmentID] = struct{}{}
			target += " segment " + segmentID
		}
		s.reportWorkerError(fmt.Errorf("defer recording recovery for %s: %w", target, err))
		return nil
	}
	// Protect segments with scan failures before attempting to recover or remove any published files.
	for _, entry := range entries {
		if entry.err == nil {
			continue
		}
		if err := s.deferUnreadableEntry(ctx, entry, handleFailure); err != nil {
			return err
		}
	}
	for _, entry := range entries {
		if entry.err != nil {
			continue
		}
		segmentID := strings.TrimSuffix(entry.name, ".ogg")
		associatedID, recoverErr := s.recoverPublishedFile(ctx, entry.callID, segmentID, entry.name, deferred)
		if err := handleFailure(entry.callID, associatedID, recoverErr); err != nil {
			return err
		}
	}
	interrupted, err := s.repository.InterruptedRecordingSegments(ctx, slices.Collect(maps.Keys(deferred))...)
	if err != nil {
		return translateStoreError(err)
	}
	interruptedCount := 0
	for _, segment := range interrupted {
		removeErr := s.files.remove(segment.RelativePath)
		if err := handleFailure(segment.CallID, segment.ID, removeErr); err != nil {
			return err
		}
		if removeErr == nil {
			interruptedCount++
		}
	}
	if err := s.repository.FailInterruptedRecordingSegments(ctx, slices.Collect(maps.Keys(deferred))...); err != nil {
		return translateStoreError(err)
	}
	if interruptedCount > 0 {
		s.notifyChanged()
	}
	return s.cleanupExpiredRequests(ctx, true)
}

func (s *Service) deferUnreadableEntry(
	ctx context.Context,
	entry recoveryEntry,
	handleFailure func(callID, segmentID string, err error) error,
) error {
	if entry.name == "" {
		if validOpaqueID(entry.callID) {
			segments, err := s.repository.RecordingSegments(ctx, entry.callID)
			if err != nil {
				return translateStoreError(err)
			}
			if len(segments) > 0 {
				for _, segment := range segments {
					if err := handleFailure(entry.callID, segment.ID, entry.err); err != nil {
						return err
					}
				}
				return nil
			}
		}
		return handleFailure(entry.callID, "", entry.err)
	}
	var segmentID string
	switch {
	case validReadyRecordingName(entry.name):
		segmentID = strings.TrimSuffix(entry.name, ".ogg")
	case validPartialRecordingName(entry.name):
		segmentID = strings.TrimSuffix(strings.TrimPrefix(entry.name, "."), ".ogg.part")
	}
	entryErr := fmt.Errorf("entry %q: %w", entry.name, entry.err)
	if segmentID != "" {
		_, err := s.repository.RecordingSegment(ctx, entry.callID, segmentID)
		if err == nil {
			return handleFailure(entry.callID, segmentID, entryErr)
		}
		if !errors.Is(err, store.ErrRecordingNotFound) {
			return translateStoreError(err)
		}
	}
	return handleFailure(entry.callID, "", entryErr)
}

func (s *Service) recoverPublishedFile(
	ctx context.Context,
	callID, segmentID, name string,
	deferred map[string]struct{},
) (string, error) {
	relativePath := callID + "/" + name
	segment, err := s.repository.RecordingSegment(ctx, callID, segmentID)
	if err != nil && !errors.Is(err, store.ErrRecordingNotFound) {
		return "", translateStoreError(err)
	}
	if err == nil && segment.RelativePath == relativePath {
		if _, skip := deferred[segment.ID]; skip || segment.Status == store.RecordingSegmentReady {
			return segment.ID, nil
		}
		adopted, err := s.completePublishedSegment(ctx, segment)
		if err != nil {
			return segment.ID, err
		}
		if adopted {
			s.notifyChanged()
			return segment.ID, nil
		}
		return segment.ID, s.files.remove(relativePath)
	}
	if err := s.files.remove(relativePath); err != nil {
		return "", fmt.Errorf("entry %q: %w", name, err)
	}
	return "", nil
}

// completePublishedSegment completes a segment whose file was published but
// whose completion was never recorded: the process stopped, or the database
// write failed, after Finalize. Duration and size come from the file. A failed
// segment keeps its failure code; an interrupted one is marked interrupted. A
// file that is not a complete Ogg Opus stream is not adopted.
func (s *Service) completePublishedSegment(
	ctx context.Context,
	segment store.RecordingSegment,
) (bool, error) {
	file, err := s.files.open(segment.RelativePath)
	if err != nil {
		return false, fmt.Errorf("open published recording: %w: %w", errDeferredSegmentRead, err)
	}
	defer file.Close()
	info, err := s.statFile(file)
	if err != nil {
		return false, fmt.Errorf("stat published recording: %w: %w", errDeferredSegmentRead, err)
	}
	duration, err := s.durationOf(file)
	if errors.Is(err, errInvalidPublishedOgg) {
		s.reportWorkerError(fmt.Errorf(
			"discard invalid recording %s segment %s: %w",
			segment.CallID,
			segment.ID,
			err,
		))
		return false, nil
	}
	if err != nil {
		return false, err
	}
	failureCode := "interrupted"
	if segment.Status == store.RecordingSegmentFailed && segment.FailureCode != "" {
		failureCode = segment.FailureCode
	}
	if err := s.repository.CompleteRecordingSegment(
		ctx,
		segment.CallID,
		segment.ID,
		info.ModTime().UTC(),
		duration.Milliseconds(),
		info.Size(),
		failureCode,
	); err != nil {
		return false, translateStoreError(err)
	}
	return true, nil
}

func (s *Service) ReconcileAuthoritativeCalls(
	ctx context.Context,
	calls []store.Call,
) error {
	if s == nil {
		return ErrClosed
	}
	s.reconcileMu.Lock()
	defer s.reconcileMu.Unlock()
	ctx = normalizeContext(ctx)
	result := s.cleanupExpiredRequests(ctx, false)
	active := make(map[string]struct{}, len(calls))
	for _, call := range calls {
		active[call.ID] = struct{}{}
		s.mu.Lock()
		s.knownCalls[call.ID] = struct{}{}
		s.mu.Unlock()
		state, stateErr := s.repository.EnsureCallRecordingState(ctx, call.ID)
		if stateErr != nil {
			result = errors.Join(result, translateStoreError(stateErr))
			continue
		}
		target := store.RecordingTarget{
			CallID:         call.ID,
			Phase:          call.Phase,
			MediaAvailable: call.MediaAvailable,
			State:          state,
		}
		if call.Phase == callphase.Active && state.Enabled && call.MediaAvailable {
			switch state.Status {
			case store.RecordingStatePending, store.RecordingStateReady:
				if startErr := s.startTarget(target); startErr != nil {
					result = errors.Join(result, startErr)
				}
			}
			continue
		}
		if stopErr := s.stopWorker(ctx, call.ID); stopErr != nil {
			result = errors.Join(result, stopErr)
		}
	}
	s.mu.Lock()
	knownIDs := make([]string, 0, len(s.knownCalls))
	for callID := range s.knownCalls {
		knownIDs = append(knownIDs, callID)
	}
	s.mu.Unlock()
	for _, callID := range knownIDs {
		if _, exists := active[callID]; exists {
			continue
		}
		if stopErr := s.stopWorker(ctx, callID); stopErr != nil {
			result = errors.Join(result, stopErr)
		}
		if finalizeErr := s.repository.FinalizePendingCallRecording(
			ctx,
			callID,
			"call_ended_before_recording",
		); finalizeErr != nil {
			result = errors.Join(result, translateStoreError(finalizeErr))
		} else {
			s.notifyChanged()
		}
		s.mu.Lock()
		delete(s.knownCalls, callID)
		s.mu.Unlock()
	}
	return result
}

func (s *Service) cleanupExpiredRequests(ctx context.Context, force bool) error {
	s.cleanupMu.Lock()
	defer s.cleanupMu.Unlock()

	now := s.now().UTC()
	if !force && !s.nextCleanup.IsZero() && now.Before(s.nextCleanup) {
		return nil
	}
	deleted, err := s.repository.DeleteExpiredCallRecordingRequests(
		ctx,
		now.Add(-pendingRequestTTL),
		requestCleanupBatch,
	)
	if err != nil {
		s.nextCleanup = now.Add(requestCleanupEvery)
		return translateStoreError(err)
	}
	if deleted == requestCleanupBatch {
		s.nextCleanup = now
	} else {
		s.nextCleanup = now.Add(requestCleanupEvery)
	}
	return nil
}

func (s *Service) FinalizeCall(ctx context.Context, callID string) error {
	if s == nil || !validOpaqueID(callID) {
		return ErrInvalidArgument
	}
	s.reconcileMu.Lock()
	defer s.reconcileMu.Unlock()
	ctx = normalizeContext(ctx)
	err := errors.Join(
		s.stopWorker(ctx, callID),
		translateStoreError(s.repository.FinalizePendingCallRecording(
			ctx,
			callID,
			"call_ended_before_recording",
		)),
	)
	if err == nil {
		s.notifyChanged()
	}
	return err
}

func (s *Service) Close(ctx context.Context) error {
	if s == nil {
		return nil
	}
	ctx = normalizeContext(ctx)
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.closed = true
	workers := make([]*recordingWorker, 0, len(s.workers))
	for _, worker := range s.workers {
		workers = append(workers, worker)
		worker.cancel()
	}
	s.mu.Unlock()
	var result error
	for _, worker := range workers {
		select {
		case <-worker.done:
		case <-ctx.Done():
			result = errors.Join(result, ErrClosed)
		}
	}
	s.cancel()
	if err := s.files.close(); err != nil {
		result = errors.Join(result, err)
	}
	return result
}

// startTarget records the intent to record one segment and returns at once.
// Opening and starting the hardware endpoint can take seconds, so it runs on
// the segment's own worker goroutine instead of under reconcileMu.
func (s *Service) startTarget(target store.RecordingTarget) error {
	if !target.MediaAvailable {
		return ErrMediaUnavailable
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return ErrClosed
	}
	if _, exists := s.workers[target.CallID]; exists {
		s.mu.Unlock()
		return nil
	}
	s.mu.Unlock()

	segmentID, err := s.randomID("recording")
	if err != nil {
		return err
	}
	relativePath := target.CallID + "/" + segmentID + ".ogg"
	segment, err := s.repository.CreateRecordingSegment(s.ctx, store.RecordingSegment{
		ID:           segmentID,
		CallID:       target.CallID,
		RelativePath: relativePath,
	})
	if err != nil {
		return translateStoreError(err)
	}
	workerContext, cancel := context.WithCancel(s.ctx)
	worker := &recordingWorker{
		callID:       target.CallID,
		segmentID:    segment.ID,
		relativePath: relativePath,
		generation:   target.State.Generation,
		cancel:       cancel,
		done:         make(chan struct{}),
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		cancel()
		return s.failSegment(worker, "service_closed", ErrClosed)
	}
	s.workers[target.CallID] = worker
	s.mu.Unlock()
	go s.runWorker(workerContext, worker)
	return nil
}

func (s *Service) runWorker(ctx context.Context, worker *recordingWorker) {
	defer close(worker.done)
	runErr := s.recordSegment(ctx, worker)
	worker.result = runErr
	s.mu.Lock()
	if s.workers[worker.callID] == worker {
		delete(s.workers, worker.callID)
	}
	s.mu.Unlock()
	if runErr != nil {
		s.reportWorkerError(fmt.Errorf(
			"record call %s segment %s: %w",
			worker.callID,
			worker.segmentID,
			runErr,
		))
	}
}

func (s *Service) recordSegment(ctx context.Context, worker *recordingWorker) error {
	subscription, writer, code, err := s.startSegment(ctx, worker)
	if err != nil {
		return s.failSegment(worker, code, err)
	}
	s.notifyChanged()
	defer subscription.Close()
	var runErr error
	for {
		frame, err := subscription.Next(ctx)
		if err != nil {
			if errors.Is(err, context.Canceled) || errors.Is(err, io.EOF) {
				break
			}
			runErr = translateMediaError(err)
			break
		}
		if err := writer.Write(frame); err != nil {
			runErr = err
			break
		}
	}
	// A mid-call media or storage error keeps the audio written so far: the
	// segment is completed with the error as its failure code. Without any
	// usable audio it fails as before.
	failureCode := ""
	if runErr != nil {
		failureCode = recordingFailureCode(runErr)
	}
	duration, size, err := writer.Finalize()
	if err != nil {
		if runErr != nil {
			return s.failSegment(worker, failureCode, errors.Join(runErr, err))
		}
		return s.failSegment(worker, recordingFailureCode(err), err)
	}
	finishContext, cancel := context.WithTimeout(context.Background(), workerFinishTimeout)
	defer cancel()
	if err := s.repository.CompleteRecordingSegment(
		finishContext,
		worker.callID,
		worker.segmentID,
		s.now().UTC(),
		duration.Milliseconds(),
		size,
		failureCode,
	); err != nil {
		// The file stays published; Recover completes the segment from it.
		code := failureCode
		if code == "" {
			code = "database_write"
		}
		return s.failSegment(worker, code, errors.Join(runErr, translateStoreError(err)))
	}
	s.notifyChanged()
	return runErr
}

// startSegment opens and starts the call's media endpoint for one segment. A
// cancellation while starting, of the worker or of the call's media hub,
// means the call ended, recording was disabled, or the service closed before
// any audio was recorded.
func (s *Service) startSegment(
	ctx context.Context,
	worker *recordingWorker,
) (*callmedia.DuplexSubscription, segmentWriter, string, error) {
	startFailure := func(code string, cause error) (
		*callmedia.DuplexSubscription,
		segmentWriter,
		string,
		error,
	) {
		if ctx.Err() != nil || errors.Is(cause, callmedia.ErrCanceled) {
			s.mu.Lock()
			closed := s.closed
			s.mu.Unlock()
			if closed {
				cause = ErrClosed
			} else {
				cause = ErrNoAudio
			}
			code = recordingFailureCode(cause)
		}
		return nil, nil, code, cause
	}
	subscription, err := s.media.SubscribeDuplex(ctx, callmedia.ActiveCall{
		ID:    worker.callID,
		State: callmedia.CallStateActive,
	})
	if err != nil {
		translated := translateMediaError(err)
		return startFailure(recordingFailureCode(translated), translated)
	}
	writer, writerPath, err := s.writers.New(
		s.files,
		worker.callID,
		worker.segmentID,
		subscription.Format(),
		s.codecs,
	)
	if err != nil {
		_ = subscription.Close()
		return startFailure(recordingFailureCode(err), err)
	}
	if writerPath != worker.relativePath {
		_ = writer.Abort()
		_ = subscription.Close()
		return startFailure("storage_io", ErrStorage)
	}
	if err := subscription.Start(ctx); err != nil {
		_ = writer.Abort()
		_ = subscription.Close()
		translated := translateMediaError(err)
		return startFailure(recordingFailureCode(translated), translated)
	}
	if err := s.repository.MarkRecordingSegmentStarted(
		ctx,
		worker.callID,
		worker.segmentID,
		s.now().UTC(),
	); err != nil {
		_ = writer.Abort()
		_ = subscription.Close()
		return startFailure("database_write", translateStoreError(err))
	}
	return subscription, writer, "", nil
}

func (s *Service) failSegment(worker *recordingWorker, code string, cause error) error {
	failContext, cancel := context.WithTimeout(context.Background(), workerFinishTimeout)
	defer cancel()
	failErr := s.repository.FailRecordingSegment(
		failContext,
		worker.callID,
		worker.segmentID,
		code,
		s.now().UTC(),
	)
	if failErr == nil {
		s.notifyChanged()
	}
	return errors.Join(cause, translateStoreError(failErr))
}

func (s *Service) stopWorker(ctx context.Context, callID string) error {
	s.mu.Lock()
	worker := s.workers[callID]
	if worker != nil {
		worker.cancel()
	}
	s.mu.Unlock()
	if worker == nil {
		return nil
	}
	select {
	case <-worker.done:
		return worker.result
	case <-normalizeContext(ctx).Done():
		return ErrClosed
	}
}

func (s *Service) reportWorkerError(err error) {
	if err == nil {
		return
	}
	if s.report != nil {
		s.report(err)
	}
}

func (s *Service) notifyChanged() {
	if s.onChange != nil {
		s.onChange()
	}
}

func (s *Service) randomID(prefix string) (string, error) {
	buffer := make([]byte, randomIDBytes)
	if _, err := io.ReadFull(s.random, buffer); err != nil {
		return "", fmt.Errorf("generate recording identifier: %w", ErrStorage)
	}
	return prefix + "_" + hex.EncodeToString(buffer), nil
}

func translateStoreError(err error) error {
	switch {
	case err == nil:
		return nil
	case errors.Is(err, store.ErrCallNotFound),
		errors.Is(err, store.ErrRecordingNotFound):
		return ErrNotFound
	case errors.Is(err, store.ErrCallActive),
		errors.Is(err, store.ErrRecordingInProgress):
		return ErrConflict
	case errors.Is(err, store.ErrRecordingRevisionConflict),
		errors.Is(err, store.ErrRecordingRequestConflict):
		if errors.Is(err, store.ErrRecordingRevisionConflict) {
			return errors.Join(ErrConflict, ErrRevisionConflict)
		}
		return errors.Join(ErrConflict, ErrRequestConflict)
	case errors.Is(err, store.ErrRecordingValidation):
		return ErrInvalidArgument
	default:
		return err
	}
}

func translateMediaError(err error) error {
	switch {
	case err == nil:
		return nil
	case errors.Is(err, callmedia.ErrBackpressure):
		return ErrBackpressure
	case errors.Is(err, callmedia.ErrEndpointUnavailable),
		errors.Is(err, callmedia.ErrEndpointIO),
		errors.Is(err, callmedia.ErrCallNotActive):
		return ErrMediaUnavailable
	case errors.Is(err, callmedia.ErrCodec),
		errors.Is(err, callmedia.ErrUnsupported):
		return ErrCodec
	default:
		return err
	}
}

func recordingFailureCode(err error) string {
	switch {
	case errors.Is(err, ErrMediaUnavailable):
		return "media_unavailable"
	case errors.Is(err, ErrBackpressure):
		return "backpressure"
	case errors.Is(err, ErrCodec):
		return "codec_failure"
	case errors.Is(err, ErrNoAudio):
		return "no_audio"
	case errors.Is(err, ErrStorage):
		return "storage_io"
	case errors.Is(err, ErrClosed):
		return "service_closed"
	default:
		return "recording_failed"
	}
}

func normalizeContext(ctx context.Context) context.Context {
	if ctx == nil {
		return context.Background()
	}
	return ctx
}
