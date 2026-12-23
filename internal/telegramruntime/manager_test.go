package telegramruntime

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/human-agent65535/modemdeck/internal/communication"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/store"
	"github.com/human-agent65535/modemdeck/internal/telegram"
	"github.com/human-agent65535/modemdeck/internal/telegramsettings"
)

func TestMergePersistedLineMetadataUsesStableLineID(t *testing.T) {
	t.Parallel()

	live := []store.LineSummary{{
		ID:         "line-phone",
		ICCID:      "iccid-new",
		DeviceIMEI: "imei-new",
	}}
	persisted := []store.LineSummary{
		{
			ID:          "line-phone",
			ICCID:       "iccid-old",
			LineLabel:   "Main",
			LineColor:   store.LineColorAmber,
			PhoneNumber: "+819012345678",
		},
		{
			ID:        "line-other",
			ICCID:     "iccid-new",
			LineLabel: "Wrong ICCID match",
			LineColor: store.LineColorRed,
		},
	}

	merged := store.MergeLineMetadata(live, persisted)
	if len(merged) != 1 {
		t.Fatalf("merged lines = %+v", merged)
	}
	if merged[0].ID != "line-phone" ||
		merged[0].LineLabel != "Main" ||
		merged[0].LineColor != store.LineColorAmber ||
		merged[0].PhoneNumber != "+819012345678" {
		t.Fatalf("merged line = %+v", merged[0])
	}
}

func TestAdaptersRecentSMSRequestsChronologicalWindow(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{
		messages: []store.Message{{
			EndpointMessageID: "sms-1",
			LineID:            "line-1",
			Direction:         "incoming",
			Peer:              "+818012345678",
			Content:           "message",
			Timestamp:         "2026-07-24T08:30:00Z",
		}},
	}
	result, err := (adapters{repository: repository}).RecentSMS(
		context.Background(),
		telegram.SMSQuery{
			LineIDs:       []string{"line-1"},
			Limit:         5,
			Chronological: true,
		},
	)
	if err != nil {
		t.Fatalf("RecentSMS() error = %v", err)
	}
	if len(result) != 1 ||
		result[0].LineID != "line-1" ||
		result[0].Body != "message" ||
		result[0].ReceivedAt.IsZero() {
		t.Fatalf("RecentSMS() = %+v", result)
	}

	repository.mu.Lock()
	defer repository.mu.Unlock()
	if len(repository.messageQueries) != 1 {
		t.Fatalf("message queries = %+v", repository.messageQueries)
	}
	query := repository.messageQueries[0]
	if len(query.LineIDs) != 1 ||
		query.LineIDs[0] != "line-1" ||
		query.Limit != 5 ||
		!query.Chronological {
		t.Fatalf("message query = %+v", query)
	}
}

func TestAdaptersHonorContactResolutionConfiguration(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name            string
		resolveContacts bool
		wantName        string
		wantLookups     int
	}{
		{
			name:            "disabled",
			resolveContacts: false,
			wantName:        "",
			wantLookups:     0,
		},
		{
			name:            "enabled",
			resolveContacts: true,
			wantName:        "Aiko Tanaka",
			wantLookups:     1,
		},
	} {
		test := test
		t.Run(test.name, func(t *testing.T) {
			repository := &fakeRepository{
				contactName: "Aiko Tanaka",
				messages: []store.Message{{
					LineID:    "line-1",
					Direction: "incoming",
					Peer:      "+818012345678",
					Content:   "message",
				}},
				calls: []store.Call{{
					ID:           "call-1",
					LineID:       "line-1",
					Direction:    "incoming",
					RemoteNumber: "+818012345678",
					ContactName:  "Aiko Tanaka",
				}},
			}
			adapter := adapters{
				repository:                  repository,
				resolveContacts:             test.resolveContacts,
				contactResolutionConfigured: true,
			}
			messages, err := adapter.RecentSMS(
				context.Background(),
				telegram.SMSQuery{LineIDs: []string{"line-1"}, Limit: 1},
			)
			if err != nil {
				t.Fatalf("RecentSMS() error = %v", err)
			}
			calls, err := adapter.RecentCalls(
				context.Background(),
				telegram.CallQuery{LineIDs: []string{"line-1"}, Limit: 1},
			)
			if err != nil {
				t.Fatalf("RecentCalls() error = %v", err)
			}
			if len(messages) != 1 || messages[0].ContactName != test.wantName ||
				len(calls) != 1 || calls[0].ContactName != test.wantName {
				t.Fatalf(
					"resolved names = SMS %q call %q, want %q",
					messages[0].ContactName,
					calls[0].ContactName,
					test.wantName,
				)
			}
			repository.mu.Lock()
			lookups := repository.contactLookups
			repository.mu.Unlock()
			if lookups != test.wantLookups {
				t.Fatalf("contact lookups = %d, want %d", lookups, test.wantLookups)
			}
		})
	}
}

