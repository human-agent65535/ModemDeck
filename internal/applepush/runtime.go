package applepush

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/human-agent65535/modemdeck/internal/callevents"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/store"
)

const (
	defaultDeliveryTimeout  = 12 * time.Second
	defaultRetryDelay       = 250 * time.Millisecond
	defaultSweepInterval    = 30 * time.Second
	minimumAttemptGap       = 100 * time.Millisecond
	subscriptionRetryDelay  = 100 * time.Millisecond
	maximumCallEventAge     = 45 * time.Second
	maximumAlertRunes       = 240
	deliveryBatchSize       = 100
	maximumDeliveryAttempts = 5
	maximumTrackedCalls     = 64
	// callFollowWindow is the time a phone gets after its push to start the app
	// and open the call's event stream.
	callFollowWindow = 5 * time.Second
)

var (
	ErrPushTargetUnavailable = errors.New("Apple push target is unavailable")
	ErrPushTopicMismatch     = errors.New("Apple push topic does not match the paired app")
)

type Repository interface {
	PendingApplePushDeliveries(
		context.Context,
		store.IOSPushTokenKind,
		time.Time,
		int,
	) ([]store.ApplePushDelivery, error)
	NextApplePushDeliveryAttempt(
		context.Context,
		store.IOSPushTokenKind,
	) (time.Time, bool, error)
	RequeueSendingApplePushDeliveries(context.Context) error
	ClaimApplePushDelivery(
		context.Context,
		string,
		string,
		store.IOSPushTokenKind,
		string,
	) (bool, error)
	FinishApplePushDelivery(
		context.Context,
		string,
		string,
		store.IOSPushTokenKind,
		string,
		string,
		string,
		time.Time,
	) error
	IOSPushTargetForCredential(
		context.Context,
		string,
		string,
		store.IOSPushTokenKind,
	) (store.IOSPushTarget, bool, error)
	ClearIOSPushToken(
		context.Context,
		string,
		store.IOSPushTokenKind,
		string,
	) error
	MessageUnreadSummaryForUser(context.Context, string) (store.MessageUnreadSummary, error)
	EnqueueAppleBadgeSync(context.Context, string) error
}

type TestCallResult struct {
	ID         string
	AcceptedAt time.Time
}

type Sender interface {
	BundleID() string
	Send(context.Context, Notification) error
}

type Options struct {
	Logger          *slog.Logger
	Now             func() time.Time
	DeliveryTimeout time.Duration
	RetryDelay      time.Duration
	SweepInterval   time.Duration
}

type Runtime struct {
	repository      Repository
	sender          Sender
	messages        messageevents.Source
	calls           callevents.Source
	logger          *slog.Logger
	now             func() time.Time
	deliveryTimeout time.Duration
	retryDelay      time.Duration
	sweepInterval   time.Duration
	alertWake       chan struct{}
	callWake        chan struct{}
	// callPushes counts the call pushes being sent. A phone has to ring while
	// the caller still waits, so none of them waits for another push.
	callPushes sync.WaitGroup

	trackedMu    sync.Mutex
	tracked      map[string]*trackedCall
	trackedOrder []string
}

// trackedCall is what the runtime knows about one of the latest calls.
type trackedCall struct {
	// rang holds, by credential, the devices whose incoming-call push APNs
	// accepted callFollowWindow ago. The terminal push goes to them, except
	// those in following.
	rang map[string]store.IOSPushTarget
	// following holds the credentials of the devices that opened the call's
	// event stream, and so learn there that it is over, or acted on the call. A
	// terminal push would make them ring again: iOS requires a call to be
	// reported for every push.
	// https://developer.apple.com/documentation/pushkit/responding-to-voip-notifications-from-pushkit
	following map[string]struct{}
	// terminal is set once the call has ended. An incoming-call delivery that
	// is still in the outbox is then cancelled, or, if APNs accepts it after
	// the call ended, followed by the terminal push.
	terminal *callevents.Event
}

