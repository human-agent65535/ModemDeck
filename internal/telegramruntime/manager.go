package telegramruntime

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"slices"
	"sort"
	"time"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/identity"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/store"
	"github.com/human-agent65535/modemdeck/internal/telegram"
	"github.com/human-agent65535/modemdeck/internal/telegramsettings"
)

const (
	runtimeStatusTimeout        = 3 * time.Second
	defaultNotificationEvery    = time.Second
	notificationDeliveryLimit   = 20
	notificationDeliveryTimeout = 15 * time.Second
	defaultAPIRetryAfter        = 30 * time.Second
	retryReconcileBackoff       = 5 * time.Second
	transientRetryInitial       = 5 * time.Second
	transientRetryMax           = 5 * time.Minute
)

type Settings interface {
	List(context.Context) ([]telegramsettings.Unit, error)
	RuntimeConfig(context.Context, string) (telegram.Config, error)
	Changes() <-chan struct{}
}

type BotFactory func(string) (telegram.BotAPI, error)

type Options struct {
	BotFactory        BotFactory
	PollOptions       telegram.PollOptions
	Logger            *slog.Logger
	Now               func() time.Time
	NotificationEvery time.Duration
	RuntimeEvents     runtimeevents.Publisher
}

type Manager struct {
	settings          Settings
	communications    CommunicationService
	repository        Repository
	botFactory        BotFactory
	pollOptions       telegram.PollOptions
	logger            *slog.Logger
	now               func() time.Time
	notificationEvery time.Duration
	runtimeEvents     runtimeevents.Publisher
	commandMenus      map[string][sha256.Size]byte
	transientFailures map[string]int
	unitExits         chan unitExit
}

// unitExit reports a poller that stopped on its own. done identifies the
// runtime it belonged to, so an exit from a replaced runtime is ignored.
type unitExit struct {
	unitID string
	done   chan struct{}
	err    error
}

type unitRuntime struct {
	cancel context.CancelFunc
	// done is closed when polling has stopped, notified when sending
	// notifications has. Only cancel stops the latter.
	done     chan struct{}
	notified chan struct{}
	config   telegram.Config
}

func New(
	settings Settings,
	communications CommunicationService,
	repository Repository,
	options Options,
) (*Manager, error) {
	if settings == nil {
		return nil, errors.New("telegram runtime settings are required")
	}
	if communications == nil {
		return nil, errors.New("telegram runtime communications are required")
	}
	if repository == nil {
		return nil, errors.New("telegram runtime repository is required")
	}
	botFactory := options.BotFactory
	if botFactory == nil {
		botFactory = func(token string) (telegram.BotAPI, error) {
			return telegram.NewClient(token, telegram.ClientOptions{})
		}
	}
	logger := options.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	now := options.Now
	if now == nil {
		now = time.Now
	}
	notificationEvery := options.NotificationEvery
	if notificationEvery <= 0 {
		notificationEvery = defaultNotificationEvery
	}
	return &Manager{
		settings:          settings,
		communications:    communications,
		repository:        repository,
		botFactory:        botFactory,
		pollOptions:       options.PollOptions,
		logger:            logger,
		now:               now,
		notificationEvery: notificationEvery,
		runtimeEvents:     options.RuntimeEvents,
		commandMenus:      make(map[string][sha256.Size]byte),
		transientFailures: make(map[string]int),
		unitExits:         make(chan unitExit),
	}, nil
}