func TestAdaptersPublishDurableRevisionAfterMarkingThreadRead(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	events := runtimeevents.NewHub()
	_, updates, cancel := events.Subscribe()
	defer cancel()

	err := (adapters{
		repository:    repository,
		runtimeEvents: events,
	}).MarkMessageThreadRead(context.Background(), "line-1", "+818012345678")
	if err != nil {
		t.Fatalf("MarkMessageThreadRead() error = %v", err)
	}

	repository.mu.Lock()
	markedLine := repository.markedLine
	markedPeer := repository.markedPeer
	repository.mu.Unlock()
	if markedLine != "line-1" || markedPeer != "+818012345678" {
		t.Fatalf("marked thread = %q %q", markedLine, markedPeer)
	}

	select {
	case signal := <-updates:
		if signal.Revision != 1 || signal.DataRevision != 1 {
			t.Fatalf("runtime signal = %+v", signal)
		}
	default:
		t.Fatal("durable revision was not published")
	}
}

func TestAdaptersDoNotPublishMessageInvalidationWhenMarkReadFails(t *testing.T) {
	t.Parallel()

	markErr := errors.New("database unavailable")
	repository := &fakeRepository{markReadError: markErr}
	events := runtimeevents.NewHub()
	_, updates, cancel := events.Subscribe()
	defer cancel()

	err := (adapters{
		repository:    repository,
		runtimeEvents: events,
	}).MarkMessageThreadRead(context.Background(), "line-1", "+818012345678")
	if !errors.Is(err, markErr) {
		t.Fatalf("MarkMessageThreadRead() error = %v, want %v", err, markErr)
	}
	select {
	case event := <-updates:
		t.Fatalf("unexpected runtime event = %+v", event)
	default:
	}
}

func TestAdaptersPublishDurableRevisionAfterMarkingMissedCallsRead(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	events := runtimeevents.NewHub()
	_, updates, cancel := events.Subscribe()
	defer cancel()

	err := (adapters{
		repository:    repository,
		runtimeEvents: events,
	}).MarkMissedCallsRead(context.Background(), []string{"call-1", "call-2"})
	if err != nil {
		t.Fatalf("MarkMissedCallsRead() error = %v", err)
	}

	repository.mu.Lock()
	markedCallIDs := append([]string(nil), repository.markedCallIDs...)
	repository.mu.Unlock()
	if !reflect.DeepEqual(markedCallIDs, []string{"call-1", "call-2"}) {
		t.Fatalf("marked call IDs = %#v", markedCallIDs)
	}

	select {
	case signal := <-updates:
		if signal.Revision != 1 || signal.DataRevision != 1 {
			t.Fatalf("runtime signal = %+v", signal)
		}
	default:
		t.Fatal("durable revision was not published")
	}
}

func TestAdaptersDoNotPublishCallInvalidationWhenMarkReadFails(t *testing.T) {
	t.Parallel()

	markErr := errors.New("database unavailable")
	repository := &fakeRepository{markCallsReadError: markErr}
	events := runtimeevents.NewHub()
	_, updates, cancel := events.Subscribe()
	defer cancel()

	err := (adapters{
		repository:    repository,
		runtimeEvents: events,
	}).MarkMissedCallsRead(context.Background(), []string{"call-1"})
	if !errors.Is(err, markErr) {
		t.Fatalf("MarkMissedCallsRead() error = %v, want %v", err, markErr)
	}
	select {
	case event := <-updates:
		t.Fatalf("unexpected runtime event = %+v", event)
	default:
	}
}

