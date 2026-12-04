//go:build !linux

package safetywatchdog

import (
	"errors"
	"time"
)

func BootTime() (time.Duration, error) {
	return 0, errors.New("CLOCK_BOOTTIME is only supported on Linux")
}