// Run reconciles enabled units once at startup and after committed settings
// or user-access changes. A unit that fails to start, or whose poller stops,
// is started again at a per-unit deadline: Telegram API rate limits at the
// server's deadline, and every other failure with an exponential backoff from
// 5s capped at 5 minutes, without limit. Only invalid settings and tokens that
// Telegram rejects wait for a settings change.
func (m *Manager) Run(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := m.repository.MarkSendingTelegramNotificationsIndeterminate(ctx); err != nil {
		return fmt.Errorf("recover Telegram notification outbox: %w", err)
	}
	retryDeadlines := make(map[string]time.Time)
	runtimes, err := m.reconcile(ctx, nil, retryDeadlines, false)
	if err != nil {
		return err
	}
	defer func() {
		stopRuntimes(runtimes)
	}()

	retryTimer := time.NewTimer(time.Hour)
	if !retryTimer.Stop() {
		<-retryTimer.C
	}
	defer retryTimer.Stop()
	retryEvents := resetRetryTimer(retryTimer, retryDeadlines, m.now())

	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-m.settings.Changes():
			next, err := m.reconcile(ctx, runtimes, retryDeadlines, false)
			if err != nil {
				m.logger.Error("reload Telegram runtime", "error_class", classifyError(err))
			} else {
				runtimes = next
			}
			retryEvents = resetRetryTimer(retryTimer, retryDeadlines, m.now())
		case <-retryEvents:
			next, err := m.reconcile(ctx, runtimes, retryDeadlines, true)
			if err != nil {
				m.logger.Error("retry Telegram runtime", "error_class", classifyError(err))
				postponeDueRetries(retryDeadlines, retryReconcileBackoff, m.now())
			} else {
				runtimes = next
			}
			retryEvents = resetRetryTimer(retryTimer, retryDeadlines, m.now())
		case exit := <-m.unitExits:
			m.handleUnitExit(runtimes, retryDeadlines, exit)
			retryEvents = resetRetryTimer(retryTimer, retryDeadlines, m.now())
		}
	}
}

type desiredUnitRuntime struct {
	id     string
	config telegram.Config
	// configErr is why config could not be loaded.
	configErr error
}

func (m *Manager) reconcile(
	ctx context.Context,
	current map[string]unitRuntime,
	retryDeadlines map[string]time.Time,
	retryOnly bool,
) (map[string]unitRuntime, error) {
	units, err := m.settings.List(ctx)
	if err != nil {
		return current, fmt.Errorf("list Telegram runtime settings: %w", err)
	}
	sort.Slice(units, func(i, j int) bool {
		return units[i].ID < units[j].ID
	})

	knownUnitIDs := make(map[string]struct{}, len(units))
	desiredUnitIDs := make(map[string]struct{}, len(units))
	desired := make([]desiredUnitRuntime, 0, len(units))
	for _, unit := range units {
		knownUnitIDs[unit.ID] = struct{}{}
		if !unit.EffectiveEnabled {
			continue
		}
		config, err := m.settings.RuntimeConfig(ctx, unit.ID)
		desiredUnitIDs[unit.ID] = struct{}{}
		desired = append(desired, desiredUnitRuntime{
			id:        unit.ID,
			config:    cloneTelegramConfig(config),
			configErr: err,
		})
	}

	for unitID := range retryDeadlines {
		if _, exists := desiredUnitIDs[unitID]; !exists {
			delete(retryDeadlines, unitID)
		}
	}
	for unitID := range m.transientFailures {
		if _, exists := desiredUnitIDs[unitID]; !exists {
			delete(m.transientFailures, unitID)
		}
	}
	for unitID := range m.commandMenus {
		if _, exists := knownUnitIDs[unitID]; !exists {
			delete(m.commandMenus, unitID)
		}
	}

	next := make(map[string]unitRuntime, len(desired))
	handledCurrent := make(map[string]struct{}, len(current))
	now := m.now()
	for _, unit := range desired {
		existing, exists := current[unit.id]
		if retryOnly {
			deadline, scheduled := retryDeadlines[unit.id]
			if !scheduled || deadline.After(now) {
				if exists {
					handledCurrent[unit.id] = struct{}{}
					if unitRuntimeActive(existing) {
						next[unit.id] = existing
					} else {
						stopUnitRuntime(existing)
					}
				}
				continue
			}
		}
		if exists {
			handledCurrent[unit.id] = struct{}{}
			if unit.configErr == nil && unitRuntimeActive(existing) &&
				telegramConfigsEqual(existing.config, unit.config) {
				next[unit.id] = existing
				delete(retryDeadlines, unit.id)
				continue
			}
			stopUnitRuntime(existing)
		}

		if !retryOnly {
			delete(retryDeadlines, unit.id)
			delete(m.transientFailures, unit.id)
		}

		runtime, err := m.startUnit(ctx, unit)
		if err != nil {
			m.recordFailure(unit.id, err)
			m.scheduleRetry(unit.id, err, retryDeadlines)
			continue
		}
		delete(retryDeadlines, unit.id)
		delete(m.transientFailures, unit.id)
		next[unit.id] = runtime
	}
	for unitID, runtime := range current {
		if _, handled := handledCurrent[unitID]; handled {
			continue
		}
		stopUnitRuntime(runtime)
	}
	return next, nil
}