func TestManagerVerifiesBotAndDispatchesDurableNotification(t *testing.T) {
	t.Parallel()

	settings := &fakeSettings{
		changes: make(chan struct{}, 1),
		units: []telegramsettings.Unit{{
			ID:               "unit-1",
			Enabled:          true,
			EffectiveEnabled: true,
		}},
		config: telegram.Config{
			Enabled:         true,
			BotToken:        "100001:abcdefghijklmnopqrstuvwxyz",
			ChatID:          10,
			AdminID:         20,
			LineScopes:      []string{"line-1"},
			ResolveContacts: true,
			Notifications: telegram.NotificationConfig{
				IncomingSMS: true,
			},
		},
	}
	repository := &fakeRepository{
		offset:      0,
		contactName: "Aiko Tanaka",
		delivery: store.TelegramNotificationDelivery{
			EventKey:   "sms:1",
			UnitID:     "unit-1",
			EventType:  store.NotificationIncomingSMS,
			ResourceID: "message-1",
			LineID:     "line-1",
			Peer:       "+818012345678",
			Body:       "fixture",
			OccurredAt: time.Date(2026, time.July, 23, 13, 0, 0, 0, time.UTC),
		},
		deliveryStatus: store.NotificationPending,
		sent:           make(chan struct{}),
	}
	bot := &fakeBot{}
	manager, err := New(
		settings,
		fakeCommunications{},
		repository,
		Options{
			BotFactory: func(string) (telegram.BotAPI, error) {
				return bot, nil
			},
			PollOptions: telegram.PollOptions{
				LongPollTimeout:        time.Second,
				BatchSize:              1,
				MinFailureBackoff:      10 * time.Millisecond,
				MaxFailureBackoff:      10 * time.Millisecond,
				MaxConsecutiveFailures: 1,
				MinimumEmptyInterval:   10 * time.Millisecond,
			},
			NotificationEvery: 5 * time.Millisecond,
		},
	)
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	runResult := make(chan error, 1)
	go func() {
		runResult <- manager.Run(ctx)
	}()
	select {
	case <-repository.sent:
	case <-time.After(time.Second):
		cancel()
		t.Fatal("notification was not dispatched")
	}
	cancel()
	select {
	case err := <-runResult:
		if err != context.Canceled {
			t.Fatalf("Run() error = %v, want context.Canceled", err)
		}
	case <-time.After(time.Second):
		t.Fatal("Run() did not stop")
	}

	repository.mu.Lock()
	defer repository.mu.Unlock()
	if repository.deliveryStatus != store.NotificationSent {
		t.Fatalf("delivery status = %q", repository.deliveryStatus)
	}
	if repository.botUsername != "fixture_bot" || repository.verifiedAt == "" {
		t.Fatalf("runtime status username = %q, verified = %q", repository.botUsername, repository.verifiedAt)
	}
	if repository.bound.LineID != "line-1" || repository.bound.Number != "+818012345678" {
		t.Fatalf("reply binding = %+v", repository.bound)
	}
	commands, messages := bot.snapshots()
	if len(commands) != 1 || len(commands[0]) != 5 ||
		commands[0][0].Command != "list" || commands[0][4].Command != "help" {
		t.Fatalf("registered commands = %+v", commands)
	}
	if len(messages) != 1 ||
		!strings.Contains(messages[0].Text, "主线路 · +818000000001") ||
		!strings.Contains(messages[0].Text, "Aiko Tanaka") ||
		strings.Contains(messages[0].Text, "+818012345678") ||
		strings.Contains(messages[0].Text, "line-1") {
		t.Fatalf("notification text = %q", messages[0].Text)
	}
	if repository.contactLookups != 1 {
		t.Fatalf("contact lookups = %d, want 1", repository.contactLookups)
	}
}

func TestManagerRequestsPendingNotificationsOnlyForRunningUnits(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{
		delivery: store.TelegramNotificationDelivery{
			EventKey: "sms:stalled",
			UnitID:   "unit-starting",
		},
		deliveryStatus: store.NotificationPending,
	}
	manager := &Manager{repository: repository}
	err := manager.dispatchNotifications(context.Background(), map[string]unitRuntime{
		"unit-running-b": {service: &telegram.Service{}},
		"unit-starting":  {},
		"unit-running-a": {service: &telegram.Service{}},
	})
	if err != nil {
		t.Fatalf("dispatchNotifications() error = %v", err)
	}
	repository.mu.Lock()
	defer repository.mu.Unlock()
	if len(repository.pendingUnitQueries) != 1 ||
		!slices.Equal(repository.pendingUnitQueries[0], []string{"unit-running-a", "unit-running-b"}) {
		t.Fatalf("pending queries = %v, want running units only", repository.pendingUnitQueries)
	}
	if repository.deliveryStatus != store.NotificationPending || repository.attemptToken != "" {
		t.Fatalf("delivery for unit without runtime changed: status %q, attempt %q",
			repository.deliveryStatus, repository.attemptToken)
	}
}

func TestManagerKeepsUnchangedRuntimeAndSkipsCommandRewriteForAccessChange(t *testing.T) {
	t.Parallel()

	settings := &fakeSettings{
		changes: make(chan struct{}, 1),
		units: []telegramsettings.Unit{{
			ID:               "unit-1",
			Enabled:          true,
			EffectiveEnabled: true,
		}},
		config: telegram.Config{
			Enabled:  true,
			BotToken: "100001:abcdefghijklmnopqrstuvwxyz",
			ChatID:   10,
			AdminID:  20,
		},
	}
	repository := &fakeRepository{}
	bot := &fakeBot{configured: make(chan struct{}, 2)}
	manager, err := New(
		settings,
		fakeCommunications{},
		repository,
		Options{
			BotFactory: func(string) (telegram.BotAPI, error) {
				return bot, nil
			},
			PollOptions: telegram.PollOptions{
				LongPollTimeout:        time.Second,
				BatchSize:              1,
				MinFailureBackoff:      10 * time.Millisecond,
				MaxFailureBackoff:      10 * time.Millisecond,
				MaxConsecutiveFailures: 1,
				MinimumEmptyInterval:   10 * time.Millisecond,
			},
		},
	)
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	runResult := make(chan error, 1)
	go func() {
		runResult <- manager.Run(ctx)
	}()
	waitForBotConfiguration(t, bot.configured)
	waitForBotVerificationCount(t, bot, 1)

	// A coalesced notification with no authoritative change must leave the
	// existing poller untouched.
	settings.changes <- struct{}{}
	time.Sleep(20 * time.Millisecond)
	if got := bot.getMeCallCount(); got != 1 {
		t.Fatalf("getMe calls after unchanged reload = %d, want 1", got)
	}

	// User line-assignment changes require a new scoped service and poller, but
	// they must not rewrite the bot command menu.
	config := settings.configSnapshot()
	config.LineScopes = []string{"line-1"}
	config.LineScopeMode = "selected"
	settings.setConfig(config)
	settings.changes <- struct{}{}
	waitForBotVerificationCount(t, bot, 2)

	cancel()
	select {
	case err := <-runResult:
		if err != context.Canceled {
			t.Fatalf("Run() error = %v, want context.Canceled", err)
		}
	case <-time.After(time.Second):
		t.Fatal("Run() did not stop")
	}

	commands, _ := bot.snapshots()
	if len(commands) != 1 {
		t.Fatalf("command registrations = %d, want 1", len(commands))
	}
	registration := commands[0]
	if len(registration) != 5 ||
		registration[0].Command != "list" ||
		registration[1].Command != "sms" ||
		registration[2].Command != "call" ||
		registration[2].Description != "查看最近通话" ||
		registration[3].Command != "reply" ||
		registration[4].Command != "help" {
		t.Fatalf("registered commands = %+v", registration)
	}
}

