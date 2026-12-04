package main

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/human-agent65535/modemdeck/internal/ota"
	"github.com/human-agent65535/modemdeck/internal/updatecheck"
)

func TestDeploymentReleaseCheckerReloadsInstalledVersion(t *testing.T) {
	t.Parallel()
	installedVersionPath := filepath.Join(t.TempDir(), "installed-version")
	if err := os.WriteFile(installedVersionPath, []byte("v1.9.5\n"), 0o600); err != nil {
		t.Fatalf("write installed version: %v", err)
	}
	checker := newDeploymentReleaseChecker(installedVersionPath, "v1.9.3")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	checker.Check(ctx)
	if checker.currentVersion != "v1.9.5" {
		t.Fatalf("current version = %q", checker.currentVersion)
	}
	if err := os.WriteFile(installedVersionPath, []byte("v1.9.6\n"), 0o600); err != nil {
		t.Fatalf("update installed version: %v", err)
	}
	checker.Check(ctx)
	if checker.currentVersion != "v1.9.6" {
		t.Fatalf("reloaded current version = %q", checker.currentVersion)
	}
}

func TestNewServerFailsOperationLeftRunningByMissingWorker(t *testing.T) {
	t.Parallel()
	runtime := &startupRuntime{}
	controller, operations := newStartupController(t, runtime)

	if _, err := newServer(context.Background(), controller, "token", discardLogger()); err != nil {
		t.Fatalf("newServer() error = %v", err)
	}
	operation, err := controller.Status()
	if err != nil || operation.State != updatecheck.OperationFailed ||
		operation.ErrorCode != "worker_interrupted" {
		t.Fatalf("Status() after startup = %+v, %v", operation, err)
	}
	if result := controller.Check(context.Background()); result.Operation == nil ||
		result.Operation.State != updatecheck.OperationFailed {
		t.Fatalf("Check() operation after startup = %+v", result.Operation)
	}
	applied, err := controller.Apply(context.Background(), updatecheck.ApplyRequest{Version: "v2.0.0"})
	if err != nil || applied.ID == "operation-killed" || runtime.started == nil {
		t.Fatalf("Apply() after startup = %+v, %v; worker = %+v", applied, err, runtime.started)
	}
	if stored, _ := operations.Load(); stored == nil || stored.ID != applied.ID {
		t.Fatalf("stored operation = %+v", stored)
	}
}

func TestNewServerKeepsOperationWhileWorkerRunsOrCannotBeInspected(t *testing.T) {
	t.Parallel()
	for name, runtime := range map[string]*startupRuntime{
		"worker running":    {workerActive: true},
		"inspection failed": {workerErr: errors.New("docker unavailable")},
	} {
		controller, _ := newStartupController(t, runtime)
		if _, err := newServer(context.Background(), controller, "token", discardLogger()); err != nil {
			t.Fatalf("%s: newServer() error = %v", name, err)
		}
		operation, err := controller.Status()
		if err != nil || operation.State != updatecheck.OperationRunning || operation.ID != "operation-killed" {
			t.Fatalf("%s: Status() after startup = %+v, %v", name, operation, err)
		}
	}
	controller, _ := newStartupController(t, &startupRuntime{workerActive: true})
	if _, err := controller.Apply(context.Background(), updatecheck.ApplyRequest{Version: "v2.0.0"}); !errors.Is(err, ota.ErrOperationRunning) {
		t.Fatalf("Apply() with running worker error = %v", err)
	}
}

func newStartupController(t *testing.T, runtime *startupRuntime) (*ota.Controller, ota.OperationStore) {
	t.Helper()
	operations := ota.NewFileOperationStore(t.TempDir())
	if err := operations.Save(updatecheck.Operation{
		ID:            "operation-killed",
		State:         updatecheck.OperationRunning,
		TargetVersion: "v2.0.0",
		StartedAt:     "2026-08-01T00:00:00Z",
		Components: []updatecheck.OperationComponent{
			{Name: "api", State: updatecheck.OperationComponentRestarting},
		},
	}); err != nil {
		t.Fatalf("save operation: %v", err)
	}
	var manifest ota.ReleaseManifest
	manifest.Release = "v2.0.0"
	manifest.Images.API = "ghcr.io/human-agent65535/modemdeck"
	manifest.Images.Web = "ghcr.io/human-agent65535/modemdeck-web"
	manifest.Images.Hardware = "ghcr.io/human-agent65535/modemdeck-hardware"
	manifest.Images.Updater = "ghcr.io/human-agent65535/modemdeck-updater"
	manifest.Digests.API = startupDigest("a")
	manifest.Digests.Web = startupDigest("b")
	manifest.Digests.Hardware = startupDigest("e")
	manifest.Digests.Updater = startupDigest("c")
	runtime.images = map[string]string{
		"api":       "ghcr.io/human-agent65535/modemdeck:v1.9.2@" + startupDigest("1"),
		"modemdeck": "ghcr.io/human-agent65535/modemdeck-web:v1.9.2@" + startupDigest("b"),
		"hardware":  "ghcr.io/human-agent65535/modemdeck-hardware:v1.9.2@" + startupDigest("e"),
		"updater":   "ghcr.io/human-agent65535/modemdeck-updater:v1.9.2@" + startupDigest("c"),
	}
	controller, err := ota.New(ota.Options{
		Checker: startupChecker{result: updatecheck.Result{
			Status:         updatecheck.StatusUpdateAvailable,
			CurrentVersion: "v1.9.2",
			LatestVersion:  "v2.0.0",
		}},
		Manifests:  startupManifests{manifest: manifest},
		Runtime:    runtime,
		Operations: operations,
		Logger:     discardLogger(),
	})
	if err != nil {
		t.Fatalf("ota.New() error = %v", err)
	}
	return controller, operations
}

func startupDigest(character string) string {
	return "sha256:" + strings.Repeat(character, 64)
}

func discardLogger() *slog.Logger {
	return slog.New(slog.NewTextHandler(io.Discard, nil))
}

type startupChecker struct {
	result updatecheck.Result
}

func (checker startupChecker) Check(context.Context) updatecheck.Result {
	return checker.result
}

type startupManifests struct {
	manifest ota.ReleaseManifest
}

func (loader startupManifests) Load(context.Context, string) (ota.ReleaseManifest, error) {
	return loader.manifest, nil
}

type startupRuntime struct {
	images       map[string]string
	workerActive bool
	workerErr    error
	started      *ota.WorkerRequest
}

func (runtime *startupRuntime) CurrentImage(_ context.Context, service string) (string, bool, error) {
	image, ok := runtime.images[service]
	return image, ok, nil
}

func (*startupRuntime) Managed(service string) bool {
	return service != "cloudflared"
}

func (runtime *startupRuntime) StartWorker(_ context.Context, request ota.WorkerRequest) error {
	runtime.started = &request
	return nil
}

func (runtime *startupRuntime) WorkerActive(context.Context) (bool, error) {
	return runtime.workerActive, runtime.workerErr
}

func (*startupRuntime) Apply(context.Context, ota.Plan, ota.ProgressReporter) error {
	return nil
}