func (m *Manager) startUnit(parent context.Context, unit desiredUnitRuntime) (unitRuntime, error) {
	if unit.configErr != nil {
		return unitRuntime{}, fmt.Errorf("load Telegram runtime config: %w", unit.configErr)
	}
	unitID, config := unit.id, unit.config
	runtimeParent := parent
	if config.Principal != nil {
		runtimeParent = auth.ContextWithPrincipal(parent, *config.Principal)
	}
	bot, err := m.botFactory(config.BotToken)
	if err != nil {
		return unitRuntime{}, err
	}
	dependencies := adapters{
		communications:              m.communications,
		repository:                  m.repository,
		runtimeEvents:               m.runtimeEvents,
		resolveContacts:             config.ResolveContacts,
		contactResolutionConfigured: true,
	}
	service, err := telegram.NewService(config, telegram.Dependencies{
		Bot:       bot,
		Lines:     dependencies,
		SMS:       dependencies,
		Calls:     dependencies,
		SMSSender: dependencies,
		Replies:   dependencies,
		Read:      dependencies,
		CallRead:  dependencies,
		Observer: telegram.ObserverFunc(func(_ context.Context, event telegram.Event) {
			m.logger.Info(
				"Telegram runtime event",
				"kind", event.Kind,
				"operation", event.Operation,
				"error_class", event.ErrorClass,
			)
		}),
	})
	if err != nil {
		return unitRuntime{}, err
	}
	verifyContext, verifyCancel := context.WithTimeout(runtimeParent, 10*time.Second)
	tokenFingerprint := sha256.Sum256([]byte(config.BotToken))
	registeredFingerprint, commandsRegistered := m.commandMenus[unitID]
	var user telegram.BotUser
	if commandsRegistered && registeredFingerprint == tokenFingerprint {
		user, err = service.VerifyBot(verifyContext)
	} else {
		user, err = service.InitializeBot(verifyContext)
		if err == nil {
			m.commandMenus[unitID] = tokenFingerprint
		}
	}
	verifyCancel()
	if err != nil {
		return unitRuntime{}, err
	}
	statusContext, statusCancel := context.WithTimeout(context.WithoutCancel(parent), runtimeStatusTimeout)
	err = m.repository.UpdateTelegramRuntimeStatus(
		statusContext,
		unitID,
		user.Username,
		m.now().UTC().Format(time.RFC3339Nano),
		"",
	)
	statusCancel()
	if err != nil {
		return unitRuntime{}, err
	}

	poller, err := telegram.NewPoller(
		bot,
		service,
		checkpoint{unitID: unitID, repository: m.repository},
		telegram.ObserverFunc(func(_ context.Context, event telegram.Event) {
			m.logger.Info(
				"Telegram polling event",
				"kind", event.Kind,
				"operation", event.Operation,
				"error_class", event.ErrorClass,
			)
		}),
		m.pollOptions,
	)
	if err != nil {
		return unitRuntime{}, err
	}

	unitContext, cancel := context.WithCancel(runtimeParent)
	done := make(chan struct{})
	go func() {
		defer close(done)
		err := poller.Run(unitContext)
		if err == nil || errors.Is(err, context.Canceled) || unitContext.Err() != nil {
			return
		}
		m.recordFailure(unitID, err)
		select {
		case m.unitExits <- unitExit{unitID: unitID, done: done, err: err}:
		case <-unitContext.Done():
		}
	}()
	notified := make(chan struct{})
	go func() {
		defer close(notified)
		m.sendNotifications(runtimeParent, unitContext.Done(), unitID, service, config.ResolveContacts)
	}()
	return unitRuntime{
		cancel:   cancel,
		done:     done,
		notified: notified,
		config:   cloneTelegramConfig(config),
	}, nil
}