func TestManagerRetriesTelegramRateLimitAtServerDeadline(t *testing.T) {
	t.Parallel()

	settings := &fakeSettings{
		changes: make(chan struct{}, 1),
		units: []telegramsettings.Unit{{
			ID:               "unit-1",
			Enabled:          true,
			EffectiveEnabled: true,
		}},
		config: telegram.Config{
			Enabled:  true,
			BotToken: "100001:abcdefghijklmnopqrstuvwxyz",
			ChatID:   10,
			AdminID:  20,
		},
	}
	repository := &fakeRepository{}
	bot := &fakeBot{
		commandErrors: []error{&telegram.APIError{
			Code:       429,
			RetryAfter: 20 * time.Millisecond,
		}},
		pollStarted: make(chan struct{}, 1),
	}
	manager, err := New(
		settings,
		fakeCommunications{},
		repository,
		Options{
			BotFactory: func(string) (telegram.BotAPI, error) {
				return bot, nil
			},
			PollOptions: telegram.PollOptions{
				LongPollTimeout:        time.Second,
				BatchSize:              1,
				MinFailureBackoff:      10 * time.Millisecond,
				MaxFailureBackoff:      10 * time.Millisecond,
				MaxConsecutiveFailures: 1,
				MinimumEmptyInterval:   10 * time.Millisecond,
			},
		},
	)
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	runResult := make(chan error, 1)
	go func() {
		runResult <- manager.Run(ctx)
	}()
	select {
	case <-bot.pollStarted:
	case <-time.After(time.Second):
		t.Fatal("polling did not recover after Telegram rate limit")
	}
	cancel()
	select {
	case err := <-runResult:
		if err != context.Canceled {
			t.Fatalf("Run() error = %v, want context.Canceled", err)
		}
	case <-time.After(time.Second):
		t.Fatal("Run() did not stop")
	}

	commands, _ := bot.snapshots()
	if len(commands) != 2 {
		t.Fatalf("command attempts = %d, want 2", len(commands))
	}
	if got := bot.getMeCallCount(); got != 2 {
		t.Fatalf("getMe calls = %d, want 2", got)
	}
	repository.mu.Lock()
	lastError := repository.lastError
	verifiedAt := repository.verifiedAt
	repository.mu.Unlock()
	if lastError != "" || verifiedAt == "" {
		t.Fatalf("runtime status last_error = %q, verified_at = %q", lastError, verifiedAt)
	}
}

func TestManagerRetriesTransientStartFailureWithBoundedBackoff(t *testing.T) {
	t.Parallel()

	transport := &telegram.TransportError{Method: "getMe", Err: errors.New("lookup api.telegram.org: no such host")}
	want := []time.Duration{
		5 * time.Second,
		10 * time.Second,
		20 * time.Second,
		40 * time.Second,
		80 * time.Second,
		160 * time.Second,
		5 * time.Minute,
		5 * time.Minute,
	}
	bot := &fakeBot{pollStarted: make(chan struct{}, 1)}
	for range want {
		bot.getMeErrors = append(bot.getMeErrors, transport)
	}
	clock := &fakeClock{now: time.Date(2026, time.December, 4, 8, 0, 0, 0, time.UTC)}
	manager := newRetryTestManager(t, bot, clock)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	deadlines := make(map[string]time.Time)
	runtimes, err := manager.reconcile(ctx, nil, deadlines, false)
	for attempt, delay := range want {
		if attempt > 0 {
			runtimes, err = manager.reconcile(ctx, runtimes, deadlines, true)
		}
		if err != nil {
			t.Fatalf("attempt %d: reconcile() error = %v", attempt+1, err)
		}
		if len(runtimes) != 0 {
			t.Fatalf("attempt %d: runtimes = %d, want none while the network is down", attempt+1, len(runtimes))
		}
		if got, wantDeadline := deadlines["unit-1"], clock.Now().Add(delay); !got.Equal(wantDeadline) {
			t.Fatalf("attempt %d: retry deadline = %s, want %s", attempt+1, got, wantDeadline)
		}
		clock.Advance(delay - time.Nanosecond)
		if runtimes, err = manager.reconcile(ctx, runtimes, deadlines, true); err != nil {
			t.Fatalf("attempt %d: early reconcile() error = %v", attempt+1, err)
		}
		if got := bot.getMeCallCount(); got != attempt+1 {
			t.Fatalf("attempt %d: getMe calls before the deadline = %d, want %d", attempt+1, got, attempt+1)
		}
		clock.Advance(time.Nanosecond)
	}

	runtimes, err = manager.reconcile(ctx, runtimes, deadlines, true)
	if err != nil {
		t.Fatalf("recovery reconcile() error = %v", err)
	}
	defer stopRuntimes(runtimes)
	if len(runtimes) != 1 || len(deadlines) != 0 {
		t.Fatalf("after recovery runtimes = %d, deadlines = %v, want one runtime and no retry", len(runtimes), deadlines)
	}
	select {
	case <-bot.pollStarted:
	case <-time.After(time.Second):
		t.Fatal("polling did not start after the network recovered")
	}
}

