package modemmanager

import (
	"context"

	"github.com/godbus/dbus/v5"
)

// Intercept a single bus delivery boundary while the normal fake still owns
// the modem objects, method replies and invocation history.
type cleanupTestBus struct {
	*fakeCaller
	before func(context.Context, string, dbus.ObjectPath, string, []any) error
}

func (b cleanupTestBus) Call(ctx context.Context, destination string, path dbus.ObjectPath, method string, flags dbus.Flags, args ...any) ([]any, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if err := b.before(ctx, destination, path, method, args); err != nil {
		return nil, err
	}
	return b.fakeCaller.Call(ctx, destination, path, method, flags, args...)
}

func (f *fakeCaller) replaceModem(path dbus.ObjectPath, interfaces Interfaces) Interfaces {
	f.mu.Lock()
	defer f.mu.Unlock()
	previous := f.objects[path]
	if interfaces == nil {
		delete(f.objects, path)
	} else {
		f.objects[path] = interfaces
	}
	return previous
}
