package networking

import (
	"context"
	"net"
	"syscall"
	"testing"
)

func TestBoundSocketControlBindsToTheLinkAndRefusesTheHost(t *testing.T) {
	bound := 0
	control := boundSocketControl(
		bearer{Interface: "wwan0", LinkIndex: 7},
		func(fileDescriptor uintptr, linkIndex int) error {
			if fileDescriptor != 42 {
				t.Fatalf("bound file descriptor = %d", fileDescriptor)
			}
			bound = linkIndex
			return nil
		},
	)
	for _, address := range []string{"203.0.113.5:443", "[2001:db8::5]:443"} {
		bound = 0
		if err := control("tcp", address, fakeRawConnection{fd: 42}); err != nil || bound != 7 {
			t.Fatalf("connection to %s: bound to link %d, error %v", address, bound, err)
		}
	}

	host := []string{"0.0.0.0", "::", "127.0.0.1", "127.0.0.2", "::1", "::ffff:127.0.0.1"}
	addresses, err := net.InterfaceAddrs()
	if err != nil {
		t.Fatal(err)
	}
	for _, address := range addresses {
		host = append(host, address.(*net.IPNet).IP.String())
	}
	for _, address := range host {
		bound = 0
		if err := control("tcp", net.JoinHostPort(address, "22"), fakeRawConnection{fd: 42}); err == nil || bound != 0 {
			t.Fatalf("a proxy client reached the host through %s", address)
		}
	}
}

func TestBearerResolverBindsDNSAndNeverUsesHostResolverAddress(t *testing.T) {
	var addresses []string
	var boundLinks []int
	var peers []net.Conn
	dialer, err := buildBoundDialer(
		bearer{
			Interface: "wwan0",
			LinkIndex: 7,
			DNS:       []string{"8.8.8.8", "2001:4860:4860::8888"},
		},
		func(_ uintptr, linkIndex int) error {
			boundLinks = append(boundLinks, linkIndex)
			return nil
		},
		func(
			_ context.Context,
			socket *net.Dialer,
			network string,
			address string,
		) (net.Conn, error) {
			addresses = append(addresses, network+" "+address)
			if err := socket.Control(
				network,
				address,
				fakeRawConnection{fd: uintptr(len(addresses))},
			); err != nil {
				return nil, err
			}
			local, peer := net.Pipe()
			peers = append(peers, peer)
			return local, nil
		},
	)
	if err != nil {
		t.Fatalf("build bound dialer: %v", err)
	}
	for range 2 {
		connection, err := dialer.Resolver.Dial(
			context.Background(),
			"udp",
			"host-resolver.invalid:53",
		)
		if err != nil {
			t.Fatalf("dial bearer DNS: %v", err)
		}
		_ = connection.Close()
	}
	for _, peer := range peers {
		_ = peer.Close()
	}

	if len(addresses) != 2 ||
		addresses[0] != "udp 8.8.8.8:53" ||
		addresses[1] != "udp [2001:4860:4860::8888]:53" {
		t.Fatalf("DNS addresses = %v", addresses)
	}
	if len(boundLinks) != 2 || boundLinks[0] != 7 || boundLinks[1] != 7 {
		t.Fatalf("DNS bindings = %v", boundLinks)
	}
}

type fakeRawConnection struct {
	fd uintptr
}

func (connection fakeRawConnection) Control(run func(uintptr)) error {
	run(connection.fd)
	return nil
}

func (fakeRawConnection) Read(func(uintptr) bool) error {
	return nil
}

func (fakeRawConnection) Write(func(uintptr) bool) error {
	return nil
}

var _ syscall.RawConn = fakeRawConnection{}