func TestManagerWaitsForSettingsAfterCredentialFailure(t *testing.T) {
	t.Parallel()

	for _, code := range []int{401, 403, 404} {
		bot := &fakeBot{getMeErrors: []error{&telegram.APIError{Code: code}}}
		clock := &fakeClock{now: time.Date(2026, time.December, 4, 8, 0, 0, 0, time.UTC)}
		manager := newRetryTestManager(t, bot, clock)

		deadlines := make(map[string]time.Time)
		runtimes, err := manager.reconcile(context.Background(), nil, deadlines, false)
		if err != nil {
			t.Fatalf("%d: reconcile() error = %v", code, err)
		}
		if len(runtimes) != 0 || len(deadlines) != 0 {
			t.Fatalf("%d: runtimes = %d, deadlines = %v, want a stopped unit with no retry", code, len(runtimes), deadlines)
		}
		clock.Advance(time.Hour)
		if _, err := manager.reconcile(context.Background(), runtimes, deadlines, true); err != nil {
			t.Fatalf("%d: retry reconcile() error = %v", code, err)
		}
		if got := bot.getMeCallCount(); got != 1 {
			t.Fatalf("%d: getMe calls = %d, want 1", code, got)
		}
	}
}

func TestManagerRestartsPollerAfterTransientPollingFailure(t *testing.T) {
	t.Parallel()

	bot := &fakeBot{
		updateErrors: []error{&telegram.TransportError{Method: "getUpdates", Err: errors.New("connection reset")}},
		pollStarted:  make(chan struct{}, 1),
	}
	clock := &fakeClock{now: time.Date(2026, time.December, 4, 8, 0, 0, 0, time.UTC)}
	manager := newRetryTestManager(t, bot, clock)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	deadlines := make(map[string]time.Time)
	runtimes, err := manager.reconcile(ctx, nil, deadlines, false)
	if err != nil || len(runtimes) != 1 {
		t.Fatalf("reconcile() runtimes = %d, error = %v", len(runtimes), err)
	}
	var exit unitExit
	select {
	case exit = <-manager.unitExits:
	case <-time.After(time.Second):
		t.Fatal("poller exit was not reported")
	}
	manager.handleUnitExit(runtimes, deadlines, exit)
	if got, want := deadlines["unit-1"], clock.Now().Add(5*time.Second); !got.Equal(want) {
		t.Fatalf("restart deadline = %s, want %s", got, want)
	}

	clock.Advance(5 * time.Second)
	runtimes, err = manager.reconcile(ctx, runtimes, deadlines, true)
	if err != nil {
		t.Fatalf("restart reconcile() error = %v", err)
	}
	defer stopRuntimes(runtimes)
	if len(runtimes) != 1 || len(deadlines) != 0 {
		t.Fatalf("after restart runtimes = %d, deadlines = %v", len(runtimes), deadlines)
	}
	if got := bot.getMeCallCount(); got != 2 {
		t.Fatalf("getMe calls = %d, want 2", got)
	}
	select {
	case <-bot.pollStarted:
	case <-time.After(time.Second):
		t.Fatal("polling did not resume after the restart")
	}
}

func TestBotAnswersAgainAfterTemporaryFailure(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name          string
		updateErrors  []error
		advanceErrors []error
	}{
		{
			name:         "another program polled the same bot",
			updateErrors: slices.Repeat([]error{&telegram.APIError{Code: 409}}, 5),
		},
		{
			name: "a login page answered instead of Telegram",
			updateErrors: slices.Repeat([]error{
				&telegram.ProtocolError{Method: "getUpdates", Reason: "response is not valid JSON"},
			}, 5),
		},
		{
			name:         "a proxy refused the request",
			updateErrors: slices.Repeat([]error{&telegram.HTTPStatusError{StatusCode: 403}}, 5),
		},
		{
			name:          "the database was busy",
			advanceErrors: []error{errors.New("database is locked")},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				bot := &fakeBot{
					updateErrors: test.updateErrors,
					updates: []telegram.Update{
						helpCommand(1),
						helpCommand(2),
					},
				}
				manager, err := New(
					&fakeSettings{
						units: []telegramsettings.Unit{{ID: "unit-1", Enabled: true, EffectiveEnabled: true}},
						config: telegram.Config{
							Enabled:  true,
							BotToken: "100001:abcdefghijklmnopqrstuvwxyz",
							ChatID:   10,
							AdminID:  20,
						},
					},
					fakeCommunications{},
					&fakeRepository{advanceErrors: test.advanceErrors},
					Options{
						BotFactory:  func(string) (telegram.BotAPI, error) { return bot, nil },
						PollOptions: telegram.PollOptions{BatchSize: 1},
					},
				)
				if err != nil {
					t.Fatalf("New() error = %v", err)
				}
				ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
				defer cancel()
				if err := manager.Run(ctx); !errors.Is(err, context.DeadlineExceeded) {
					t.Fatalf("Run() error = %v", err)
				}
				_, messages := bot.snapshots()
				if !slices.ContainsFunc(messages, func(message telegram.SendMessageRequest) bool {
					return message.ReplyToMessageID == helpCommand(2).Message.MessageID
				}) {
					t.Fatalf("answers within a minute = %+v, want the last command answered", messages)
				}
			})
		})
	}
}