func NewRuntime(
	repository Repository,
	sender Sender,
	messages messageevents.Source,
	calls callevents.Source,
	options Options,
) (*Runtime, error) {
	if repository == nil || sender == nil || messages == nil || calls == nil {
		return nil, errors.New("Apple push runtime dependencies are required")
	}
	logger := options.Logger
	if logger == nil {
		logger = slog.Default()
	}
	now := options.Now
	if now == nil {
		now = time.Now
	}
	deliveryTimeout := options.DeliveryTimeout
	if deliveryTimeout <= 0 {
		deliveryTimeout = defaultDeliveryTimeout
	}
	retryDelay := options.RetryDelay
	if retryDelay <= 0 {
		retryDelay = defaultRetryDelay
	}
	sweepInterval := options.SweepInterval
	if sweepInterval <= 0 {
		sweepInterval = defaultSweepInterval
	}
	return &Runtime{
		repository:      repository,
		sender:          sender,
		messages:        messages,
		calls:           calls,
		logger:          logger,
		now:             now,
		deliveryTimeout: deliveryTimeout,
		retryDelay:      retryDelay,
		sweepInterval:   sweepInterval,
		alertWake:       make(chan struct{}, 1),
		callWake:        make(chan struct{}, 1),
		tracked:         make(map[string]*trackedCall),
	}, nil
}

func (runtime *Runtime) Run(ctx context.Context) {
	runtime.run(ctx, nil)
}

func (runtime *Runtime) RunReady(ctx context.Context, ready chan<- struct{}) {
	runtime.run(ctx, ready)
}

func (runtime *Runtime) run(ctx context.Context, ready chan<- struct{}) {
	messageEvents, cancelMessages := runtime.messages.Subscribe()
	callEvents, cancelCalls := runtime.calls.Subscribe()
	if err := runtime.repository.RequeueSendingApplePushDeliveries(ctx); err != nil {
		runtime.logger.Error(
			"Apple push outbox recovery failed",
			"component", "apple_push",
			"error", err,
		)
	}
	runtime.wakeOutbox(runtime.alertWake)
	runtime.wakeOutbox(runtime.callWake)
	if ready != nil {
		close(ready)
	}

	var workers sync.WaitGroup
	workers.Go(func() {
		runtime.consumeMessageEvents(ctx, messageEvents, cancelMessages, runtime.alertWake)
	})
	workers.Go(func() {
		runtime.consumeCallEvents(ctx, callEvents, cancelCalls, runtime.callWake)
	})
	workers.Go(func() {
		runtime.sweepOutbox(ctx, store.IOSPushTokenAPNS, runtime.alertWake)
	})
	workers.Go(func() {
		runtime.sweepOutbox(ctx, store.IOSPushTokenVoIP, runtime.callWake)
	})
	workers.Wait()
	runtime.callPushes.Wait()
}

func (runtime *Runtime) SyncMessageBadge(ctx context.Context, userID string) error {
	if err := runtime.repository.EnqueueAppleBadgeSync(ctx, userID); err != nil {
		return err
	}
	runtime.wakeOutbox(runtime.alertWake)
	return nil
}

func (runtime *Runtime) consumeMessageEvents(
	ctx context.Context,
	events <-chan messageevents.IncomingSMS,
	cancel func(),
	wake chan<- struct{},
) {
	for {
		select {
		case <-ctx.Done():
			cancel()
			return
		case event, open := <-events:
			if open {
				_ = event
				runtime.wakeOutbox(wake)
				continue
			}
		}
		cancel()
		if !runtime.waitToResubscribe(ctx, "message") {
			return
		}
		events, cancel = runtime.messages.Subscribe()
	}
}

func (runtime *Runtime) consumeCallEvents(
	ctx context.Context,
	events <-chan callevents.Event,
	cancel func(),
	wake chan<- struct{},
) {
	for {
		select {
		case <-ctx.Done():
			cancel()
			return
		case event, open := <-events:
			if open {
				if event.Kind == callevents.KindTerminal {
					runtime.deliverTerminalCall(ctx, event)
				}
				runtime.wakeOutbox(wake)
				continue
			}
		}
		cancel()
		if !runtime.waitToResubscribe(ctx, "call") {
			return
		}
		events, cancel = runtime.calls.Subscribe()
	}
}

func (runtime *Runtime) wakeOutbox(wake chan<- struct{}) {
	select {
	case wake <- struct{}{}:
	default:
	}
}

func (runtime *Runtime) sweepOutbox(
	ctx context.Context,
	kind store.IOSPushTokenKind,
	wake <-chan struct{},
) {
	timer := time.NewTimer(runtime.nextSweepDelay(ctx, kind))
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-wake:
			runtime.drainOutbox(ctx, kind)
		case <-timer.C:
			runtime.drainOutbox(ctx, kind)
		}
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		timer.Reset(runtime.nextSweepDelay(ctx, kind))
	}
}

func (runtime *Runtime) nextSweepDelay(
	ctx context.Context,
	kind store.IOSPushTokenKind,
) time.Duration {
	next, found, err := runtime.repository.NextApplePushDeliveryAttempt(ctx, kind)
	if err != nil || !found {
		return runtime.sweepInterval
	}
	delay := next.Sub(runtime.now().UTC())
	if delay <= 0 {
		return minimumAttemptGap
	}
	return min(delay, runtime.sweepInterval)
}