func (m *Manager) recordFailure(unitID string, err error) {
	errorClass := classifyError(err)
	statusContext, cancel := context.WithTimeout(context.Background(), runtimeStatusTimeout)
	defer cancel()
	if statusErr := m.repository.UpdateTelegramRuntimeStatus(
		statusContext,
		unitID,
		"",
		"",
		errorClass,
	); statusErr != nil {
		m.logger.Error("record Telegram runtime status", "error_class", classifyError(statusErr))
	}
	logFields := []any{"error_class", errorClass}
	var operationError *telegram.OperationError
	if errors.As(err, &operationError) {
		logFields = append(logFields, "operation", operationError.Operation)
	}
	var apiError *telegram.APIError
	if errors.As(err, &apiError) {
		logFields = append(logFields, "api_code", apiError.Code)
		if apiError.RetryAfter > 0 {
			logFields = append(
				logFields,
				"retry_after_seconds",
				int64(apiError.RetryAfter/time.Second),
			)
		}
	}
	m.logger.Warn("Telegram unit stopped", logFields...)
}

// handleUnitExit schedules a restart for a unit whose current poller stopped
// with err. The stopped runtime stays in runtimes until that restart.
func (m *Manager) handleUnitExit(
	runtimes map[string]unitRuntime,
	retryDeadlines map[string]time.Time,
	exit unitExit,
) {
	runtime, exists := runtimes[exit.unitID]
	if !exists || runtime.done != exit.done {
		return
	}
	m.scheduleRetry(exit.unitID, exit.err, retryDeadlines)
}

// scheduleRetry sets when a unit that failed with err is started again, or
// clears it when only a settings change can fix the failure.
func (m *Manager) scheduleRetry(
	unitID string,
	err error,
	retryDeadlines map[string]time.Time,
) {
	if delay, retry := telegramAPIRetryDelay(err); retry {
		retryDeadlines[unitID] = m.now().Add(delay)
		return
	}
	if telegram.NeedsNewSettings(err) {
		delete(retryDeadlines, unitID)
		delete(m.transientFailures, unitID)
		return
	}
	m.transientFailures[unitID]++
	retryDeadlines[unitID] = m.now().Add(transientRetryDelay(m.transientFailures[unitID]))
}

// transientRetryDelay is the wait before the given consecutive transient
// failure's restart: 5s, doubling, capped at transientRetryMax.
func transientRetryDelay(failures int) time.Duration {
	delay := transientRetryInitial
	for step := 1; step < failures && delay < transientRetryMax; step++ {
		delay *= 2
	}
	return min(delay, transientRetryMax)
}

func telegramAPIRetryDelay(err error) (time.Duration, bool) {
	var apiError *telegram.APIError
	if !errors.As(err, &apiError) || apiError.Code != 429 {
		return 0, false
	}
	if asked, ok := telegram.ServerRetryAfter(err); ok {
		return asked, true
	}
	return defaultAPIRetryAfter, true
}

func resetRetryTimer(
	timer *time.Timer,
	deadlines map[string]time.Time,
	now time.Time,
) <-chan time.Time {
	if !timer.Stop() {
		select {
		case <-timer.C:
		default:
		}
	}
	deadline, exists := earliestRetryDeadline(deadlines)
	if !exists {
		return nil
	}
	delay := deadline.Sub(now)
	if delay < 0 {
		delay = 0
	}
	timer.Reset(delay)
	return timer.C
}