func helpCommand(updateID int64) telegram.Update {
	return telegram.Update{
		UpdateID: updateID,
		Message: &telegram.Message{
			MessageID: updateID + 1000,
			From:      &telegram.BotUser{ID: 20},
			Chat:      telegram.Chat{ID: 10},
			Text:      "/help",
		},
	}
}

func newRetryTestManager(t *testing.T, bot *fakeBot, clock *fakeClock) *Manager {
	t.Helper()
	settings := &fakeSettings{
		changes: make(chan struct{}, 1),
		units: []telegramsettings.Unit{{
			ID:               "unit-1",
			Enabled:          true,
			EffectiveEnabled: true,
		}},
		config: telegram.Config{
			Enabled:  true,
			BotToken: "100001:abcdefghijklmnopqrstuvwxyz",
			ChatID:   10,
			AdminID:  20,
		},
	}
	manager, err := New(
		settings,
		fakeCommunications{},
		&fakeRepository{},
		Options{
			BotFactory: func(string) (telegram.BotAPI, error) {
				return bot, nil
			},
			PollOptions: telegram.PollOptions{
				LongPollTimeout:        time.Second,
				BatchSize:              1,
				MinFailureBackoff:      10 * time.Millisecond,
				MaxFailureBackoff:      10 * time.Millisecond,
				MaxConsecutiveFailures: 1,
				MinimumEmptyInterval:   10 * time.Millisecond,
			},
			Now: clock.Now,
		},
	)
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	return manager
}

type fakeClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) Advance(delay time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(delay)
}

func TestManagerFailureLogIncludesSafeTelegramAPIFields(t *testing.T) {
	t.Parallel()

	var output bytes.Buffer
	manager := &Manager{
		repository: &fakeRepository{},
		logger: slog.New(slog.NewJSONHandler(&output, &slog.HandlerOptions{
			Level: slog.LevelDebug,
		})),
	}
	manager.recordFailure("secret-unit-id", &telegram.OperationError{
		Operation: "configure_bot_commands",
		Kind:      "telegram_api",
		Err: &telegram.APIError{
			Code:        429,
			Description: "secret upstream description",
			RetryAfter:  3 * time.Second,
		},
	})

	logged := output.String()
	for _, field := range []string{
		`"msg":"Telegram unit stopped"`,
		`"error_class":"telegram_api"`,
		`"operation":"configure_bot_commands"`,
		`"api_code":429`,
		`"retry_after_seconds":3`,
	} {
		if !strings.Contains(logged, field) {
			t.Fatalf("log %q does not contain %q", logged, field)
		}
	}
	for _, secret := range []string{"secret-unit-id", "secret upstream description"} {
		if strings.Contains(logged, secret) {
			t.Fatalf("safe log contains %q: %s", secret, logged)
		}
	}
}

func waitForBotConfiguration(t *testing.T, configured <-chan struct{}) {
	t.Helper()
	select {
	case <-configured:
	case <-time.After(time.Second):
		t.Fatal("bot command menu was not configured")
	}
}