func (runtime *Runtime) waitToResubscribe(ctx context.Context, eventKind string) bool {
	runtime.logger.Warn(
		"Apple push event subscription closed; resubscribing",
		"component", "apple_push",
		"event_kind", eventKind,
	)
	timer := time.NewTimer(subscriptionRetryDelay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}

func (runtime *Runtime) drainOutbox(ctx context.Context, kind store.IOSPushTokenKind) {
	for ctx.Err() == nil {
		deliveries, err := runtime.repository.PendingApplePushDeliveries(
			ctx,
			kind,
			runtime.now().UTC(),
			deliveryBatchSize,
		)
		if err != nil {
			runtime.logger.Warn(
				"Apple push outbox unavailable",
				"component", "apple_push",
				"error", err,
			)
			return
		}
		if len(deliveries) == 0 {
			return
		}
		claimed := 0
		for _, delivery := range deliveries {
			if kind == store.IOSPushTokenVoIP {
				runtime.callPushes.Go(func() {
					if runtime.deliverOutboxEntry(ctx, delivery) {
						// It may have to be sent again.
						runtime.wakeOutbox(runtime.callWake)
					}
				})
				continue
			}
			if runtime.deliverOutboxEntry(ctx, delivery) {
				claimed++
			}
		}
		if len(deliveries) < deliveryBatchSize || claimed == 0 {
			return
		}
	}
}

func (runtime *Runtime) deliverOutboxEntry(
	ctx context.Context,
	delivery store.ApplePushDelivery,
) bool {
	attemptToken := deterministicUUID(
		"apple-push-attempt",
		fmt.Sprintf(
			"%s\x00%s\x00%s\x00%d",
			delivery.EventKey,
			delivery.CredentialID,
			delivery.TokenKind,
			runtime.now().UnixNano(),
		),
	)
	claimed, err := runtime.repository.ClaimApplePushDelivery(
		ctx,
		delivery.EventKey,
		delivery.CredentialID,
		delivery.TokenKind,
		attemptToken,
	)
	if err != nil {
		runtime.logger.Warn(
			"Apple push delivery could not be claimed",
			"component", "apple_push",
			"event_key", delivery.EventKey,
			"credential_id", delivery.CredentialID,
			"error", err,
		)
		return false
	}
	if !claimed {
		return false
	}

	status, errorClass, nextAttempt, deliveryErr := runtime.sendOutboxDelivery(ctx, delivery)
	if status == store.NotificationAccepted &&
		delivery.EventType == store.NotificationIncomingCall {
		target := store.IOSPushTarget{
			CredentialID: delivery.CredentialID,
			UserID:       delivery.UserID,
			Token:        delivery.DeviceToken,
			Environment:  delivery.Environment,
			BundleID:     delivery.BundleID,
		}
		runtime.callPushes.Go(func() { runtime.watchCallTarget(ctx, delivery.ResourceID, target) })
	}
	finishContext, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	finishErr := runtime.repository.FinishApplePushDelivery(
		finishContext,
		delivery.EventKey,
		delivery.CredentialID,
		delivery.TokenKind,
		attemptToken,
		status,
		errorClass,
		nextAttempt,
	)
	cancel()
	if finishErr != nil {
		runtime.logger.Error(
			"Apple push delivery result could not be recorded",
			"component", "apple_push",
			"event_key", delivery.EventKey,
			"credential_id", delivery.CredentialID,
			"error", finishErr,
		)
		return true
	}
	if deliveryErr != nil {
		runtime.logger.Warn(
			"Apple push delivery not confirmed",
			"component", "apple_push",
			"event_key", delivery.EventKey,
			"credential_id", delivery.CredentialID,
			"status", status,
			"error_class", errorClass,
			"error", deliveryErr,
		)
	}
	return true
}

func (runtime *Runtime) sendOutboxDelivery(
	ctx context.Context,
	delivery store.ApplePushDelivery,
) (string, string, time.Time, error) {
	now := runtime.now().UTC()
	if !delivery.ExpiresAt.After(now) {
		return store.NotificationExpired, "delivery_expired", time.Time{}, nil
	}
	if !delivery.Eligible {
		return store.NotificationCancelled, "target_ineligible", time.Time{}, nil
	}
	if !delivery.ResourceLive {
		return store.NotificationExpired, "call_no_longer_ringing", time.Time{}, nil
	}
	if delivery.EventType == store.NotificationIncomingCall && runtime.callEnded(delivery.ResourceID) {
		return store.NotificationCancelled, "call_ended", time.Time{}, nil
	}
	if delivery.AttemptCount >= maximumDeliveryAttempts {
		return store.NotificationFailed, "attempt_limit", time.Time{}, nil
	}
	if delivery.BundleID != runtime.sender.BundleID() {
		return store.NotificationFailed, "topic_mismatch", time.Time{}, ErrPushTopicMismatch
	}
	if strings.TrimSpace(delivery.DeviceToken) == "" {
		return store.NotificationCancelled, "target_unavailable", time.Time{}, ErrPushTargetUnavailable
	}
	notification, err := runtime.notificationForDelivery(ctx, delivery)
	if err != nil {
		return store.NotificationFailed, "invalid_delivery", time.Time{}, err
	}
	notification.DeviceToken = delivery.DeviceToken
	notification.Environment = delivery.Environment
	notification.APNSID = deterministicUUID(
		"apple-delivery",
		delivery.EventKey+"\x00"+delivery.CredentialID+"\x00"+string(delivery.TokenKind),
	)

	deliveryContext, cancel := context.WithTimeout(ctx, runtime.deliveryTimeout)
	err = runtime.sender.Send(deliveryContext, notification)
	cancel()
	if err == nil {
		return store.NotificationAccepted, "", time.Time{}, nil
	}
	if InvalidatesToken(err) {
		clearContext, clearCancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		clearErr := runtime.repository.ClearIOSPushToken(
			clearContext,
			delivery.UserID,
			delivery.TokenKind,
			delivery.DeviceToken,
		)
		clearCancel()
		if clearErr != nil {
			runtime.logger.Warn(
				"invalid Apple push token could not be cleared",
				"component", "apple_push",
				"user_id", delivery.UserID,
				"credential_id", delivery.CredentialID,
				"error", clearErr,
			)
		}
		return store.NotificationFailed, "invalid_device_token", time.Time{}, err
	}
	if explicitAPNSRetry(err) || ambiguousAPNSDelivery(err) {
		errorClass := applePushErrorClass(err)
		if ambiguousAPNSDelivery(err) {
			errorClass = "transport_ambiguous"
		}
		nextAttempt := now.Add(applePushRetryDelay(delivery.AttemptCount + 1))
		// A push that hung is already due again. The gap lets the client drop
		// the connection it hung on.
		if earliest := runtime.now().UTC().Add(minimumAttemptGap); nextAttempt.Before(earliest) {
			nextAttempt = earliest
		}
		if delivery.AttemptCount+1 >= maximumDeliveryAttempts ||
			!nextAttempt.Before(delivery.ExpiresAt) {
			return store.NotificationExpired, "retry_window_expired", time.Time{}, err
		}
		return store.NotificationPending, errorClass, nextAttempt, err
	}
	return store.NotificationFailed, applePushErrorClass(err), time.Time{}, err
}

func applePushRetryDelay(attempt int) time.Duration {
	delays := [...]time.Duration{
		1 * time.Second,
		5 * time.Second,
		30 * time.Second,
		2 * time.Minute,
		10 * time.Minute,
	}
	if attempt <= 0 {
		return delays[0]
	}
	return delays[min(attempt-1, len(delays)-1)]
}

// otherPerson names who called or wrote: as the owner of the phone saved them, else by number.
func otherPerson(delivery store.ApplePushDelivery) string {
	if name := truncateAlert(delivery.ContactName); name != "" {
		return name
	}
	return truncateAlert(delivery.Peer)
}

func (runtime *Runtime) notificationForDelivery(
	ctx context.Context,
	delivery store.ApplePushDelivery,
) (Notification, error) {
	now := runtime.now().UTC()
	switch delivery.EventType {
	case store.NotificationIncomingSMS:
		expiresAt := delivery.OccurredAt.UTC().Add(24 * time.Hour)
		if !expiresAt.After(now) {
			return Notification{}, errors.New("incoming message push expired")
		}
		messageID := strings.TrimPrefix(delivery.EventKey, "sms:")
		if messageID == "" || messageID == delivery.EventKey {
			messageID = strings.TrimSpace(delivery.ResourceID)
		}
		threadKey := store.MessageThreadKey(delivery.LineID, delivery.Peer)
		payload := struct {
			APS struct {
				Alert struct {
					Title string `json:"title"`
					Body  string `json:"body"`
				} `json:"alert"`
				Sound    string `json:"sound"`
				ThreadID string `json:"thread-id,omitempty"`
				Badge    int64  `json:"badge"`
			} `json:"aps"`
			Message struct {
				MessageID string `json:"message_id"`
				LineID    string `json:"line_id"`
				ThreadKey string `json:"thread_key"`
			} `json:"modemdeck_message"`
		}{}
		payload.APS.Alert.Title = otherPerson(delivery)
		if payload.APS.Alert.Title == "" {
			payload.APS.Alert.Title = "New message"
		}
		payload.APS.Alert.Body = truncateAlert(delivery.Body)
		if payload.APS.Alert.Body == "" {
			payload.APS.Alert.Body = "No text. It may be an MMS."
		}
		payload.APS.Sound = "default"
		payload.APS.ThreadID = truncateBytes(threadKey, 64)
		summary, err := runtime.repository.MessageUnreadSummaryForUser(ctx, delivery.UserID)
		if err != nil {
			return Notification{}, fmt.Errorf("read message badge for incoming push: %w", err)
		}
		payload.APS.Badge = summary.BadgeCount
		payload.Message.MessageID = messageID
		payload.Message.LineID = strings.TrimSpace(delivery.LineID)
		payload.Message.ThreadKey = threadKey
		return Notification{
			PushType:   PushTypeAlert,
			APNSID:     deterministicUUID("message", messageID),
			Expiration: expiresAt,
			Payload:    payload,
		}, nil
	case store.NotificationBadgeSync:
		summary, err := runtime.repository.MessageUnreadSummaryForUser(ctx, delivery.UserID)
		if err != nil {
			return Notification{}, fmt.Errorf("read message badge for synchronization: %w", err)
		}
		payload := struct {
			APS struct {
				Badge            int64 `json:"badge"`
				ContentAvailable int   `json:"content-available"`
			} `json:"aps"`
			Badge struct {
				Count int64 `json:"count"`
			} `json:"modemdeck_badge"`
		}{}
		payload.APS.Badge = summary.BadgeCount
		payload.APS.ContentAvailable = 1
		payload.Badge.Count = summary.BadgeCount
		return Notification{
			PushType:   PushTypeAlert,
			CollapseID: deterministicUUID("message-badge", delivery.UserID),
			Expiration: delivery.ExpiresAt,
			Payload:    payload,
		}, nil
	case store.NotificationIncomingCall:
		observedAt := delivery.OccurredAt.UTC()
		if !observedAt.IsZero() && now.Sub(observedAt) > maximumCallEventAge {
			return Notification{}, errors.New("incoming call push expired")
		}
		callID := strings.TrimSpace(delivery.ResourceID)
		if callID == "" {
			return Notification{}, errors.New("incoming call has no call ID")
		}
		callUUID := deterministicUUID("callkit", callID)
		payload := struct {
			APS  struct{} `json:"aps"`
			Call struct {
				Event        string `json:"event"`
				CallID       string `json:"call_id"`
				UUID         string `json:"uuid"`
				LineID       string `json:"line_id"`
				RemoteNumber string `json:"remote_number"`
				DisplayName  string `json:"display_name,omitempty"`
			} `json:"modemdeck_call"`
		}{}
		payload.Call.Event = string(callevents.KindIncoming)
		payload.Call.CallID = callID
		payload.Call.UUID = callUUID
		payload.Call.LineID = strings.TrimSpace(delivery.LineID)
		payload.Call.RemoteNumber = strings.TrimSpace(delivery.Peer)
		payload.Call.DisplayName = otherPerson(delivery)
		return Notification{
			PushType:   PushTypeVoIP,
			APNSID:     callUUID,
			CollapseID: callUUID,
			Expiration: observedAt.Add(30 * time.Second),
			Payload:    payload,
		}, nil
	default:
		return Notification{}, fmt.Errorf(
			"unsupported Apple push event type %q",
			delivery.EventType,
		)
	}
}

func explicitAPNSRetry(err error) bool {
	var responseError *ResponseError
	return errors.As(err, &responseError) &&
		(responseError.StatusCode == 429 || responseError.StatusCode >= 500)
}

func ambiguousAPNSDelivery(err error) bool {
	var transport *transportError
	return errors.As(err, &transport) ||
		errors.Is(err, context.Canceled) ||
		errors.Is(err, context.DeadlineExceeded)
}

func applePushErrorClass(err error) string {
	var responseError *ResponseError
	if errors.As(err, &responseError) {
		reason := strings.ToLower(strings.TrimSpace(responseError.Reason))
		if reason != "" {
			return truncateBytes("apns_"+reason, 64)
		}
		return fmt.Sprintf("apns_http_%d", responseError.StatusCode)
	}
	return "request_rejected"
}

// deliverTerminalCall ends CallKit on the devices that rang for the call but
// could not open its event stream.
func (runtime *Runtime) deliverTerminalCall(ctx context.Context, event callevents.Event) {
	targets := runtime.endCall(event)
	if len(targets) == 0 {
		runtime.logger.Debug(
			"skipped terminal call push without a device that needs it",
			"component", "apple_push",
			"call_id", strings.TrimSpace(event.CallID),
		)
		return
	}
	for _, target := range targets {
		runtime.callPushes.Go(func() { runtime.sendTerminalCall(ctx, event, target) })
	}
}

func (runtime *Runtime) sendTerminalCall(
	ctx context.Context,
	event callevents.Event,
	target store.IOSPushTarget,
) {
	callID := strings.TrimSpace(event.CallID)
	now := runtime.now().UTC()
	observedAt := event.ObservedAt.UTC()
	if observedAt.IsZero() {
		observedAt = now
	}
	callUUID := deterministicUUID("callkit", callID)
	payload := struct {
		APS     struct{} `json:"aps"`
		CallEnd struct {
			Event        string `json:"event"`
			CallID       string `json:"call_id"`
			UUID         string `json:"uuid"`
			LineID       string `json:"line_id"`
			RemoteNumber string `json:"remote_number,omitempty"`
			DisplayName  string `json:"display_name,omitempty"`
			Revision     int64  `json:"revision,omitempty"`
			Phase        string `json:"phase,omitempty"`
			Reason       string `json:"reason"`
			EndReason    string `json:"end_reason,omitempty"`
			FailureCode  string `json:"failure_code,omitempty"`
			WasAnswered  bool   `json:"was_answered"`
			OccurredAt   string `json:"occurred_at"`
		} `json:"modemdeck_call_end"`
	}{}
	payload.CallEnd.Event = "ended"
	payload.CallEnd.CallID = callID
	payload.CallEnd.UUID = callUUID
	payload.CallEnd.LineID = strings.TrimSpace(event.LineID)
	payload.CallEnd.RemoteNumber = strings.TrimSpace(event.RemoteNumber)
	payload.CallEnd.DisplayName = strings.TrimSpace(event.DisplayName)
	payload.CallEnd.Revision = event.Revision
	payload.CallEnd.Phase = strings.ToLower(strings.TrimSpace(event.Phase))
	payload.CallEnd.Reason = callEndedReason(event)
	payload.CallEnd.EndReason = strings.ToLower(strings.TrimSpace(event.EndReason))
	payload.CallEnd.FailureCode = strings.ToLower(strings.TrimSpace(event.FailureCode))
	payload.CallEnd.WasAnswered = event.WasAnswered
	payload.CallEnd.OccurredAt = observedAt.Format(time.RFC3339Nano)

	if target.BundleID != runtime.sender.BundleID() {
		runtime.logger.Warn(
			"skipped terminal call push with mismatched app topic",
			"component", "apple_push",
			"call_id", callID,
			"credential_id", target.CredentialID,
		)
		return
	}
	notification := Notification{
		DeviceToken: target.Token,
		Environment: target.Environment,
		PushType:    PushTypeVoIP,
		APNSID:      deterministicUUID("callkit-end", callID),
		CollapseID:  callUUID,
		Expiration:  now.Add(30 * time.Second),
		Payload:     payload,
	}
	deliveryContext, cancel := context.WithTimeout(ctx, runtime.deliveryTimeout)
	err := runtime.sendWithRetry(deliveryContext, notification)
	cancel()
	if err == nil {
		return
	}
	if InvalidatesToken(err) {
		clearContext, clearCancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		clearErr := runtime.repository.ClearIOSPushToken(
			clearContext,
			target.UserID,
			store.IOSPushTokenVoIP,
			target.Token,
		)
		clearCancel()
		if clearErr != nil {
			runtime.logger.Warn(
				"invalid Apple push token could not be cleared",
				"component", "apple_push",
				"user_id", target.UserID,
				"credential_id", target.CredentialID,
				"error", clearErr,
			)
		}
	}
	runtime.logger.Warn(
		"terminal call push delivery failed",
		"component", "apple_push",
		"call_id", callID,
		"credential_id", target.CredentialID,
		"error", err,
	)
}

// FollowCall records that a device needs no push to learn that a call is over.
func (runtime *Runtime) FollowCall(callID, credentialID string) {
	runtime.trackedMu.Lock()
	defer runtime.trackedMu.Unlock()
	runtime.trackCallLocked(callID).following[credentialID] = struct{}{}
}

// watchCallTarget gives a device that accepted the incoming-call push time to
// open the call's event stream. If it has not by then and the call is already
// over, it sends the terminal push.
func (runtime *Runtime) watchCallTarget(ctx context.Context, callID string, target store.IOSPushTarget) {
	window := time.NewTimer(callFollowWindow)
	defer window.Stop()
	select {
	case <-ctx.Done():
		return
	case <-window.C:
	}
	if terminal, ended := runtime.rememberCallTarget(callID, target); ended {
		runtime.sendTerminalCall(ctx, terminal, target)
	}
}

// rememberCallTarget records a device for the terminal push. If the call already
// ended and the device needs that push now, it returns the terminal event.
func (runtime *Runtime) rememberCallTarget(
	callID string,
	target store.IOSPushTarget,
) (callevents.Event, bool) {
	runtime.trackedMu.Lock()
	defer runtime.trackedMu.Unlock()
	call := runtime.trackCallLocked(callID)
	call.rang[target.CredentialID] = target
	if call.terminal == nil || len(call.takeTargets()) == 0 {
		return callevents.Event{}, false
	}
	return *call.terminal, true
}

// endCall records the call's terminal event and returns, once, the devices
// that need the terminal push.
func (runtime *Runtime) endCall(event callevents.Event) []store.IOSPushTarget {
	runtime.trackedMu.Lock()
	defer runtime.trackedMu.Unlock()
	call := runtime.trackCallLocked(event.CallID)
	call.terminal = &event
	return call.takeTargets()
}

func (runtime *Runtime) callEnded(callID string) bool {
	runtime.trackedMu.Lock()
	defer runtime.trackedMu.Unlock()
	call := runtime.tracked[strings.TrimSpace(callID)]
	return call != nil && call.terminal != nil
}

func (runtime *Runtime) trackCallLocked(callID string) *trackedCall {
	callID = strings.TrimSpace(callID)
	call, exists := runtime.tracked[callID]
	if !exists {
		if len(runtime.trackedOrder) >= maximumTrackedCalls {
			delete(runtime.tracked, runtime.trackedOrder[0])
			runtime.trackedOrder = runtime.trackedOrder[1:]
		}
		call = &trackedCall{
			rang:      make(map[string]store.IOSPushTarget),
			following: make(map[string]struct{}),
		}
		runtime.tracked[callID] = call
		runtime.trackedOrder = append(runtime.trackedOrder, callID)
	}
	return call
}

// takeTargets returns the devices that need the terminal push and forgets that
// they rang.
func (call *trackedCall) takeTargets() []store.IOSPushTarget {
	targets := make([]store.IOSPushTarget, 0, len(call.rang))
	for credentialID, target := range call.rang {
		if _, following := call.following[credentialID]; !following {
			targets = append(targets, target)
		}
	}
	clear(call.rang)
	return targets
}

func callEndedReason(event callevents.Event) string {
	endReason := strings.ToLower(strings.TrimSpace(event.EndReason))
	failureCode := strings.ToLower(strings.TrimSpace(event.FailureCode))
	if endReason == "rejected" || failureCode == "rejected" {
		return "declined_elsewhere"
	}
	if event.WasAnswered {
		return "answered_elsewhere"
	}
	switch endReason {
	case "timeout", "timed_out", "no_answer", "unanswered":
		return "unanswered"
	}
	if strings.EqualFold(strings.TrimSpace(event.Phase), "failed") || failureCode != "" {
		return "failed"
	}
	return "remote_ended"
}

// SendTestCall sends a synthetic CallKit wake-up to the current user's paired
// iPhone. It never creates a modem call or a durable call record.
func (runtime *Runtime) SendTestCall(
	ctx context.Context,
	userID, credentialID string,
) (TestCallResult, error) {
	return runtime.sendTestCall(ctx, userID, credentialID, "", false)
}

// SendAudioTestCall wakes one paired device for an existing temporary audio test.
func (runtime *Runtime) SendAudioTestCall(ctx context.Context, userID, credentialID, callID string) error {
	if !strings.HasPrefix(callID, "test-") || len(callID) != 41 {
		return errors.New("invalid audio test identity")
	}
	_, err := runtime.sendTestCall(ctx, userID, credentialID, strings.TrimPrefix(callID, "test-"), true)
	return err
}

func (runtime *Runtime) sendTestCall(ctx context.Context, userID, credentialID, testID string, testAudio bool) (TestCallResult, error) {
	userID = strings.TrimSpace(userID)
	credentialID = strings.TrimSpace(credentialID)
	if userID == "" || credentialID == "" {
		return TestCallResult{}, ErrPushTargetUnavailable
	}
	target, found, err := runtime.repository.IOSPushTargetForCredential(
		ctx,
		userID,
		credentialID,
		store.IOSPushTokenVoIP,
	)
	if err != nil {
		return TestCallResult{}, fmt.Errorf("query test call target: %w", err)
	}
	if !found || strings.TrimSpace(target.Token) == "" {
		return TestCallResult{}, ErrPushTargetUnavailable
	}
	if target.BundleID != runtime.sender.BundleID() {
		return TestCallResult{}, ErrPushTopicMismatch
	}

	now := runtime.now().UTC()
	if testID == "" {
		testID = deterministicUUID(
			"callkit-test",
			fmt.Sprintf("%s\x00%d", userID, now.UnixNano()),
		)
	}
	payload := struct {
		APS  struct{} `json:"aps"`
		Call struct {
			Event        string `json:"event"`
			CallID       string `json:"call_id"`
			UUID         string `json:"uuid"`
			RemoteNumber string `json:"remote_number"`
			DisplayName  string `json:"display_name"`
			TestCall     bool   `json:"test_call"`
			TestAudio    bool   `json:"test_audio,omitempty"`
		} `json:"modemdeck_call"`
	}{}
	payload.Call.Event = string(callevents.KindIncoming)
	payload.Call.CallID = "test-" + testID
	payload.Call.UUID = testID
	payload.Call.RemoteNumber = "ModemDeck Test"
	payload.Call.DisplayName = "ModemDeck Test Call"
	payload.Call.TestCall = true
	payload.Call.TestAudio = testAudio

	notification := Notification{
		DeviceToken: target.Token,
		Environment: target.Environment,
		PushType:    PushTypeVoIP,
		APNSID:      testID,
		CollapseID:  testID,
		Expiration:  now.Add(10 * time.Second),
		Payload:     payload,
	}
	deliveryContext, cancel := context.WithTimeout(ctx, runtime.deliveryTimeout)
	err = runtime.sendWithRetry(deliveryContext, notification)
	cancel()
	if err != nil {
		if InvalidatesToken(err) {
			clearContext, clearCancel := context.WithTimeout(ctx, 5*time.Second)
			clearErr := runtime.repository.ClearIOSPushToken(
				clearContext,
				target.UserID,
				store.IOSPushTokenVoIP,
				target.Token,
			)
			clearCancel()
			if clearErr != nil {
				runtime.logger.Warn(
					"invalid test call token could not be cleared",
					"component", "apple_push",
					"user_id", target.UserID,
					"error", clearErr,
				)
			}
		}
		return TestCallResult{}, fmt.Errorf("send test call: %w", err)
	}
	runtime.logger.Info(
		"test CallKit push accepted by APNs",
		"component", "apple_push",
		"user_id", target.UserID,
		"credential_id", target.CredentialID,
		"test_call_id", testID,
	)
	return TestCallResult{ID: testID, AcceptedAt: now}, nil
}

func (runtime *Runtime) sendWithRetry(ctx context.Context, notification Notification) error {
	err := runtime.sender.Send(ctx, notification)
	if err == nil || !IsRetryable(err) {
		return err
	}
	timer := time.NewTimer(runtime.retryDelay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return errors.Join(err, ctx.Err())
	case <-timer.C:
	}
	return runtime.sender.Send(ctx, notification)
}

func deterministicUUID(namespace, value string) string {
	digest := sha256.Sum256([]byte(namespace + "\x00" + strings.TrimSpace(value)))
	bytes := append([]byte(nil), digest[:16]...)
	bytes[6] = (bytes[6] & 0x0f) | 0x50
	bytes[8] = (bytes[8] & 0x3f) | 0x80
	encoded := hex.EncodeToString(bytes)
	return fmt.Sprintf(
		"%s-%s-%s-%s-%s",
		encoded[0:8],
		encoded[8:12],
		encoded[12:16],
		encoded[16:20],
		encoded[20:32],
	)
}

func truncateAlert(value string) string {
	value = strings.TrimSpace(value)
	if utf8.RuneCountInString(value) <= maximumAlertRunes {
		return value
	}
	runes := []rune(value)
	return strings.TrimSpace(string(runes[:maximumAlertRunes-1])) + "…"
}

func truncateBytes(value string, maximum int) string {
	value = strings.TrimSpace(value)
	if len(value) <= maximum {
		return value
	}
	for len(value) > maximum {
		_, size := utf8.DecodeLastRuneInString(value)
		value = value[:len(value)-size]
	}
	return value
}