func earliestRetryDeadline(deadlines map[string]time.Time) (time.Time, bool) {
	var earliest time.Time
	for _, deadline := range deadlines {
		if earliest.IsZero() || deadline.Before(earliest) {
			earliest = deadline
		}
	}
	return earliest, !earliest.IsZero()
}

func postponeDueRetries(deadlines map[string]time.Time, delay time.Duration, now time.Time) {
	next := now.Add(delay)
	for unitID, deadline := range deadlines {
		if !deadline.After(now) {
			deadlines[unitID] = next
		}
	}
}

func telegramConfigsEqual(left, right telegram.Config) bool {
	return left.Enabled == right.Enabled &&
		left.BotToken == right.BotToken &&
		left.ChatID == right.ChatID &&
		left.AdminID == right.AdminID &&
		left.LineScopeMode == right.LineScopeMode &&
		left.ResolveContacts == right.ResolveContacts &&
		left.Notifications == right.Notifications &&
		slices.Equal(left.LineScopes, right.LineScopes) &&
		telegramPrincipalsEqual(left.Principal, right.Principal)
}

func telegramPrincipalsEqual(left, right *auth.Principal) bool {
	if left == nil || right == nil {
		return left == nil && right == nil
	}
	return left.UserID == right.UserID &&
		left.Username == right.Username &&
		left.Role == right.Role &&
		left.ProfileContactID == right.ProfileContactID &&
		slices.Equal(left.AllowedLineIDs, right.AllowedLineIDs)
}

func cloneTelegramConfig(config telegram.Config) telegram.Config {
	config.LineScopes = slices.Clone(config.LineScopes)
	if config.Principal != nil {
		principal := config.Principal.Copy()
		config.Principal = &principal
	}
	return config
}

func unitRuntimeActive(runtime unitRuntime) bool {
	select {
	case <-runtime.done:
		return false
	default:
		return true
	}
}

func stopUnitRuntime(runtime unitRuntime) {
	runtime.cancel()
	<-runtime.done
	<-runtime.notified
}

func stopRuntimes(runtimes map[string]unitRuntime) {
	for _, runtime := range runtimes {
		runtime.cancel()
	}
	for _, runtime := range runtimes {
		stopUnitRuntime(runtime)
	}
}

func classifyError(err error) string {
	if err == nil {
		return ""
	}
	var operationError *telegram.OperationError
	var apiError *telegram.APIError
	var transportError *telegram.TransportError
	var protocolError *telegram.ProtocolError
	var pollingError *telegram.PollingError
	switch {
	case errors.As(err, &operationError):
		return operationError.Kind
	case errors.As(err, &apiError):
		return "telegram_api"
	case errors.As(err, &transportError):
		return "transport"
	case errors.As(err, &protocolError):
		return "protocol"
	case errors.As(err, &pollingError):
		return "polling"
	default:
		return "dependency"
	}
}

// sendNotifications sends the unit's queued notifications until stop is
// closed. One that is being sent by then is still finished.
func (m *Manager) sendNotifications(
	ctx context.Context,
	stop <-chan struct{},
	unitID string,
	service *telegram.Service,
	resolveContacts bool,
) {
	timer := time.NewTimer(m.notificationEvery)
	defer timer.Stop()
	for {
		select {
		case <-stop:
			return
		case <-timer.C:
		}
		wait, err := m.dispatchNotifications(ctx, stop, unitID, service, resolveContacts)
		if err != nil {
			m.logger.Error("dispatch Telegram notifications", "error_class", classifyError(err))
		}
		timer.Reset(max(wait, m.notificationEvery))
	}
}