func waitForBotVerificationCount(t *testing.T, bot *fakeBot, want int) {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if bot.getMeCallCount() >= want {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("getMe calls = %d, want at least %d", bot.getMeCallCount(), want)
}

func TestAdaptersExposeHumanLineMetadataAndRecentCalls(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{
		calls: []store.Call{{
			ID:             "call-1",
			LineID:         "line-1",
			EndpointLineID: "legacy-modem-id",
			LocalPhone:     "+81 80-0000-0001",
			LineIMSI:       "legacy-imsi",
			LineICCID:      "legacy-iccid",
			Direction:      "incoming",
			RemoteNumber:   "+818012345678",
			ContactName:    "Aiko Tanaka",
			EndedAt:        "2026-07-24T08:30:00Z",
			Missed:         true,
			Read:           true,
		}},
		recordings: []store.RecordingEntry{{
			Call:     store.RecordingCall{ID: "call-1"},
			Playable: true,
		}},
	}
	adapter := adapters{
		communications: fakeCommunications{},
		repository:     repository,
	}

	lines, err := adapter.Lines(context.Background())
	if err != nil {
		t.Fatalf("Lines() error = %v", err)
	}
	if len(lines) != 1 ||
		lines[0].ID != "line-1" ||
		lines[0].Label != "主线路" ||
		lines[0].PhoneNumber != "+818000000001" {
		t.Fatalf("Lines() = %+v", lines)
	}

	calls, err := adapter.RecentCalls(context.Background(), telegram.CallQuery{
		LineIDs: []string{"line-1"},
		Limit:   10,
	})
	if err != nil {
		t.Fatalf("RecentCalls() error = %v", err)
	}
	if len(calls) != 1 ||
		calls[0].LineID != "line-1" ||
		calls[0].ContactName != "Aiko Tanaka" ||
		!calls[0].Missed ||
		!calls[0].Read ||
		!calls[0].HasRecording ||
		calls[0].OccurredAt.Format(time.RFC3339) != "2026-07-24T08:30:00Z" {
		t.Fatalf("RecentCalls() = %+v", calls)
	}
}

type fakeSettings struct {
	mu      sync.Mutex
	changes chan struct{}
	units   []telegramsettings.Unit
	config  telegram.Config
}

func (s *fakeSettings) List(context.Context) ([]telegramsettings.Unit, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]telegramsettings.Unit(nil), s.units...), nil
}

func (s *fakeSettings) RuntimeConfig(context.Context, string) (telegram.Config, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return cloneTelegramConfig(s.config), nil
}

func (s *fakeSettings) Changes() <-chan struct{} {
	return s.changes
}

func (s *fakeSettings) configSnapshot() telegram.Config {
	s.mu.Lock()
	defer s.mu.Unlock()
	return cloneTelegramConfig(s.config)
}

func (s *fakeSettings) setConfig(config telegram.Config) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.config = cloneTelegramConfig(config)
}

type fakeCommunications struct{}

func (fakeCommunications) Status(context.Context) (communication.Status, error) {
	return communication.Status{
		Connected: true,
		Lines: []store.LineSummary{{
			ID:          "line-1",
			ICCID:       "iccid-1",
			Model:       "QDC507",
			PhoneNumber: "+818000000001",
			State:       "registered",
		}},
	}, nil
}

func (fakeCommunications) SendMessage(
	context.Context,
	communication.SendMessageInput,
) (store.Message, error) {
	return store.Message{}, nil
}

type fakeRepository struct {
	mu sync.Mutex

	offset         int64
	advanceErrors  []error
	delivery       store.TelegramNotificationDelivery
	deliveryStatus string
	attemptToken   string
	sent           chan struct{}

	botUsername string
	verifiedAt  string
	lastError   string
	bound       store.TelegramReplyBinding
	calls       []store.Call
	recordings  []store.RecordingEntry
	messages    []store.Message
	contactName string

	messageQueries     []store.MessageQuery
	pendingUnitQueries [][]string
	contactLookups     int
	markedLine         string
	markedPeer         string
	markReadError      error
	markedCallIDs      []string
	markCallsReadError error
}

func (r *fakeRepository) Lines(context.Context) ([]store.LineSummary, error) {
	return []store.LineSummary{{
		ID:          "line-1",
		ICCID:       "iccid-1",
		LineLabel:   "主线路",
		PhoneNumber: "+818000000001",
	}}, nil
}

func (r *fakeRepository) Messages(_ context.Context, query store.MessageQuery) ([]store.Message, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.messageQueries = append(r.messageQueries, query)
	return append([]store.Message(nil), r.messages...), nil
}

func (r *fakeRepository) ContactNameForNumber(context.Context, string) (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.contactLookups++
	return r.contactName, nil
}

func (r *fakeRepository) Calls(context.Context, store.CallQuery) ([]store.Call, error) {
	return append([]store.Call(nil), r.calls...), nil
}

func (r *fakeRepository) RecordingEntries(
	context.Context,
	store.RecordingQuery,
) ([]store.RecordingEntry, error) {
	return append([]store.RecordingEntry(nil), r.recordings...), nil
}

func (r *fakeRepository) MarkMessageThreadReadByLine(
	_ context.Context,
	lineID, peer string,
) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.markedLine = lineID
	r.markedPeer = peer
	return r.markReadError
}

func (r *fakeRepository) MarkMissedCallsReadByIDs(
	_ context.Context,
	callIDs []string,
) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.markedCallIDs = append([]string(nil), callIDs...)
	return r.markCallsReadError
}

func (r *fakeRepository) TelegramNextOffset(context.Context, string) (int64, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.offset, nil
}

func (r *fakeRepository) AdvanceTelegramOffset(_ context.Context, _ string, next int64) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.advanceErrors) > 0 {
		err := r.advanceErrors[0]
		r.advanceErrors = r.advanceErrors[1:]
		return err
	}
	r.offset = next
	return nil
}

func (r *fakeRepository) BindTelegramReply(
	_ context.Context,
	_, _, _ int64,
	binding store.TelegramReplyBinding,
) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.bound = binding
	return nil
}

func (r *fakeRepository) ResolveTelegramReply(
	context.Context,
	int64,
	int64,
	int64,
) (store.TelegramReplyBinding, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.bound, nil
}

