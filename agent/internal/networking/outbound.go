package networking

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"sync/atomic"
	"syscall"
	"time"
)

type DialContextFunc func(context.Context, string, string) (net.Conn, error)

type socketBinder func(fileDescriptor uintptr, linkIndex int) error

type socketDialer func(
	context.Context,
	*net.Dialer,
	string,
	string,
) (net.Conn, error)

type outboundRoute struct {
	Dial     DialContextFunc
	Resolver *net.Resolver
}

func newBoundRoute(selected bearer) (outboundRoute, error) {
	dialer, err := buildBoundDialer(
		selected,
		bindSocketToInterface,
		defaultSocketDialer,
	)
	if err != nil {
		return outboundRoute{}, err
	}
	return outboundRoute{
		Dial:     dialer.DialContext,
		Resolver: dialer.Resolver,
	}, nil
}

func buildBoundDialer(
	selected bearer,
	binder socketBinder,
	dialSocket socketDialer,
) (*net.Dialer, error) {
	if err := validateInterfaceName(selected.Interface); err != nil {
		return nil, err
	}
	if selected.LinkIndex <= 0 {
		return nil, fmt.Errorf("bearer interface %q has no link index", selected.Interface)
	}
	if len(selected.DNS) == 0 {
		return nil, fmt.Errorf("bearer has no DNS servers")
	}
	for _, server := range selected.DNS {
		if net.ParseIP(server) == nil {
			return nil, fmt.Errorf("invalid bearer DNS server %q", server)
		}
	}
	if binder == nil {
		return nil, fmt.Errorf("socket binder is required")
	}
	if dialSocket == nil {
		dialSocket = defaultSocketDialer
	}

	control := boundSocketControl(selected, binder)
	var dnsCursor atomic.Uint64
	resolver := &net.Resolver{
		PreferGo:     true,
		StrictErrors: true,
		Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			index := dnsCursor.Add(1) - 1
			server := selected.DNS[index%uint64(len(selected.DNS))]
			dnsDialer := &net.Dialer{
				Timeout: 5 * time.Second,
				Control: control,
			}
			return dialSocket(
				ctx,
				dnsDialer,
				network,
				net.JoinHostPort(server, strconv.Itoa(53)),
			)
		},
	}
	return &net.Dialer{
		Timeout:   30 * time.Second,
		KeepAlive: 30 * time.Second,
		Resolver:  resolver,
		Control:   control,
	}, nil
}

// boundSocketControl binds a socket to the bearer's interface. It sees every
// address after name resolution, right before the connection is made.
func boundSocketControl(
	selected bearer,
	binder socketBinder,
) func(string, string, syscall.RawConn) error {
	return func(_, address string, rawConnection syscall.RawConn) error {
		if err := refuseHostAddress(address); err != nil {
			return err
		}
		var bindError error
		if err := rawConnection.Control(func(fileDescriptor uintptr) {
			bindError = binder(fileDescriptor, selected.LinkIndex)
		}); err != nil {
			return err
		}
		if bindError != nil {
			return fmt.Errorf(
				"bind socket to interface %s: %w",
				selected.Interface,
				bindError,
			)
		}
		return nil
	}
}

// refuseHostAddress keeps proxy clients away from the services of this host.
// Linux delivers a connection to any of the host's own addresses, or to the
// unspecified address, locally, also from a socket bound to another interface.
func refuseHostAddress(address string) error {
	target, err := netip.ParseAddrPort(address)
	if err != nil {
		return fmt.Errorf("proxy destination %q is not an address: %w", address, err)
	}
	destination := target.Addr().Unmap().WithZone("")
	refused := destination.IsUnspecified() || destination.IsLoopback()
	hostAddresses, err := net.InterfaceAddrs()
	if err != nil {
		return fmt.Errorf("read the host's addresses: %w", err)
	}
	for _, hostAddress := range hostAddresses {
		network, ok := hostAddress.(*net.IPNet)
		if !ok {
			continue
		}
		own, ok := netip.AddrFromSlice(network.IP)
		refused = refused || ok && own.Unmap() == destination
	}
	if refused {
		return fmt.Errorf("proxy destination %s belongs to this host", destination)
	}
	return nil
}

func defaultSocketDialer(
	ctx context.Context,
	dialer *net.Dialer,
	network string,
	address string,
) (net.Conn, error) {
	return dialer.DialContext(ctx, network, address)
}