// dispatchNotifications returns how long to wait after Telegram could not take
// a notification for now.
func (m *Manager) dispatchNotifications(
	ctx context.Context,
	stop <-chan struct{},
	unitID string,
	service *telegram.Service,
	resolveContacts bool,
) (time.Duration, error) {
	deliveries, err := m.repository.PendingTelegramNotificationDeliveries(
		ctx,
		[]string{unitID},
		notificationDeliveryLimit,
	)
	if err != nil {
		return 0, err
	}
	for _, delivery := range deliveries {
		select {
		case <-stop:
			return 0, nil
		default:
		}
		attemptToken, err := identity.New("")
		if err != nil {
			return 0, err
		}
		claimed, err := m.repository.ClaimTelegramNotificationDelivery(
			ctx,
			delivery.EventKey,
			delivery.UnitID,
			attemptToken,
		)
		if err != nil {
			return 0, err
		}
		if !claimed {
			continue
		}

		deliveryContext, cancel := context.WithTimeout(ctx, notificationDeliveryTimeout)
		deliveryErr := notify(
			deliveryContext,
			service,
			m.repository,
			resolveContacts,
			delivery,
		)
		cancel()
		status, wait := notificationOutcome(deliveryErr)
		errorClass := classifyError(deliveryErr)
		finishContext, finishCancel := context.WithTimeout(context.WithoutCancel(ctx), runtimeStatusTimeout)
		finishErr := m.repository.FinishTelegramNotificationDelivery(
			finishContext,
			delivery.EventKey,
			delivery.UnitID,
			attemptToken,
			status,
			errorClass,
		)
		finishCancel()
		if finishErr != nil {
			return 0, finishErr
		}
		if deliveryErr != nil {
			m.logger.Warn(
				"Telegram notification not confirmed",
				"status", status,
				"error_class", errorClass,
			)
		}
		if status == store.NotificationPending {
			return wait, nil
		}
	}
	return 0, nil
}

func notify(
	ctx context.Context,
	service *telegram.Service,
	repository Repository,
	resolveContacts bool,
	delivery store.TelegramNotificationDelivery,
) error {
	contactName := ""
	if resolveContacts {
		if resolver, ok := repository.(contactNameRepository); ok {
			var err error
			contactName, err = resolver.ContactNameForNumber(ctx, delivery.Peer)
			if err != nil {
				return err
			}
		}
	}
	switch delivery.EventType {
	case store.NotificationIncomingSMS:
		return service.NotifyIncomingSMS(ctx, telegram.IncomingSMS{
			MessageID:   delivery.ResourceID,
			LineID:      delivery.LineID,
			From:        delivery.Peer,
			ContactName: contactName,
			Body:        delivery.Body,
			ReceivedAt:  delivery.OccurredAt,
		})
	case store.NotificationMissedCall:
		return service.NotifyMissedCall(ctx, telegram.MissedCall{
			CallID:      delivery.ResourceID,
			LineID:      delivery.LineID,
			From:        delivery.Peer,
			ContactName: contactName,
			CalledAt:    delivery.OccurredAt,
		})
	default:
		return fmt.Errorf("unsupported Telegram notification event type")
	}
}

// notificationOutcome returns the status of a notification after an attempt to
// send it. It stays queued, to be sent after wait, when Telegram did not take
// it. If the answer is missing, Telegram may have it, so it is not sent again.
func notificationOutcome(err error) (status string, wait time.Duration) {
	if err == nil {
		return store.NotificationSent, 0
	}
	if delay, limited := telegramAPIRetryDelay(err); limited {
		return store.NotificationPending, delay
	}
	var transportError *telegram.TransportError
	var apiError *telegram.APIError
	var statusError *telegram.HTTPStatusError
	var capabilityError *telegram.CapabilityUnavailableError
	switch {
	case errors.As(err, &transportError) && transportError.Unsent,
		errors.As(err, &apiError) && apiError.Code >= 500,
		errors.As(err, &statusError) && statusError.StatusCode >= 500:
		return store.NotificationPending, transientRetryInitial
	case errors.As(err, &apiError) && apiError.Code >= 400:
		return store.NotificationFailed, 0
	case errors.As(err, &capabilityError):
		return store.NotificationFailed, 0
	default:
		return store.NotificationIndeterminate, 0
	}
}
