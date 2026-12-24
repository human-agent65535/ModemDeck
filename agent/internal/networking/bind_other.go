//go:build !linux

package networking

import "errors"

func bindSocketToInterface(uintptr, int) error {
	return errors.New("SO_BINDTOIFINDEX is available only on Linux")
}
