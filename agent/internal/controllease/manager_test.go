package controllease

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"time"
)

type controllerStub struct {
	attempts atomic.Int32
	clear    func(context.Context, time.Duration) error
}

func (stub *controllerStub) ClearCallsForHandover(ctx context.Context, timeout time.Duration) error {
	stub.attempts.Add(1)
	if stub.clear != nil {
		return stub.clear(ctx, timeout)
	}
	return nil
}

func TestManagerRequiresCurrentController(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.July, 28, 12, 0, 0, 0, time.UTC)
	manager, err := New(&controllerStub{}, Options{
		Duration: time.Second,
		Now:      func() time.Time { return now },
	})
	if err != nil {
		t.Fatal(err)
	}
	status, err := manager.Renew("app-a")
	if err != nil {
		t.Fatal(err)
	}
	if status.ControllerID != "app-a" || !status.ExpiresAt.Equal(now.Add(time.Second)) {
		t.Fatalf("Renew() = %+v", status)
	}
	release, err := manager.Protect("app-a")
	if err != nil {
		t.Fatalf("Require(current) error = %v", err)
	}
	release()
	if _, err := manager.Protect("app-b"); err == nil {
		t.Fatal("Require(other) succeeded")
	}
	if _, err := manager.Renew("app-b"); err == nil {
		t.Fatal("Renew(other) replaced a live lease")
	}
	now = now.Add(time.Second)
	if _, err := manager.Protect("app-a"); err == nil {
		t.Fatal("Require(expired) succeeded")
	}
}

func TestManagerExpirationWaitsForProtectedCommand(t *testing.T) {
	now := time.Date(2026, time.August, 1, 12, 0, 0, 0, time.UTC)
	controller := &controllerStub{}
	manager, err := New(controller, Options{
		Duration: time.Second,
		Now:      func() time.Time { return now },
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := manager.Renew("app-a"); err != nil {
		t.Fatal(err)
	}
	releaseCommand, err := manager.Protect("app-a")
	if err != nil {
		t.Fatal(err)
	}

	now = now.Add(time.Second)
	type expirationResult struct {
		expired bool
		err     error
	}
	attempted := make(chan struct{})
	result := make(chan expirationResult, 1)
	go func() {
		close(attempted)
		expired, err := manager.expire(context.Background())
		result <- expirationResult{expired: expired, err: err}
	}()
	<-attempted
	select {
	case got := <-result:
		t.Fatalf("expiration crossed a protected command: %+v", got)
	case <-time.After(50 * time.Millisecond):
	}
	if attempts := controller.attempts.Load(); attempts != 0 {
		t.Fatalf("cleanup attempts while command is protected = %d", attempts)
	}

	releaseCommand()
	select {
	case got := <-result:
		if !got.expired || got.err != nil {
			t.Fatalf("expiration result = %+v", got)
		}
	case <-time.After(time.Second):
		t.Fatal("expiration did not run after the protected command finished")
	}
	if attempts := controller.attempts.Load(); attempts != 1 {
		t.Fatalf("cleanup attempts = %d, want 1", attempts)
	}
}

func TestManagerCleanupEntrypoints(t *testing.T) {
	for _, test := range []struct {
		name string
		run  func(*Manager) error
	}{
		{"release", func(m *Manager) error { return m.Release(context.Background(), "app-a") }},
		{"recover", func(m *Manager) error { return m.Recover(context.Background()) }},
		{"shutdown", func(m *Manager) error { return m.Shutdown(context.Background()) }},
	} {
		t.Run(test.name, func(t *testing.T) {
			cleanupErr := errors.New("hardware read failed")
			controller := &controllerStub{
				clear: func(_ context.Context, timeout time.Duration) error {
					if timeout != time.Second {
						t.Errorf("command timeout = %v, want 1s", timeout)
					}
					return cleanupErr
				},
			}
			manager, err := New(controller, Options{CommandTimeout: time.Second})
			if err != nil {
				t.Fatal(err)
			}
			if _, err := manager.Renew("app-a"); err != nil {
				t.Fatal(err)
			}
			if err := test.run(manager); !errors.Is(err, cleanupErr) {
				t.Fatalf("cleanup error = %v, want %v", err, cleanupErr)
			}
			if attempts := controller.attempts.Load(); attempts != 1 {
				t.Fatalf("cleanup attempts = %d, want 1", attempts)
			}
		})
	}
}

func TestManagerDoesNotRepeatReleaseCleanupWithoutOwner(t *testing.T) {
	controller := &controllerStub{
		clear: func(context.Context, time.Duration) error { return errors.New("hardware read failed") },
	}
	manager, err := New(controller, Options{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := manager.Renew("app-a"); err != nil {
		t.Fatal(err)
	}
	if err := manager.Release(context.Background(), "app-a"); err == nil {
		t.Fatal("first release accepted failed cleanup")
	}
	if err := manager.Release(context.Background(), "app-a"); err != nil {
		t.Fatalf("duplicate release error = %v", err)
	}
	if attempts := controller.attempts.Load(); attempts != 1 {
		t.Fatalf("cleanup attempts = %d, want 1", attempts)
	}
}
