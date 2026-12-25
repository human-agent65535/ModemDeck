package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/human-agent65535/modemdeck/internal/agentclient"
	"github.com/human-agent65535/modemdeck/internal/agentmedia"
	"github.com/human-agent65535/modemdeck/internal/applepush"
	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/callevents"
	"github.com/human-agent65535/modemdeck/internal/calllease"
	"github.com/human-agent65535/modemdeck/internal/callmedia"
	"github.com/human-agent65535/modemdeck/internal/calltest"
	"github.com/human-agent65535/modemdeck/internal/communication"
	"github.com/human-agent65535/modemdeck/internal/diagnostics"
	"github.com/human-agent65535/modemdeck/internal/httpapi"
	"github.com/human-agent65535/modemdeck/internal/mediaapp"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/mobilepairing"
	"github.com/human-agent65535/modemdeck/internal/networkruntime"
	"github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/recording"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/secretbox"
	"github.com/human-agent65535/modemdeck/internal/store"
	"github.com/human-agent65535/modemdeck/internal/telegramruntime"
	"github.com/human-agent65535/modemdeck/internal/telegramsettings"
	"github.com/human-agent65535/modemdeck/internal/tlsmanager"
	"github.com/human-agent65535/modemdeck/internal/updatecheck"
	"github.com/human-agent65535/modemdeck/internal/updaterclient"
)

const hostAgentRequestTimeout = 15 * time.Second

var version = "dev"

func main() {
	if len(os.Args) > 1 && os.Args[1] == resetAdminPasswordCommand {
		if err := resetAdminPassword(context.Background(), os.Args[2:], os.Stdout); err != nil {
			fmt.Fprintln(os.Stderr, "modemdeck: "+err.Error())
			os.Exit(1)
		}
		return
	}
	logBuffer := diagnostics.NewLogBuffer(diagnostics.DefaultLogCapacity)
	logger := slog.New(logBuffer.Handler(slog.NewJSONHandler(os.Stdout, nil)))
	secureCookiesDefault, err := environmentBool("MODEMDECK_SECURE_COOKIES", true)
	if err != nil {
		logger.Error("invalid authentication configuration", "error", err)
		os.Exit(1)
	}
	listenAddress := flag.String(
		"listen",
		environmentOrDefault("MODEMDECK_LISTEN_ADDRESS", ":8080"),
		"HTTP listen address",
	)
	databasePath := databasePathFlag(flag.CommandLine)
	agentSocketPath := flag.String("agent-socket", environmentOrDefault("MODEMDECK_AGENT_SOCKET", "/run/modemdeck/agent.sock"), "ModemDeck host agent Unix socket")
	settingsKeyFile := flag.String("settings-key-file", os.Getenv("MODEMDECK_SETTINGS_KEY_FILE"), "path to the 32-byte settings encryption key")
	setupCodeFile := flag.String("setup-code-file", os.Getenv("MODEMDECK_SETUP_CODE_FILE"), "path to the one-time first administrator setup code")
	recordingsPath := flag.String("recordings", environmentOrDefault("MODEMDECK_RECORDINGS_PATH", "/data/recordings"), "call recording directory")
	tlsDirectory := flag.String(
		"tls-directory",
		environmentOrDefault("MODEMDECK_TLS_DIRECTORY", "/var/lib/modemdeck/tls"),
		"Web TLS certificate state directory",
	)
	tlsHosts := flag.String(
		"tls-hosts",
		environmentOrDefault("MODEMDECK_TLS_HOSTS", "localhost,127.0.0.1,::1"),
		"comma-separated DNS names and IP addresses for automatic Web certificates",
	)
	secureCookies := flag.Bool(
		"secure-cookies",
		secureCookiesDefault,
		"mark authentication cookies for the Cloudflare HTTPS client",
	)
	flag.Parse()
	if flag.NArg() > 0 {
		fmt.Fprintf(os.Stderr, "modemdeck: unknown command %q\n", flag.Arg(0))
		os.Exit(2)
	}

	settingsSecrets, err := secretbox.OpenFile(*settingsKeyFile)
	if err != nil {
		logger.Error("load settings encryption key", "error", err)
		os.Exit(1)
	}
	if err := run(
		logger,
		*listenAddress,
		*databasePath,
		*agentSocketPath,
		*recordingsPath,
		*tlsDirectory,
		parseCommaSeparatedList(*tlsHosts),
		*secureCookies,
		settingsSecrets,
		*setupCodeFile,
		logBuffer,
	); err != nil {
		logger.Error("ModemDeck stopped", "error", err)
		os.Exit(1)
	}
}

