//go:build linux

package ota

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"

	"github.com/human-agent65535/modemdeck/internal/updatecheck"
)

// limitFileSize makes writes past size bytes fail with EFBIG for the whole
// process. Callers must not run in parallel with other tests.
func limitFileSize(t *testing.T, size uint64) func() {
	t.Helper()
	var previous syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_FSIZE, &previous); err != nil {
		t.Fatalf("get file size limit: %v", err)
	}
	limited := previous
	limited.Cur = size
	if err := syscall.Setrlimit(syscall.RLIMIT_FSIZE, &limited); err != nil {
		t.Fatalf("set file size limit: %v", err)
	}
	restored := false
	restore := func() {
		if restored {
			return
		}
		restored = true
		if err := syscall.Setrlimit(syscall.RLIMIT_FSIZE, &previous); err != nil {
			t.Fatalf("restore file size limit: %v", err)
		}
	}
	t.Cleanup(restore)
	return restore
}

func assertNoTemporaryFiles(t *testing.T, directory, pattern string) {
	t.Helper()
	matches, err := filepath.Glob(filepath.Join(directory, pattern))
	if err != nil {
		t.Fatal(err)
	}
	if len(matches) != 0 {
		t.Fatalf("temporary files left behind: %v", matches)
	}
}

func TestOperationStoreSaveReportsWriteFailureAndKeepsPreviousState(t *testing.T) {
	directory := t.TempDir()
	store := NewFileOperationStore(directory)
	previous := updatecheck.Operation{
		ID:        "operation-previous",
		State:     updatecheck.OperationRunning,
		StartedAt: "2026-12-04T00:00:00Z",
	}
	if err := store.Save(previous); err != nil {
		t.Fatalf("Save(previous) error = %v", err)
	}

	restore := limitFileSize(t, 16)
	err := store.Save(updatecheck.Operation{
		ID:        "operation-next-with-a-long-identifier",
		State:     updatecheck.OperationSucceeded,
		StartedAt: "2026-12-04T00:01:00Z",
	})
	restore()
	if err == nil {
		t.Fatal("Save() error = nil, want write failure")
	}
	loaded, err := store.Load()
	if err != nil {
		t.Fatalf("Load() after failed save error = %v", err)
	}
	if loaded == nil || loaded.ID != previous.ID || loaded.State != previous.State {
		t.Fatalf("Load() after failed save = %+v, want %+v", loaded, previous)
	}
	assertNoTemporaryFiles(t, directory, ".operation-*.json")
}

func TestRecordInstalledVersionReportsWriteFailure(t *testing.T) {
	directory := t.TempDir()
	runtime := &DockerRuntime{stateDir: directory}

	restore := limitFileSize(t, 2)
	err := runtime.recordInstalledVersion("v1.26.1")
	restore()
	if err == nil {
		t.Fatal("recordInstalledVersion() error = nil, want write failure")
	}
	if _, statErr := os.Stat(filepath.Join(directory, InstalledVersionFilename)); !os.IsNotExist(statErr) {
		t.Fatalf("installed version committed after failed write: %v", statErr)
	}
	assertNoTemporaryFiles(t, directory, ".installed-version-*")
}

func TestReplaceFileReportsWriteFailureAndKeepsPreviousContents(t *testing.T) {
	directory := t.TempDir()
	path := filepath.Join(directory, ".env")
	previous := []byte("MODEMDECK_VERSION=v1.26.0\n")
	if err := os.WriteFile(path, previous, 0o640); err != nil {
		t.Fatal(err)
	}

	restore := limitFileSize(t, 8)
	err := replaceFile(path, []byte("MODEMDECK_VERSION=v1.26.1\nMODEMDECK_API_VERSION=v1.26.1\n"))
	restore()
	if err == nil {
		t.Fatal("replaceFile() error = nil, want write failure")
	}
	contents, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(contents) != string(previous) {
		t.Fatalf("environment after failed replace = %q, want %q", contents, previous)
	}
	assertNoTemporaryFiles(t, directory, ".env-*")
}
