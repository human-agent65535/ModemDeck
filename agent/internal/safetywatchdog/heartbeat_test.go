package safetywatchdog

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

func fixedClock(reading time.Duration) Clock {
	return func() (time.Duration, error) { return reading, nil }
}

func TestWriteHeartbeatPublishesBootTimeReading(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "agent-heartbeat.json")
	bootTime := 90 * time.Minute

	if err := WriteHeartbeat(path, 42, bootTime); err != nil {
		t.Fatalf("WriteHeartbeat() error = %v", err)
	}
	payload, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("ReadFile() error = %v", err)
	}
	var fields map[string]any
	if err := json.Unmarshal(payload, &fields); err != nil {
		t.Fatalf("decode heartbeat: %v", err)
	}
	if fields["pid"] != float64(42) ||
		fields["boottime_nanos"] != float64(bootTime.Nanoseconds()) ||
		len(fields) != 2 {
		t.Fatalf("heartbeat = %s", payload)
	}
}

func TestWriteHeartbeatRejectsUnsetBootTime(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "agent-heartbeat.json")
	if err := WriteHeartbeat(path, 42, 0); err == nil {
		t.Fatal("WriteHeartbeat() accepted a zero boot time")
	}
}

func TestWaitForFailureDetectsAgentExitImmediately(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "agent-heartbeat.json")
	bootTime := time.Hour
	if err := WriteHeartbeat(path, 42, bootTime); err != nil {
		t.Fatalf("WriteHeartbeat() error = %v", err)
	}

	reason, err := WaitForFailure(context.Background(), path, 42, MonitorOptions{
		Timeout:      3 * time.Second,
		PollInterval: time.Millisecond,
		Clock:        fixedClock(bootTime),
		ProcessAlive: func(int) bool { return false },
	})
	if err != nil {
		t.Fatalf("WaitForFailure() error = %v", err)
	}
	if reason != "agent_process_exited" {
		t.Fatalf("reason = %q", reason)
	}
}

func TestWaitForFailureDetectsExpiredHeartbeat(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "agent-heartbeat.json")
	writtenAt := time.Hour
	if err := WriteHeartbeat(path, 42, writtenAt); err != nil {
		t.Fatalf("WriteHeartbeat() error = %v", err)
	}

	reason, err := WaitForFailure(context.Background(), path, 42, MonitorOptions{
		Timeout:      3 * time.Second,
		PollInterval: time.Millisecond,
		Clock:        fixedClock(writtenAt + 4*time.Second),
		ProcessAlive: func(int) bool { return true },
	})
	if err != nil {
		t.Fatalf("WaitForFailure() error = %v", err)
	}
	if reason != "agent_heartbeat_expired" {
		t.Fatalf("reason = %q", reason)
	}
}

// The heartbeat age is measured only on the boot-time clock, so a fresh
// heartbeat stays alive no matter where the wall clock is.
func TestWaitForFailureKeepsFreshHeartbeatAlive(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "agent-heartbeat.json")
	writtenAt := time.Hour
	if err := WriteHeartbeat(path, 42, writtenAt); err != nil {
		t.Fatalf("WriteHeartbeat() error = %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()

	reason, err := WaitForFailure(ctx, path, 42, MonitorOptions{
		Timeout:      3 * time.Second,
		PollInterval: time.Millisecond,
		Clock:        fixedClock(writtenAt + 2*time.Second),
		ProcessAlive: func(int) bool { return true },
	})
	if err != context.DeadlineExceeded {
		t.Fatalf("WaitForFailure() = %q, %v; want the live heartbeat kept", reason, err)
	}
}

func TestWaitForFailureTreatsHeartbeatWithoutBootTimeAsExpired(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "agent-heartbeat.json")
	if err := os.WriteFile(path, []byte(`{"pid":42,"unix_nanos":1}`+"\n"), 0o640); err != nil {
		t.Fatalf("WriteFile() error = %v", err)
	}

	reason, err := WaitForFailure(context.Background(), path, 42, MonitorOptions{
		Timeout:      3 * time.Second,
		PollInterval: time.Millisecond,
		Clock:        fixedClock(time.Hour),
		ProcessAlive: func(int) bool { return true },
	})
	if err != nil {
		t.Fatalf("WaitForFailure() error = %v", err)
	}
	if reason != "agent_heartbeat_expired" {
		t.Fatalf("reason = %q", reason)
	}
}

func TestRunEmitterRenewsUntilCancelled(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "agent-heartbeat.json")
	startedAt := time.Hour
	var mu sync.Mutex
	now := startedAt
	clock := func() (time.Duration, error) {
		mu.Lock()
		defer mu.Unlock()
		now += time.Second
		return now, nil
	}
	ctx, cancel := context.WithCancel(context.Background())
	result := make(chan error, 1)
	go func() {
		result <- RunEmitter(ctx, path, 42, time.Millisecond, clock)
	}()

	deadline := time.Now().Add(time.Second)
	for {
		payload, err := os.ReadFile(path)
		if err == nil {
			var heartbeat Heartbeat
			if json.Unmarshal(payload, &heartbeat) == nil &&
				heartbeat.BootTimeNanos >= (startedAt+2*time.Second).Nanoseconds() {
				break
			}
		}
		if time.Now().After(deadline) {
			t.Fatal("heartbeat was not renewed")
		}
		time.Sleep(time.Millisecond)
	}
	cancel()
	if err := <-result; err != nil {
		t.Fatalf("RunEmitter() error = %v", err)
	}
}
