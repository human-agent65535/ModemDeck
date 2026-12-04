//go:build linux

package safetywatchdog

import (
	"testing"
	"time"
)

func TestBootTimeAdvancesMonotonically(t *testing.T) {
	t.Parallel()
	first, err := BootTime()
	if err != nil {
		t.Fatalf("BootTime() error = %v", err)
	}
	time.Sleep(time.Millisecond)
	second, err := BootTime()
	if err != nil {
		t.Fatalf("BootTime() error = %v", err)
	}
	if first <= 0 || second <= first {
		t.Fatalf("BootTime() readings = %v then %v", first, second)
	}
}
