package recording

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestFileStoreRejectsTraversalAndSymlinkedCallDirectory(t *testing.T) {
	files, err := newFileStore(filepath.Join(t.TempDir(), "recordings"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = files.close() })
	for _, relative := range []string{
		"../segment.ogg",
		"call/../../segment.ogg",
		"/call/segment.ogg",
		"call/not-ogg.wav",
	} {
		if _, _, err := parseRelativeRecording(relative); !errors.Is(err, ErrInvalidArgument) {
			t.Fatalf("parseRelativeRecording(%q) error = %v, want ErrInvalidArgument", relative, err)
		}
	}

	outside := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(files.root, "call-symlink")); err != nil {
		t.Fatal(err)
	}
	if _, err := files.createSegment(
		"call-symlink",
		"segment",
	); !errors.Is(err, ErrStorage) {
		t.Fatalf("createSegment() symlink error = %v, want ErrStorage", err)
	}

	segment, err := files.createSegment("call-replaced", "segment")
	if err != nil {
		t.Fatal(err)
	}
	relative := segment.relative
	if err := segment.abort(); err != nil {
		t.Fatal(err)
	}
	callDirectory := filepath.Join(files.root, "call-replaced")
	if err := os.Remove(callDirectory); err != nil {
		t.Fatal(err)
	}
	outsideFile := filepath.Join(outside, "segment.ogg")
	if err := os.WriteFile(outsideFile, []byte("outside"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, callDirectory); err != nil {
		t.Fatal(err)
	}
	if _, err := files.open(relative); !errors.Is(err, ErrStorage) {
		t.Fatalf("open() replaced directory error = %v, want ErrStorage", err)
	}
}

func TestFileStoreCrashCleanupRemovesOnlyPartialRecordings(t *testing.T) {
	files, err := newFileStore(filepath.Join(t.TempDir(), "recordings"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = files.close() })
	callDirectory := filepath.Join(files.root, "call-cleanup")
	if err := os.Mkdir(callDirectory, 0o700); err != nil {
		t.Fatal(err)
	}
	relative := "call-cleanup/segment-cleanup.ogg"
	temporary := filepath.Join(callDirectory, ".segment-cleanup.ogg.part")
	final := filepath.Join(callDirectory, "segment-cleanup.ogg")
	if err := os.WriteFile(temporary, []byte("partial"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(final, []byte("ready"), 0o600); err != nil {
		t.Fatal(err)
	}
	entries, err := files.recoveryEntries()
	if err != nil || len(entries) != 1 || entries[0] != (recoveryEntry{callID: "call-cleanup", name: "segment-cleanup.ogg"}) {
		t.Fatalf("recoveryEntries() = %+v, %v", entries, err)
	}
	if _, err := os.Stat(temporary); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("partial stat error = %v, want not exist", err)
	}
	if _, err := os.Stat(final); err != nil {
		t.Fatalf("ready recording was removed: %v", err)
	}
	if err := os.Chmod(final, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := files.open(relative); !errors.Is(err, ErrStorage) {
		t.Fatalf("open() insecure mode error = %v, want ErrStorage", err)
	}
	if err := os.Chmod(final, 0o600); err != nil {
		t.Fatal(err)
	}
	file, err := files.open(relative)
	if err != nil {
		t.Fatal(err)
	}
	_ = file.Close()
}

func TestFileStoreOpenRejectsFIFOWithoutBlocking(t *testing.T) {
	files, err := newFileStore(filepath.Join(t.TempDir(), "recordings"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = files.close() })
	callDirectory := filepath.Join(files.root, "call-fifo")
	if err := os.Mkdir(callDirectory, 0o700); err != nil {
		t.Fatal(err)
	}
	fifo := filepath.Join(callDirectory, "segment-fifo.ogg")
	if err := unix.Mkfifo(fifo, 0o600); err != nil {
		t.Fatal(err)
	}

	result := make(chan error, 1)
	go func() {
		_, openErr := files.open("call-fifo/segment-fifo.ogg")
		result <- openErr
	}()

	select {
	case openErr := <-result:
		if !errors.Is(openErr, ErrStorage) {
			t.Fatalf("open() FIFO error = %v, want ErrStorage", openErr)
		}
	case <-time.After(time.Second):
		// Release an implementation that forgot O_NONBLOCK so the test does
		// not leave a goroutine stuck in the syscall after reporting failure.
		writer, writerErr := unix.Open(fifo, unix.O_WRONLY|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		if writerErr == nil {
			_ = unix.Close(writer)
		}
		openErr := <-result
		t.Fatalf("open() FIFO blocked for at least one second (error = %v)", openErr)
	}
}

func TestFileStoreRemoveDeletesCallDirectoryOnlyWhenEmpty(t *testing.T) {
	files, err := newFileStore(filepath.Join(t.TempDir(), "recordings"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = files.close() })
	callDirectory := filepath.Join(files.root, "call-remove")
	if err := os.Mkdir(callDirectory, 0o700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"segment-first.ogg", "segment-second.ogg"} {
		if err := os.WriteFile(filepath.Join(callDirectory, name), []byte("ready"), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	if err := files.remove("call-remove/segment-first.ogg"); err != nil {
		t.Fatalf("remove(first) error = %v", err)
	}
	if _, err := os.Stat(filepath.Join(callDirectory, "segment-second.ogg")); err != nil {
		t.Fatalf("remaining recording missing after first removal: %v", err)
	}
	if err := files.remove("call-remove/segment-second.ogg"); err != nil {
		t.Fatalf("remove(second) error = %v", err)
	}
	if _, err := os.Stat(callDirectory); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("empty call directory stat error = %v, want not exist", err)
	}
}

func TestFileStoreCrashCleanupRemovesEmptyCallDirectoriesBeyondEntryLimit(t *testing.T) {
	files, err := newFileStore(filepath.Join(t.TempDir(), "recordings"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = files.close() })
	for index := 0; index <= maxCrashCleanupEntries; index++ {
		if err := os.Mkdir(filepath.Join(files.root, fmt.Sprintf("call-empty-%05d", index)), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	partialOnly := filepath.Join(files.root, "call-partial-only")
	if err := os.Mkdir(partialOnly, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(partialOnly, ".segment-partial.ogg.part"), []byte("partial"), 0o600); err != nil {
		t.Fatal(err)
	}
	kept := filepath.Join(files.root, "call-kept")
	if err := os.Mkdir(kept, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(kept, "segment-kept.ogg"), []byte("ready"), 0o600); err != nil {
		t.Fatal(err)
	}

	ready, err := files.recoveryEntries()
	if err != nil {
		t.Fatalf("recoveryEntries() error = %v", err)
	}
	if len(ready) != 1 || ready[0] != (recoveryEntry{callID: "call-kept", name: "segment-kept.ogg"}) {
		t.Fatalf("ready files = %v", ready)
	}
	entries, err := os.ReadDir(files.root)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 || entries[0].Name() != "call-kept" {
		names := make([]string, 0, len(entries))
		for _, entry := range entries {
			names = append(names, entry.Name())
		}
		if len(names) > 5 {
			names = names[:5]
		}
		t.Fatalf("recording root keeps %d entries (first %v), want only call-kept", len(entries), names)
	}
}
