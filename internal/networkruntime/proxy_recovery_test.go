package networkruntime

import (
	"context"
	"errors"
	"slices"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/agentclient"
)

// deviceService treats proxies as the real device service does: it connects
// them, with the name servers of the line, only while they are applied, and
// forgets them when it restarts.
type deviceService struct {
	*fakeAgent
	unreachable bool
	epoch       string
	line        agentclient.NetworkLine
	proxies     []agentclient.NetworkProxy
	proxyDNS    []string
	applied     int
}

func (device *deviceService) answer() (agentclient.NetworkSnapshot, error) {
	if device.unreachable {
		return agentclient.NetworkSnapshot{}, errors.New("the device service is not running")
	}
	return agentclient.NetworkSnapshot{
		BootEpoch:  device.epoch,
		ObservedAt: time.Now().UTC(),
		Lines:      []agentclient.NetworkLine{device.line},
		Proxies:    slices.Clone(device.proxies),
	}, nil
}

func (device *deviceService) Network(context.Context) (agentclient.NetworkSnapshot, error) {
	device.mu.Lock()
	defer device.mu.Unlock()
	return device.answer()
}

func (device *deviceService) PutProxies(
	_ context.Context,
	desired []agentclient.ProxyConfiguration,
) (agentclient.NetworkSnapshot, error) {
	device.mu.Lock()
	defer device.mu.Unlock()
	if device.unreachable {
		return device.answer()
	}
	device.applied++
	device.proxies, device.proxyDNS = nil, device.line.DNS
	for _, proxy := range desired {
		state := agentclient.NetworkProxy{
			ID: proxy.ID, LineID: proxy.LineID, State: agentclient.ProxyStateWaitingForBearer,
			Mode: proxy.Mode, ListenAddress: proxy.ListenAddress, ListenPort: proxy.ListenPort,
		}
		if device.line.Connected {
			state.State, state.Running, state.Interface = agentclient.ProxyStateRunning, true, device.line.Interface
		}
		device.proxies = append(device.proxies, state)
	}
	return device.answer()
}

func (device *deviceService) change(update func()) {
	device.mu.Lock()
	defer device.mu.Unlock()
	update()
}

func TestProxyFollowsItsLine(t *testing.T) {
	t.Parallel()

	connected := networkLine("line-1", true, "wwan0", 1)
	for name, scenario := range map[string]struct {
		before        agentclient.NetworkLine
		change        func(*deviceService)
		wantState     agentclient.ProxyRuntimeState
		wantInterface string
	}{
		"mobile data is turned on later": {
			before:    networkLine("line-1", false, "", 0),
			change:    func(device *deviceService) { device.line = connected },
			wantState: agentclient.ProxyStateRunning, wantInterface: "wwan0",
		},
		"the line comes back on another interface": {
			before:    connected,
			change:    func(device *deviceService) { device.line = networkLine("line-1", true, "wwan1", 1) },
			wantState: agentclient.ProxyStateRunning, wantInterface: "wwan1",
		},
		"the line comes back with other name servers before anybody noticed": {
			before: connected,
			change: func(device *deviceService) {
				device.line.DNS = []string{"192.0.2.53"}
			},
			wantState: agentclient.ProxyStateRunning, wantInterface: "wwan0",
		},
		"the line loses its connection": {
			before:    connected,
			change:    func(device *deviceService) { device.line = networkLine("line-1", false, "", 0) },
			wantState: agentclient.ProxyStateWaitingForBearer,
		},
		"the device service restarts": {
			before: connected,
			change: func(device *deviceService) {
				device.epoch, device.proxies = "boot-2", nil
			},
			wantState: agentclient.ProxyStateRunning, wantInterface: "wwan0",
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			device := &deviceService{fakeAgent: &fakeAgent{}, epoch: "boot-1", line: scenario.before}
			service := runningProxyService(t, device)
			// Creating the proxy and starting the service both apply it.
			for applied := 0; applied < 2; time.Sleep(time.Millisecond) {
				device.change(func() { applied = device.applied })
			}
			device.change(func() { scenario.change(device) })
			awaitProxy(t, service, device, scenario.wantState, scenario.wantInterface)
		})
	}
}

func TestProxyStartsWhenTheDeviceServiceIsReadyLate(t *testing.T) {
	t.Parallel()

	device := &deviceService{
		fakeAgent: &fakeAgent{}, epoch: "boot-1", line: networkLine("line-1", true, "wwan0", 1), unreachable: true,
	}
	service := runningProxyService(t, device)
	deadline := time.Now().Add(5 * time.Second)
	for status, _ := service.Status(t.Context()); !status.ApplyExhausted; status, _ = service.Status(t.Context()) {
		if time.Now().After(deadline) {
			t.Fatal("the attempts were not used up")
		}
		time.Sleep(time.Millisecond)
	}
	device.change(func() { device.unreachable = false })
	awaitProxy(t, service, device, agentclient.ProxyStateRunning, "wwan0")
	proxies, err := service.Proxies(t.Context())
	if err != nil || proxies[0].ApplyState != ProxyApplyStateApplied {
		t.Fatalf("saved proxy = %+v, error %v", proxies, err)
	}
}

func runningProxyService(t *testing.T, device *deviceService) *Service {
	t.Helper()
	service, _, _ := newNetworkTestService(t, device.fakeAgent)
	service.agent = device
	service.interval = 2 * time.Millisecond
	if _, err := service.Create(t.Context(), CreateInput{
		ID: "proxy-1", Name: "Proxy", LineID: "line-1", Enabled: true,
		Mode: agentclient.ProxyModeSOCKS5, ListenAddress: "127.0.0.1", ListenPort: 1080,
	}); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- service.Run(ctx) }()
	t.Cleanup(func() {
		cancel()
		if err := <-done; err != nil {
			t.Errorf("Run() error = %v", err)
		}
	})
	return service
}

// awaitProxy waits for the state and then makes sure that it lasts, and that
// nothing is applied again while nothing changes.
func awaitProxy(
	t *testing.T,
	service *Service,
	device *deviceService,
	state agentclient.ProxyRuntimeState,
	interfaceName string,
) {
	t.Helper()
	settled := func() bool {
		status, err := service.Status(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		namesCurrent := false
		device.change(func() { namesCurrent = slices.Equal(device.proxyDNS, device.line.DNS) })
		return namesCurrent && status.BootEpoch == device.epoch && len(status.Proxies) == 1 && status.Proxies[0].State == state &&
			status.Proxies[0].Interface == interfaceName && !status.ApplyPending
	}
	deadline := time.Now().Add(5 * time.Second)
	for !settled() {
		if time.Now().After(deadline) {
			status, _ := service.Status(t.Context())
			t.Fatalf("proxies = %+v, pending %t, want %s on %q",
				status.Proxies, status.ApplyPending, state, interfaceName)
		}
		time.Sleep(time.Millisecond)
	}
	var applied int
	device.change(func() { applied = device.applied })
	time.Sleep(20 * service.interval)
	device.change(func() {
		if device.applied != applied {
			t.Errorf("proxies were applied %d more times without a change", device.applied-applied)
		}
	})
}