func run(
	logger *slog.Logger,
	listenAddress, databasePath, agentSocketPath, recordingsPath string,
	tlsDirectory string,
	tlsHosts []string,
	secureCookies bool,
	settingsSecrets *secretbox.Box,
	setupCodeFile string,
	logBuffer *diagnostics.LogBuffer,
) error {
	ctx := context.Background()
	tlsCertificates, err := tlsmanager.Open(tlsmanager.Config{
		Directory: tlsDirectory,
		Hosts:     tlsHosts,
	})
	if err != nil {
		return fmt.Errorf("open Web TLS certificate manager: %w", err)
	}
	cloudflareOriginTLS, err := tlsmanager.OpenCloudflareOrigin(
		tlsmanager.CloudflareOriginConfig{Directory: tlsDirectory},
	)
	if err != nil {
		return fmt.Errorf("open Cloudflare origin TLS certificate manager: %w", err)
	}
	cloudflareOriginActivator, err := newCloudflareOriginTLSActivator(
		os.Getenv("MODEMDECK_CLOUDFLARE_ORIGIN_PROBE_URLS"),
	)
	if err != nil {
		return fmt.Errorf("configure Cloudflare origin TLS activation: %w", err)
	}
	cloudflareGateway, err := mobilepairing.NewCloudflareGateway(
		os.Getenv("MODEMDECK_CLOUDFLARE_READY_URL"),
	)
	if err != nil {
		return fmt.Errorf("configure Cloudflare Tunnel: %w", err)
	}
	db, err := database.Open(ctx, database.Config{
		TargetPath: databasePath,
	})
	if err != nil {
		return fmt.Errorf("open database: %w", err)
	}

	repository, err := store.New(db)
	if err != nil {
		_ = db.Close()
		return fmt.Errorf("create store: %w", err)
	}
	if err := repository.RecoverInterruptedCommunicationOperations(ctx); err != nil {
		_ = db.Close()
		return fmt.Errorf("recover interrupted communication operations: %w", err)
	}
	authenticator, err := auth.NewService(repository, auth.WithLogger(logger))
	if err != nil {
		_ = db.Close()
		return fmt.Errorf("create authentication service: %w", err)
	}
	agent, err := agentclient.New(agentSocketPath, hostAgentRequestTimeout)
	if err != nil {
		_ = db.Close()
		return fmt.Errorf("create host agent client: %w", err)
	}
	defer agent.CloseIdleConnections()
	messageEvents := messageevents.NewBuffer(messageevents.DefaultCapacity)
	callEvents := callevents.NewBuffer(callevents.DefaultCapacity)
	runtimeEvents := runtimeevents.NewHub()
	communications, err := communication.New(agent, repository, messageEvents)
	if err != nil {
		_ = db.Close()
		return fmt.Errorf("create communication service: %w", err)
	}
	communications.SetLogger(logger.With("component", "communications"))
	if err := communications.SetRuntimeEventPublisher(runtimeEvents); err != nil {
		_ = db.Close()
		return fmt.Errorf("configure communication runtime events: %w", err)
	}
	if err := communications.SetCallEventPublisher(callEvents); err != nil {
		_ = db.Close()
		return fmt.Errorf("configure call events: %w", err)
	}
	var applePush applePushService
	applePushConfig, applePushConfigured, err := applepush.LoadConfigFromEnvironment()
	if err != nil {
		_ = db.Close()
		return fmt.Errorf("configure Apple push delivery: %w", err)
	}
	if applePushConfigured {
		applePushClient, clientErr := applepush.NewClient(applePushConfig, applepush.ClientOptions{})
		if clientErr != nil {
			_ = db.Close()
			return fmt.Errorf("create Apple push client: %w", clientErr)
		}
		applePush, err = applepush.NewRuntime(
			repository,
			applePushClient,
			messageEvents,
			callEvents,
			applepush.Options{Logger: logger.With("component", "apple_push")},
		)
		if err != nil {
			_ = db.Close()
			return fmt.Errorf("create Apple push runtime: %w", err)
		}
		logger.Info("Apple push delivery enabled", "component", "apple_push")
	} else {
		logger.Info("Apple push delivery disabled", "component", "apple_push")
	}
	mediaOpener, err := agentmedia.New(agentSocketPath, repository, agentmedia.Options{})
	if err != nil {
		_ = db.Close()
		return fmt.Errorf("create host media opener: %w", err)
	}
	mediaRuntime, err := mediaapp.NewRuntime(mediaapp.RuntimeOptions{
		Calls: repository, Refresher: communications, Controller: communications,
		EndpointOpener: mediaOpener,
		OnAudioStats:   callmedia.AudioStatsLogger(logger),
		LeaseOptions: calllease.Options{Report: func(err error) {
			logger.Warn("call ownership cleanup failed", "component", "calls", "error", err)
		}},
	})
	if err != nil {
		_ = db.Close()
		return fmt.Errorf("create call media runtime: %w", err)
	}
	callLeases, mediaCore, callMedia := mediaRuntime.Leases, mediaRuntime.Core, mediaRuntime.Media
	recordings, err := recording.New(repository, mediaCore, recording.Options{
		RootDirectory: recordingsPath,
		OnChange: func() {
			runtimeEvents.Publish(runtimeevents.Change{
				Durable:  true,
				Sections: runtimeevents.SectionCalls,
			})
		},
		Report: func(err error) {
			logger.Warn("call recording worker failed", "component", "recording", "error", err)
		},
	})
	if err != nil {
		_ = mediaCore.Close(context.Background())
		_ = db.Close()
		return fmt.Errorf("create call recording service: %w", err)
	}
	if err := recordings.Recover(ctx); err != nil {
		_ = recordings.Close(context.Background())
		_ = mediaCore.Close(context.Background())
		_ = db.Close()
		return fmt.Errorf("recover call recordings: %w", err)
	}
	callLifecycle, err := mediaRuntime.Lifecycle(recordings)
	if err != nil {
		_ = recordings.Close(context.Background())
		_ = mediaCore.Close(context.Background())
		_ = db.Close()
		return fmt.Errorf("create call lifecycle coordinator: %w", err)
	}
	if err := communications.SetCallLifecycleObserver(callLifecycle); err != nil {
		_ = recordings.Close(context.Background())
		_ = mediaCore.Close(context.Background())
		_ = db.Close()
		return fmt.Errorf("configure call media lifecycle: %w", err)
	}
	telegramSettings, err := telegramsettings.New(repository, settingsSecrets)
	if err != nil {
		_ = recordings.Close(context.Background())
		_ = mediaCore.Close(context.Background())
		_ = db.Close()
		return fmt.Errorf("create Telegram settings service: %w", err)
	}
	telegramRuntime, err := telegramruntime.New(
		telegramSettings,
		communications,
		repository,
		telegramruntime.Options{
			Logger:        logger.With("component", "telegram"),
			RuntimeEvents: runtimeEvents,
		},
	)
	if err != nil {
		_ = recordings.Close(context.Background())
		_ = mediaCore.Close(context.Background())
		_ = db.Close()
		return fmt.Errorf("create Telegram runtime: %w", err)
	}
	networkRuntime, err := networkruntime.New(
		repository,
		settingsSecrets,
		agent,
		networkruntime.Options{
			RuntimeEvents: runtimeEvents,
			Report: func(err error) {
				logger.Warn("network runtime synchronization failed", "component", "network", "error", err)
			},
		},
	)
	if err != nil {
		_ = recordings.Close(context.Background())
		_ = mediaCore.Close(context.Background())
		_ = db.Close()
		return fmt.Errorf("create network runtime: %w", err)
	}
	var updateChecker httpapi.UpdateChecker = updatecheck.New(updatecheck.Options{CurrentVersion: version})
	var updateManager httpapi.UpdateManager
	if updaterURL := strings.TrimSpace(os.Getenv("MODEMDECK_UPDATER_URL")); updaterURL != "" {
		tokenFile := strings.TrimSpace(os.Getenv("MODEMDECK_UPDATER_TOKEN_FILE"))
		token, tokenErr := os.ReadFile(tokenFile)
		if tokenErr != nil {
			logger.Warn("automatic software updates unavailable", "component", "updates", "error", tokenErr)
		} else if client, clientErr := updaterclient.New(updaterclient.Options{
			BaseURL:        updaterURL,
			CurrentVersion: version,
			Token:          strings.TrimSpace(string(token)),
		}); clientErr != nil {
			logger.Warn("automatic software updates unavailable", "component", "updates", "error", clientErr)
		} else {
			updateChecker = client
			updateManager = client
		}
	}
	callTests := calltest.New(applePush, logger.With("component", "call_test"))
	defer callTests.Close()
	api, err := httpapi.New(repository, httpapi.Options{
		Communications:       communications,
		DeviceConfigurations: communications,
		LineServices:         communications,
		CallPolicies:         communications,
		MessagePolicies:      communications,
		CallMedia:            callMedia,
		CallLeases:           callLeases,
		Recording:            recordings,
		Network:              networkRuntime,
		TelegramSettings:     telegramSettings,
		TLSSettings:          tlsSettingsService{manager: tlsCertificates},
		CloudflareOriginTLS: &cloudflareOriginTLSService{
			manager:    cloudflareOriginTLS,
			cloudflare: cloudflareGateway,
			activate:   cloudflareOriginActivator,
		},
		MobilePairing:      cloudflareGateway,
		IOSCallTests:       applePush,
		CallTests:          callTests,
		MessageBadgeSync:   applePush,
		CallFollowers:      applePush,
		Authenticator:      authenticator,
		SetupCodeFile:      setupCodeFile,
		SecureCookies:      secureCookies,
		Logger:             logger.With("component", "http"),
		DiagnosticLogs:     logBuffer,
		MessageEvents:      messageEvents,
		RuntimeEvents:      runtimeEvents,
		UpdateChecker:      updateChecker,
		UpdateManager:      updateManager,
		ApplicationVersion: version,
	})
	if err != nil {
		_ = recordings.Close(context.Background())
		_ = mediaCore.Close(context.Background())
		_ = db.Close()
		return fmt.Errorf("create HTTP API: %w", err)
	}

	signals, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	tlsMaintenanceDone := make(chan struct{})
	go func() {
		defer close(tlsMaintenanceDone)
		maintainTLSCertificates(signals, tlsCertificates, logger)
	}()
	oldRecordsDone := make(chan struct{})
	go func() {
		defer close(oldRecordsDone)
		purgeOldRecords(signals, repository, logger)
	}()
	var applePushDone chan struct{}
	if applePush != nil {
		applePushDone = make(chan struct{})
		applePushReady := make(chan struct{})
		go func() {
			defer close(applePushDone)
			applePush.RunReady(signals, applePushReady)
		}()
		<-applePushReady
	}
	syncDone := make(chan struct{})
	go func() {
		defer close(syncDone)
		communications.Run(signals, 30*time.Second, func(err error) {
			logger.Warn("hardware snapshot unavailable", "component", "communications", "error", err)
		})
	}()
	agentLogsDone := make(chan struct{})
	go func() {
		defer close(agentLogsDone)
		mirrorAgentDiagnosticLogs(
			signals,
			agent,
			logBuffer,
			logger.With("component", "diagnostics"),
		)
	}()
	callLeaseDone := make(chan struct{})
	go func() {
		defer close(callLeaseDone)
		callLeases.Run(signals)
	}()
	telegramDone := make(chan error, 1)
	go func() {
		telegramDone <- telegramRuntime.Run(signals)
	}()
	networkDone := make(chan error, 1)
	go func() {
		networkDone <- networkRuntime.Run(signals)
	}()
	server := newHTTPServer(listenAddress, api)
	serverErrors := make(chan error, 1)
	go func() {
		logger.Info(
			"ModemDeck HTTP origin started",
			"component",
			"http",
			"address",
			listenAddress,
		)
		serverErrors <- server.ListenAndServe()
	}()
	cloudflareDone := make(chan struct{})
	go func() {
		defer close(cloudflareDone)
		cloudflareGateway.Run(signals)
	}()

	var runErr error
	serverStopped := false
	telegramStopped := false
	networkStopped := false
	select {
	case <-signals.Done():
	case serveErr := <-serverErrors:
		serverStopped = true
		if !errors.Is(serveErr, http.ErrServerClosed) {
			runErr = fmt.Errorf("serve HTTP: %w", serveErr)
		}
	case telegramErr := <-telegramDone:
		telegramStopped = true
		if telegramErr != nil && !errors.Is(telegramErr, context.Canceled) {
			runErr = fmt.Errorf("run Telegram runtime: %w", telegramErr)
		}
	case networkErr := <-networkDone:
		networkStopped = true
		if networkErr != nil && !errors.Is(networkErr, context.Canceled) {
			runErr = fmt.Errorf("run network runtime: %w", networkErr)
		}
	}
	stop()
	if !serverStopped {
		shutdownContext, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		shutdownErr := server.Shutdown(shutdownContext)
		cancel()
		if shutdownErr != nil {
			_ = server.Close()
			runErr = errors.Join(runErr, fmt.Errorf("shut down HTTP server: %w", shutdownErr))
		}
		serveErr := <-serverErrors
		if !errors.Is(serveErr, http.ErrServerClosed) {
			runErr = errors.Join(runErr, fmt.Errorf("serve HTTP: %w", serveErr))
		}
	}
	<-syncDone
	if applePushDone != nil {
		<-applePushDone
	}
	<-agentLogsDone
	<-callLeaseDone
	<-tlsMaintenanceDone
	<-oldRecordsDone
	<-cloudflareDone
	if !telegramStopped {
		telegramErr := <-telegramDone
		if telegramErr != nil && !errors.Is(telegramErr, context.Canceled) {
			runErr = errors.Join(runErr, fmt.Errorf("stop Telegram runtime: %w", telegramErr))
		}
	}
	if !networkStopped {
		networkErr := <-networkDone
		if networkErr != nil && !errors.Is(networkErr, context.Canceled) {
			runErr = errors.Join(runErr, fmt.Errorf("stop network runtime: %w", networkErr))
		}
	}
	mediaCloseContext, mediaCloseCancel := context.WithTimeout(context.Background(), 5*time.Second)
	if err := recordings.Close(mediaCloseContext); err != nil {
		runErr = errors.Join(runErr, fmt.Errorf("close call recording service: %w", err))
	}
	if err := callMedia.Close(mediaCloseContext); err != nil {
		runErr = errors.Join(runErr, fmt.Errorf("close call media: %w", err))
	}
	mediaCloseCancel()
	if err := database.CloseWithTimeout(db, 5*time.Second); err != nil {
		runErr = errors.Join(runErr, err)
	}
	return runErr
}