func (r *fakeRepository) UpdateTelegramRuntimeStatus(
	_ context.Context,
	_, botUsername, verifiedAt, lastError string,
) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if botUsername != "" {
		r.botUsername = botUsername
	}
	if verifiedAt != "" {
		r.verifiedAt = verifiedAt
	}
	r.lastError = lastError
	return nil
}

func (r *fakeRepository) PendingTelegramNotificationDeliveries(
	_ context.Context,
	unitIDs []string,
	_ int,
) ([]store.TelegramNotificationDelivery, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.pendingUnitQueries = append(r.pendingUnitQueries, append([]string(nil), unitIDs...))
	if r.deliveryStatus != store.NotificationPending ||
		!slices.Contains(unitIDs, r.delivery.UnitID) {
		return []store.TelegramNotificationDelivery{}, nil
	}
	return []store.TelegramNotificationDelivery{r.delivery}, nil
}

func (r *fakeRepository) MarkSendingTelegramNotificationsIndeterminate(context.Context) error {
	return nil
}

func (r *fakeRepository) ClaimTelegramNotificationDelivery(
	_ context.Context,
	_, _, attemptToken string,
) (bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.deliveryStatus != store.NotificationPending {
		return false, nil
	}
	r.deliveryStatus = store.NotificationSending
	r.attemptToken = attemptToken
	return true, nil
}

func (r *fakeRepository) FinishTelegramNotificationDelivery(
	_ context.Context,
	_, _, attemptToken, status, _ string,
) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.attemptToken == attemptToken {
		r.deliveryStatus = status
		close(r.sent)
	}
	return nil
}

type fakeBot struct {
	mu            sync.Mutex
	commands      [][]telegram.BotCommand
	commandErrors []error
	messages      []telegram.SendMessageRequest
	configured    chan struct{}
	pollStarted   chan struct{}
	getMeCalls    int
	getMeErrors   []error
	updateErrors  []error
	updates       []telegram.Update
}

func (b *fakeBot) GetMe(context.Context) (telegram.BotUser, error) {
	b.mu.Lock()
	b.getMeCalls++
	var err error
	if len(b.getMeErrors) > 0 {
		err = b.getMeErrors[0]
		b.getMeErrors = b.getMeErrors[1:]
	}
	b.mu.Unlock()
	if err != nil {
		return telegram.BotUser{}, err
	}
	return telegram.BotUser{
		ID:       100001,
		IsBot:    true,
		Username: "fixture_bot",
	}, nil
}

func (b *fakeBot) SetMyCommands(
	_ context.Context,
	commands []telegram.BotCommand,
) error {
	copied := append([]telegram.BotCommand(nil), commands...)
	b.mu.Lock()
	b.commands = append(b.commands, copied)
	configured := b.configured
	var err error
	if len(b.commandErrors) > 0 {
		err = b.commandErrors[0]
		b.commandErrors = b.commandErrors[1:]
	}
	b.mu.Unlock()
	if configured != nil {
		select {
		case configured <- struct{}{}:
		default:
		}
	}
	return err
}

func (b *fakeBot) SendMessage(
	_ context.Context,
	request telegram.SendMessageRequest,
) (telegram.Message, error) {
	b.mu.Lock()
	b.messages = append(b.messages, request)
	b.mu.Unlock()
	return telegram.Message{
		MessageID: 1,
		Chat:      telegram.Chat{ID: request.ChatID},
	}, nil
}

func (*fakeBot) AnswerCallbackQuery(
	context.Context,
	telegram.AnswerCallbackQueryRequest,
) error {
	return nil
}

func (*fakeBot) EditMessageReplyMarkup(
	context.Context,
	telegram.EditMessageReplyMarkupRequest,
) error {
	return nil
}

func (b *fakeBot) GetUpdates(
	ctx context.Context,
	request telegram.GetUpdatesRequest,
) ([]telegram.Update, error) {
	b.mu.Lock()
	var err error
	if len(b.updateErrors) > 0 {
		err = b.updateErrors[0]
		b.updateErrors = b.updateErrors[1:]
	}
	next := slices.IndexFunc(b.updates, func(update telegram.Update) bool {
		return update.UpdateID >= request.Offset
	})
	b.mu.Unlock()
	if err != nil {
		return nil, err
	}
	if next >= 0 {
		return b.updates[next : next+1], nil
	}
	if b.pollStarted != nil {
		select {
		case b.pollStarted <- struct{}{}:
		default:
		}
	}
	<-ctx.Done()
	return nil, ctx.Err()
}

func (b *fakeBot) getMeCallCount() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.getMeCalls
}

func (b *fakeBot) snapshots() ([][]telegram.BotCommand, []telegram.SendMessageRequest) {
	b.mu.Lock()
	defer b.mu.Unlock()
	commands := make([][]telegram.BotCommand, len(b.commands))
	for index := range b.commands {
		commands[index] = append([]telegram.BotCommand(nil), b.commands[index]...)
	}
	return commands, append([]telegram.SendMessageRequest(nil), b.messages...)
}
