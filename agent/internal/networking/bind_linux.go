//go:build linux

package networking

import "golang.org/x/sys/unix"

func bindSocketToInterface(fileDescriptor uintptr, linkIndex int) error {
	return unix.SetsockoptInt(int(fileDescriptor), unix.SOL_SOCKET, unix.SO_BINDTOIFINDEX, linkIndex)
}
