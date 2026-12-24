package modemmanager

import (
	"context"
	"slices"
	"testing"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

// leaseDataPlane has a DHCP lease for one line.
type leaseDataPlane struct {
	recordingDataPlane
	lineID      string
	nameServers []string
}

func (dataPlane *leaseDataPlane) NameServers(lineID string) []string {
	if lineID != dataPlane.lineID {
		return nil
	}
	return dataPlane.nameServers
}

func TestNetworkConfigurationsTakeNameServersFromTheLease(t *testing.T) {
	t.Parallel()

	// For a DHCP bearer ModemManager reports the method and nothing else.
	objects := configurationObjects()
	objects[testModemPath][modemInterface]["Bearers"] = dbus.MakeVariant(
		[]dbus.ObjectPath{testOwnedBearerPath},
	)
	properties := testBearerProperties(true, "internet.example", domain.APNTypeDefault, bearerIPFamilyIPv4)
	properties["Ip4Config"] = dbus.MakeVariant(map[string]dbus.Variant{"method": dbus.MakeVariant(uint32(3))})
	objects[testOwnedBearerPath] = Interfaces{bearerInterface: properties}
	provider := newTestProvider(&configurationCaller{objects: objects})
	lineID := parsedLineID(objects, provider.ids)
	provider.dataPlane = &leaseDataPlane{lineID: lineID, nameServers: []string{"10.64.0.1", "2001:db8::53"}}
	nameServers := func() ([]string, []string) {
		t.Helper()
		configurations, err := provider.NetworkConfigurations(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		connection := configurations[0].DataConnections[0]
		return connection.IPv4.DNS, connection.IPv6.DNS
	}

	if ipv4, ipv6 := nameServers(); len(ipv4)+len(ipv6) != 0 {
		t.Fatalf("name servers of a connection that is not ours = %v %v", ipv4, ipv6)
	}
	if err := provider.ownedBearers.put(ownedBearer{
		LineID: lineID, ProviderEpoch: provider.ids.providerEpoch(),
		ModemPath: testModemPath, BearerPath: testOwnedBearerPath,
	}); err != nil {
		t.Fatal(err)
	}
	ipv4, ipv6 := nameServers()
	if !slices.Equal(ipv4, []string{"10.64.0.1"}) || !slices.Equal(ipv6, []string{"2001:db8::53"}) {
		t.Fatalf("name servers = %v %v, want those of the lease", ipv4, ipv6)
	}
}

func TestNetworkConfigurationsReadOnlyPacketDataFromOneObservation(t *testing.T) {
	t.Parallel()

	objects := configurationObjects()
	objects[testModemPath][profileManagerInterface] = Properties{}
	objects[testModemPath][modemInterface]["Bearers"] = dbus.MakeVariant(
		[]dbus.ObjectPath{testOwnedBearerPath},
	)
	objects[testOwnedBearerPath] = Interfaces{
		bearerInterface: testBearerProperties(
			true,
			"internet.example",
			domain.APNTypeDefault,
			bearerIPFamilyIPv4V6,
		),
	}
	caller := &configurationCaller{
		objects: objects,
		connectionProfiles: []map[string]dbus.Variant{{
			"profile-id": dbus.MakeVariant(int32(5)),
			"apn":        dbus.MakeVariant("ims"),
		}},
	}
	provider := newTestProvider(caller)

	configurations, err := provider.NetworkConfigurations(context.Background())
	if err != nil {
		t.Fatalf("NetworkConfigurations() error = %v", err)
	}
	if len(configurations) != 1 {
		t.Fatalf("NetworkConfigurations() = %+v", configurations)
	}
	configuration := configurations[0]
	if configuration.LineID != parsedLineID(objects, provider.ids) ||
		len(configuration.DataConnections) != 1 ||
		!configuration.DataConnections[0].Connected ||
		configuration.DataConnections[0].APN != "internet.example" ||
		configuration.DataConnections[0].Interface != "wwan0" {
		t.Fatalf("network configuration = %+v", configuration)
	}
	assertConfigurationMethods(
		t,
		caller.methods(),
		objectManagerInterface+".GetManagedObjects",
	)
}