func databasePathFlag(flags *flag.FlagSet) *string {
	return flags.String(
		"database",
		environmentOrDefault("MODEMDECK_DATABASE_PATH", database.DefaultPath),
		"ModemDeck SQLite database path",
	)
}

func environmentOrDefault(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

func parseCommaSeparatedList(value string) []string {
	parts := strings.Split(value, ",")
	values := make([]string, 0, len(parts))
	for _, part := range parts {
		if trimmed := strings.TrimSpace(part); trimmed != "" {
			values = append(values, trimmed)
		}
	}
	return values
}

// applePushService is nil when Apple push is not configured. The consumers take
// interfaces and test them for nil, which a nil *applepush.Runtime would pass.
type applePushService interface {
	RunReady(context.Context, chan<- struct{})
	calltest.PushSender
	httpapi.IOSCallTestService
	httpapi.MessageBadgeSyncService
	httpapi.CallFollowerService
}

const oldRecordRetention = 90 * 24 * time.Hour

func purgeOldRecords(
	ctx context.Context,
	repository interface {
		PurgeOldRecords(context.Context, time.Time) error
	},
	logger *slog.Logger,
) {
	ticker := time.NewTicker(24 * time.Hour)
	defer ticker.Stop()
	for {
		if err := repository.PurgeOldRecords(ctx, time.Now().Add(-oldRecordRetention)); err != nil && ctx.Err() == nil {
			logger.Warn("old notification and command records were not removed", "component", "store", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func maintainTLSCertificates(
	ctx context.Context,
	manager *tlsmanager.Manager,
	logger *slog.Logger,
) {
	ticker := time.NewTicker(time.Hour)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if _, err := manager.TLSConfig().GetCertificate(nil); err != nil {
				logger.Warn(
					"Web TLS certificate maintenance failed",
					"component",
					"tls",
					"error",
					err,
				)
			}
		}
	}
}

// streamingHandler serves the API and can end its long-lived event streams.
type streamingHandler interface {
	http.Handler
	CloseStreams()
}

// newHTTPServer ends event streams when Shutdown starts, so connected clients
// do not hold Shutdown open while ordinary requests finish gracefully.
func newHTTPServer(address string, handler streamingHandler) *http.Server {
	server := &http.Server{
		Addr:              address,
		Handler:           handler,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       90 * time.Second,
	}
	server.RegisterOnShutdown(handler.CloseStreams)
	return server
}
