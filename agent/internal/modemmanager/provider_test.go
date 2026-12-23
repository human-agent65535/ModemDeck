package modemmanager

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/human-agent65535/modemdeck/agent/internal/domain"
)

type dbusInvocation struct {
	Context     context.Context
	ContextErr  error
	Destination string
	Path        dbus.ObjectPath
	Method      string
	Flags       dbus.Flags
	Args        []any
}

type fakeCaller struct {
	mu                  sync.Mutex
	owner               bool
	ownerName           string
	busID               string
	objects             ManagedObjects
	createdCallPath     dbus.ObjectPath
	createdMessagePath  dbus.ObjectPath
	runtimeVersion      string
	callIntrospection   string
	atResponse          string
	atResponses         map[string]string
	atResponsesAfter    map[string]string
	atCommandErrors     map[string]error
	connectionProfiles  []map[string]dbus.Variant
	ussdResponse        string
	externalSIMs        map[dbus.ObjectPath]Properties
	externalCalls       map[dbus.ObjectPath]Properties
	externalMessages    map[dbus.ObjectPath]Properties
	callLists           map[dbus.ObjectPath][]dbus.ObjectPath
	messageLists        map[dbus.ObjectPath][]dbus.ObjectPath
	signalAfterSetup    map[dbus.ObjectPath]Properties
	errors              map[string]error
	errorSequences      map[string][]error
	calls               []dbusInvocation
	terminateOnHangup   bool
	terminateATOnHangup bool
	// hangupRaceErr makes Hangup fail because the far end ended the call
	// first: the call is terminated (or removed when hangupRaceRemoves is
	// set) before the error is returned, as ModemManager does in that race.
	hangupRaceErr     error
	hangupRaceRemoves bool
	// atHangupRaceErr makes the AT hangup fail after the call has already
	// disappeared from AT+CLCC.
	atHangupRaceErr    error
	onSend             func()
	hangupObserved     bool
	terminateAfterPoll int
	hangupPolls        int
}

func (f *fakeCaller) Call(
	ctx context.Context,
	destination string,
	path dbus.ObjectPath,
	method string,
	flags dbus.Flags,
	args ...any,
) ([]any, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, dbusInvocation{
		Context:     ctx,
		ContextErr:  ctx.Err(),
		Destination: destination,
		Path:        path,
		Method:      method,
		Flags:       flags,
		Args:        append([]any(nil), args...),
	})
	if method == smsInterface+".Send" && f.onSend != nil {
		f.onSend()
	}
	if sequence := f.errorSequences[method]; len(sequence) > 0 {
		err := sequence[0]
		f.errorSequences[method] = sequence[1:]
		if err != nil {
			return nil, err
		}
	}
	if err := f.errors[method]; err != nil {
		return nil, err
	}
	switch method {
	case busInterface + ".NameHasOwner":
		return []any{f.owner}, nil
	case busInterface + ".GetNameOwner":
		if !f.owner {
			return nil, dbus.NewError("org.freedesktop.DBus.Error.NameHasNoOwner", nil)
		}
		return []any{f.ownerName}, nil
	case busInterface + ".GetId":
		return []any{f.busID}, nil
	case objectManagerInterface + ".GetManagedObjects":
		return []any{cloneTestManagedObjects(f.objects)}, nil
	case propertiesInterface + ".Get":
		return []any{dbus.MakeVariant(f.runtimeVersion)}, nil
	case propertiesInterface + ".GetAll":
		if len(args) != 1 {
			return nil, errors.New("GetAll interface was missing")
		}
		switch args[0] {
		case simInterface:
			return []any{f.externalSIMs[path]}, nil
		case callInterface:
			if f.hangupObserved && f.terminateAfterPoll > 0 {
				f.hangupPolls++
				if f.hangupPolls >= f.terminateAfterPoll {
					terminateTestCalls(f.objects)
				}
			}
			// ModemManager serves GetAll for every exported call object,
			// whether or not GetManagedObjects listed it.
			if exported, found := f.objects[path][callInterface]; found {
				return []any{cloneMessageProperties(exported)}, nil
			}
			properties, found := f.externalCalls[path]
			if !found {
				return nil, removedObjectError(path)
			}
			return []any{properties}, nil
		case smsInterface:
			return []any{f.externalMessages[path]}, nil
		default:
			return nil, errors.New("GetAll interface was unexpected")
		}
	case introspectableInterface + ".Introspect":
		return []any{f.callIntrospection}, nil
	case voiceInterface + ".CreateCall":
		return []any{f.createdCallPath}, nil
	case voiceInterface + ".DeleteCall":
		callPath, ok := args[0].(dbus.ObjectPath)
		if !ok {
			return nil, errors.New("deleted call path was malformed")
		}
		removeTestCall(f.objects, callPath)
		return []any{}, nil
	case voiceInterface + ".ListCalls":
		if paths, found := f.callLists[path]; found {
			return []any{append([]dbus.ObjectPath(nil), paths...)}, nil
		}
		paths, _ := objectPathValuesProperty(f.objects[path][voiceInterface], "Calls")
		return []any{paths}, nil
	case messagingInterface + ".List":
		if paths, found := f.messageLists[path]; found {
			return []any{append([]dbus.ObjectPath(nil), paths...)}, nil
		}
		paths, _ := objectPathValuesProperty(f.objects[path][messagingInterface], "Messages")
		return []any{paths}, nil
	case messagingInterface + ".Create":
		return []any{f.createdMessagePath}, nil
	case messagingInterface + ".Delete":
		f.messageLists[path] = slices.DeleteFunc(
			f.messageLists[path],
			func(listed dbus.ObjectPath) bool { return listed == args[0] },
		)
		return []any{}, nil
	case callInterface + ".Hangup":
		f.hangupObserved = true
		if f.hangupRaceErr != nil {
			if f.hangupRaceRemoves {
				removeTestCall(f.objects, path)
			} else if callInterfaces, found := f.objects[path]; found {
				terminateTestCall(callInterfaces)
			}
			return nil, f.hangupRaceErr
		}
		if f.terminateOnHangup {
			if callInterfaces, found := f.objects[path]; found {
				terminateTestCall(callInterfaces)
			}
		}
		return []any{}, nil
	case modemInterface + ".Command":
		if len(args) != 2 {
			return nil, errors.New("AT command arguments were malformed")
		}
		command, ok := args[0].(string)
		if !ok {
			return nil, errors.New("AT command was malformed")
		}
		if err := f.atCommandErrors[command]; err != nil {
			return nil, err
		}
		if command == quectelHangupCall && f.atHangupRaceErr != nil {
			f.atResponses[quectelCallListQuery] = ""
			return nil, f.atHangupRaceErr
		}
		if command == quectelHangupCall && f.terminateATOnHangup {
			f.atResponses[quectelCallListQuery] = ""
		}
		if response, found := f.atResponsesAfter[command]; found {
			f.atResponses[quectelCallListQuery] = response
		}
		if response, found := f.atResponses[command]; found {
			return []any{response}, nil
		}
		return []any{f.atResponse}, nil
	case signalInterface + ".Setup":
		rate, ok := args[0].(uint32)
		if !ok {
			return nil, errors.New("signal setup rate was malformed")
		}
		properties := f.objects[path][signalInterface]
		if after, found := f.signalAfterSetup[path]; found {
			properties = after
			f.objects[path][signalInterface] = properties
		}
		properties["Rate"] = dbus.MakeVariant(rate)
		return []any{}, nil
	case profileManagerInterface + ".List":
		return []any{f.connectionProfiles}, nil
	case profileManagerInterface + ".Set":
		return []any{args[0]}, nil
	case ussdInterface + ".Initiate", ussdInterface + ".Respond":
		return []any{f.ussdResponse}, nil
	default:
		return []any{}, nil
	}
}

// removedObjectError is what GLib 2.84.4 answers for a path that is no longer
// exported (gio/gdbusconnection.c, distribute_method_call).
func removedObjectError(path dbus.ObjectPath) error {
	return dbus.NewError(
		dbusErrorPrefix+"UnknownMethod",
		[]any{fmt.Sprintf("Object does not exist at path “%s”", path)},
	)
}

func terminateTestCalls(objects ManagedObjects) {
	for _, interfaces := range objects {
		terminateTestCall(interfaces)
	}
}

func removeTestCall(objects ManagedObjects, path dbus.ObjectPath) {
	delete(objects, path)
	for _, interfaces := range objects {
		voice, found := interfaces[voiceInterface]
		if !found {
			continue
		}
		paths, _ := objectPathValuesProperty(voice, "Calls")
		remaining := make([]dbus.ObjectPath, 0, len(paths))
		for _, candidate := range paths {
			if candidate != path {
				remaining = append(remaining, candidate)
			}
		}
		voice["Calls"] = dbus.MakeVariant(remaining)
	}
}

func terminateTestCall(interfaces Interfaces) {
	if callProperties, found := interfaces[callInterface]; found {
		callProperties["State"] = dbus.MakeVariant(int32(callStateTerminated))
	}
}

func TestSnapshotHydratesReferencedSIMOutsideManagedObjects(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, true)
	simProperties := objects[testSIMPath][simInterface]
	delete(objects, testSIMPath)
	caller := newFakeCaller(objects)
	caller.externalSIMs[testSIMPath] = simProperties
	provider := newTestProvider(caller)

	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Lines) != 1 {
		t.Fatalf("lines = %d, want 1", len(snapshot.Lines))
	}
	line := snapshot.Lines[0]
	if !line.Capabilities.SIMInterface ||
		!line.SIMPresent ||
		line.SIMIdentifier != "8986012345678901234" {
		t.Fatalf("hydrated line = %+v", line)
	}
	invocations := caller.invocations()
	assertMethods(
		t,
		invocations,
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
		propertiesInterface+".GetAll",
	)
	if len(invocations[2].Args) != 1 || invocations[2].Args[0] != simInterface {
		t.Fatalf("GetAll args = %#v", invocations[2].Args)
	}
}

func TestSnapshotKeepsCoreLineWhenReferencedSIMIsTemporarilyUnavailable(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(false, false)
	delete(objects, testSIMPath)
	caller := newFakeCaller(objects)
	caller.errors[propertiesInterface+".GetAll"] = dbus.NewError(
		mobileEquipmentErrorPrefix+"SimPin",
		nil,
	)
	provider := newTestProvider(caller)

	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Lines) != 1 ||
		!snapshot.Lines[0].SIMPresent ||
		snapshot.Lines[0].Capabilities.SIMInterface {
		t.Fatalf("temporarily unavailable SIM snapshot = %+v", snapshot)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		propertiesInterface+".GetAll",
	)
}

func TestSnapshotListsAndHydratesMessagesMissingFromManagedObjects(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, true)
	messagePath := dbus.ObjectPath("/org/freedesktop/ModemManager1/SMS/7")
	caller := newFakeCaller(objects)
	caller.messageLists[testModemPath] = []dbus.ObjectPath{messagePath}
	caller.externalMessages[messagePath] = Properties{
		"Number":    dbus.MakeVariant("+818012345678"),
		"Text":      dbus.MakeVariant("persisted while the app was offline"),
		"PduType":   dbus.MakeVariant(uint32(1)),
		"State":     dbus.MakeVariant(uint32(3)),
		"Timestamp": dbus.MakeVariant("2026-07-24T14:30:17+08"),
	}
	provider := newTestProvider(caller)

	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Messages) != 1 ||
		snapshot.Messages[0].Text != "persisted while the app was offline" {
		t.Fatalf("messages = %+v, want hydrated persisted SMS", snapshot.Messages)
	}
	if len(snapshot.Lines) != 1 ||
		len(snapshot.Lines[0].MessageIDs) != 1 ||
		snapshot.Lines[0].MessageIDs[0] != snapshot.Messages[0].ID {
		t.Fatalf("line message references = %+v", snapshot.Lines)
	}
	invocations := caller.invocations()
	assertMethods(
		t,
		invocations,
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
		propertiesInterface+".GetAll",
	)
	if invocations[1].Path != testModemPath {
		t.Fatalf("List path = %q, want %q", invocations[1].Path, testModemPath)
	}
	if invocations[2].Path != messagePath ||
		len(invocations[2].Args) != 1 ||
		invocations[2].Args[0] != smsInterface {
		t.Fatalf("SMS GetAll invocation = %+v", invocations[2])
	}
}

func TestSnapshotReturnsDisabledLineWithoutServiceHydration(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, true)
	objects[testModemPath][modemInterface]["State"] =
		dbus.MakeVariant(int32(modemStateDisabled))
	delete(objects[testModemPath][voiceInterface], "Calls")
	delete(objects[testModemPath][messagingInterface], "Messages")
	caller := newFakeCaller(objects)
	caller.errors[voiceInterface+".ListCalls"] = dbus.NewError(
		modemManagerCoreErrorPrefix+"WrongState",
		nil,
	)
	caller.errors[messagingInterface+".List"] = dbus.NewError(
		modemManagerCoreErrorPrefix+"WrongState",
		nil,
	)
	provider := newTestProvider(caller)

	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Lines) != 1 ||
		snapshot.Lines[0].State != "disabled" ||
		!snapshot.Lines[0].RadioDesiredEnabledKnown ||
		!snapshot.Lines[0].RadioDesiredEnabled ||
		len(snapshot.Calls) != 0 ||
		len(snapshot.Messages) != 0 {
		t.Fatalf("disabled snapshot = %+v", snapshot)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
	)
}

func TestSnapshotRejectsIncompleteCallListDuringServiceStateRace(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, true)
	delete(objects[testModemPath][voiceInterface], "Calls")
	delete(objects[testModemPath][messagingInterface], "Messages")
	caller := newFakeCaller(objects)
	caller.errors[voiceInterface+".ListCalls"] = dbus.NewError(
		modemManagerCoreErrorPrefix+"WrongState",
		nil,
	)
	caller.errors[messagingInterface+".List"] = dbus.NewError(
		modemManagerCoreErrorPrefix+"WrongState",
		nil,
	)
	provider := newTestProvider(caller)

	_, err := provider.Snapshot(context.Background())
	assertOperationError(t, err, domain.ErrorFailedPrecondition, "snapshot")
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		voiceInterface+".ListCalls",
	)
}

func TestSnapshotSkipsMessageRemovedBetweenListAndPropertyRead(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, true)
	messagePath := dbus.ObjectPath("/org/freedesktop/ModemManager1/SMS/8")
	caller := newFakeCaller(objects)
	caller.messageLists[testModemPath] = []dbus.ObjectPath{messagePath}
	caller.errors[propertiesInterface+".GetAll"] = removedObjectError(messagePath)
	provider := newTestProvider(caller)

	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Messages) != 0 || len(snapshot.Lines[0].MessageIDs) != 0 {
		t.Fatalf("snapshot retained a vanished message: %+v", snapshot)
	}
}

func TestATTransportResolvesLineAndUsesModemManagerCommand(t *testing.T) {
	t.Parallel()
	caller := newFakeCaller(emptyLineObjects(true, true))
	caller.atResponse = "+QCFG: \"ims\",1,1\r\nOK\r\n"
	provider := newTestProvider(caller)
	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Lines) != 1 {
		t.Fatalf("lines = %d, want 1", len(snapshot.Lines))
	}
	caller.calls = nil

	response, err := provider.ATTransport(snapshot.Lines[0].ID).Command(
		context.Background(),
		`AT+QCFG="ims"`,
	)
	if err != nil {
		t.Fatalf("Command() error = %v", err)
	}
	if response != strings.TrimSpace(caller.atResponse) {
		t.Fatalf("response = %q, want %q", response, strings.TrimSpace(caller.atResponse))
	}
	invocations := caller.invocations()
	assertMethods(
		t,
		invocations,
		objectManagerInterface+".GetManagedObjects",
		modemInterface+".Command",
	)
	if got := invocations[1].Args; len(got) != 2 ||
		got[0] != `AT+QCFG="ims"` ||
		got[1] != modemCommandTimeoutSeconds {
		t.Fatalf("Command args = %#v", got)
	}
}

func TestATTransportRejectsUnroutableInputBeforeCommand(t *testing.T) {
	t.Parallel()
	caller := newFakeCaller(emptyLineObjects(true, true))
	provider := newTestProvider(caller)
	if _, err := provider.ATTransport("").Command(context.Background(), `AT+QCFG="ims"`); err == nil {
		t.Fatal("empty line Command() error = nil")
	}
	if _, err := provider.ATTransport("line").Command(context.Background(), "AT\rD"); err == nil {
		t.Fatal("newline Command() error = nil")
	}
	if len(caller.invocations()) != 0 {
		t.Fatalf("invalid commands reached D-Bus: %+v", caller.invocations())
	}
}

func (f *fakeCaller) invocations() []dbusInvocation {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]dbusInvocation(nil), f.calls...)
}

func (f *fakeCaller) resetInvocations() {
	f.mu.Lock()
	f.calls = nil
	f.mu.Unlock()
}

func (f *fakeCaller) setOwnerName(ownerName string) {
	f.mu.Lock()
	f.ownerName = ownerName
	f.mu.Unlock()
}

func (f *fakeCaller) setBusID(busID string) {
	f.mu.Lock()
	f.busID = busID
	f.mu.Unlock()
}

func TestHealthAdvertisesImplementedCapabilitiesOnlyWithOwner(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(true, true))
	caller.owner = true
	provider := newTestProvider(caller)
	ctx := context.WithValue(context.Background(), contextKey{}, "health")

	health, err := provider.Health(ctx)
	if err != nil {
		t.Fatalf("Health: %v", err)
	}
	if !health.Available || health.BootEpoch != "bus-1/:1.41" {
		t.Fatalf("unexpected health: %+v", health)
	}
	if health.RuntimeVersion != "1.24.2" {
		t.Fatalf("runtime version = %q", health.RuntimeVersion)
	}
	if !health.Capabilities.Discovery || !health.Capabilities.Snapshot ||
		!health.Capabilities.Dial || !health.Capabilities.AnswerCall ||
		!health.Capabilities.RejectCall || !health.Capabilities.HangupCall ||
		!health.Capabilities.SendDTMF || !health.Capabilities.SendMessage {
		t.Fatalf("implemented capabilities missing: %+v", health.Capabilities)
	}
	assertMethods(t, caller.invocations(),
		busInterface+".NameHasOwner",
		propertiesInterface+".Get",
	)
	assertContexts(t, caller.invocations(), ctx)

	caller = newFakeCaller(ManagedObjects{})
	provider = newTestProvider(caller)
	health, err = provider.Health(context.Background())
	if err != nil {
		t.Fatalf("Health without owner: %v", err)
	}
	if health.Available || health.Capabilities != (domain.AgentCapabilities{}) {
		t.Fatalf("unavailable provider advertised capabilities: %+v", health)
	}
}

func TestHealthKeepsProviderAvailableWhenVersionPropertyIsUnsupported(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(true, true))
	caller.owner = true
	caller.errors[propertiesInterface+".Get"] = dbus.NewError(
		"org.freedesktop.DBus.Error.UnknownProperty",
		nil,
	)
	provider := newTestProvider(caller)

	health, err := provider.Health(context.Background())
	if err != nil {
		t.Fatalf("Health: %v", err)
	}
	if !health.Available || health.RuntimeVersion != "" || !health.Capabilities.SendDTMF {
		t.Fatalf("unexpected compatibility health: %+v", health)
	}
}

func TestSnapshotUsesOneManagedObjectsCallAndStableContentRevision(t *testing.T) {
	objects := emptyLineObjects(true, true)
	addCall(objects, "/org/freedesktop/ModemManager1/Call/1", 4)
	addMessage(objects, "/org/freedesktop/ModemManager1/SMS/1", 1, 3, "hello")
	caller := newFakeCaller(objects)
	provider := newTestProvider(caller)
	times := []time.Time{
		time.Date(2026, 7, 23, 1, 2, 3, 0, time.UTC),
		time.Date(2026, 7, 23, 1, 2, 4, 0, time.UTC),
		time.Date(2026, 7, 23, 1, 2, 5, 0, time.UTC),
	}
	provider.now = func() time.Time {
		value := times[0]
		times = times[1:]
		return value
	}

	first, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("first Snapshot: %v", err)
	}
	second, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("second Snapshot: %v", err)
	}
	if first.Revision == "" || !strings.HasPrefix(first.Revision, "sha256:") {
		t.Fatalf("revision = %q", first.Revision)
	}
	if first.Revision != second.Revision {
		t.Fatalf("unchanged content revision changed: %q != %q", first.Revision, second.Revision)
	}
	if first.ObservedAt.Equal(second.ObservedAt) {
		t.Fatalf("observed_at did not advance: %s", first.ObservedAt)
	}
	if len(first.Lines) != 1 || len(first.Calls) != 1 || len(first.Messages) != 1 {
		t.Fatalf("unexpected snapshot: %+v", first)
	}

	caller.objects["/org/freedesktop/ModemManager1/SMS/1"][smsInterface]["Text"] = dbus.MakeVariant("changed")
	third, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("changed Snapshot: %v", err)
	}
	if third.Revision == second.Revision {
		t.Fatalf("changed content kept revision %q", third.Revision)
	}

	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
	)
}

func TestSnapshotStartsExtendedSignalPollingOnceAndReadsMetrics(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, true)
	objects[testModemPath][modemInterface]["AccessTechnologies"] =
		dbus.MakeVariant(accessTechnologyLTE)
	objects[testModemPath][signalInterface] = Properties{
		"Rate": dbus.MakeVariant(uint32(0)),
		"Lte":  dbus.MakeVariant(map[string]dbus.Variant{}),
	}
	caller := newFakeCaller(objects)
	caller.signalAfterSetup[testModemPath] = Properties{
		"Lte": dbus.MakeVariant(map[string]dbus.Variant{
			"rssi": dbus.MakeVariant(float64(-68)),
			"rsrp": dbus.MakeVariant(float64(-94)),
			"rsrq": dbus.MakeVariant(float64(-11)),
			"snr":  dbus.MakeVariant(float64(6.5)),
		}),
	}
	provider := newTestProvider(caller)

	first, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(first.Lines) != 1 ||
		first.Lines[0].SignalDBM == nil || *first.Lines[0].SignalDBM != -68 ||
		first.Lines[0].SignalRSRP == nil || *first.Lines[0].SignalRSRP != -94 ||
		first.Lines[0].SignalRSRQ == nil || *first.Lines[0].SignalRSRQ != -11 ||
		first.Lines[0].SignalSNR == nil || *first.Lines[0].SignalSNR != 6.5 {
		t.Fatalf("extended signal = %+v", first.Lines)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		signalInterface+".Setup",
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
	)

	caller.resetInvocations()
	if _, err := provider.Snapshot(context.Background()); err != nil {
		t.Fatalf("second Snapshot() error = %v", err)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
	)
}

func TestTelemetryReadsRadioFactsWithoutHydratingCommunicationObjects(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, true)
	objects[testModemPath][modemInterface]["SignalQuality"] =
		dbus.MakeVariant([]any{uint32(72), true})
	addCall(objects, "/org/freedesktop/ModemManager1/Call/1", 4)
	addMessage(objects, "/org/freedesktop/ModemManager1/SMS/1", 1, 3, "hello")
	caller := newFakeCaller(objects)
	provider := newTestProvider(caller)

	snapshot, err := provider.Telemetry(context.Background())
	if err != nil {
		t.Fatalf("Telemetry() error = %v", err)
	}
	if snapshot.BootEpoch == "" || snapshot.ObservedAt.IsZero() ||
		len(snapshot.Lines) != 1 || !snapshot.Lines[0].SignalQualityKnown ||
		snapshot.Lines[0].SignalQuality != 72 {
		t.Fatalf("telemetry = %+v", snapshot)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
	)
}

func TestSnapshotKeepsCoreDataWhenExtendedSignalSetupFails(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, true)
	objects[testModemPath][signalInterface] = Properties{
		"Rate": dbus.MakeVariant(uint32(0)),
	}
	caller := newFakeCaller(objects)
	caller.errors[signalInterface+".Setup"] = dbus.NewError(
		modemManagerCoreErrorPrefix+"Unsupported",
		[]any{"extended signal is unavailable"},
	)
	provider := newTestProvider(caller)

	first, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(first.Lines) != 1 {
		t.Fatalf("lines = %d, want 1", len(first.Lines))
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		signalInterface+".Setup",
		messagingInterface+".List",
	)

	caller.resetInvocations()
	if _, err := provider.Snapshot(context.Background()); err != nil {
		t.Fatalf("second Snapshot() error = %v", err)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
	)
}

func TestSnapshotRetriesTransientExtendedSignalSetupFailure(t *testing.T) {
	objects := emptyLineObjects(true, true)
	objects[testModemPath][modemInterface]["AccessTechnologies"] =
		dbus.MakeVariant(accessTechnologyLTE)
	objects[testModemPath][signalInterface] = Properties{
		"Rate": dbus.MakeVariant(uint32(0)),
		"Lte":  dbus.MakeVariant(map[string]dbus.Variant{}),
	}
	caller := newFakeCaller(objects)
	caller.errors[signalInterface+".Setup"] = dbus.NewError(
		dbusErrorPrefix+"NoReply",
		[]any{"transient signal setup failure"},
	)
	provider := newTestProvider(caller)
	now := time.Date(2026, 7, 24, 1, 2, 3, 0, time.UTC)
	provider.now = func() time.Time { return now }

	if _, err := provider.Snapshot(context.Background()); err != nil {
		t.Fatalf("first Snapshot() error = %v", err)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		signalInterface+".Setup",
		messagingInterface+".List",
	)

	caller.resetInvocations()
	if _, err := provider.Snapshot(context.Background()); err != nil {
		t.Fatalf("Snapshot() during backoff error = %v", err)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
	)

	now = now.Add(signalSetupRetryDelay)
	delete(caller.errors, signalInterface+".Setup")
	caller.signalAfterSetup[testModemPath] = Properties{
		"Lte": dbus.MakeVariant(map[string]dbus.Variant{
			"rssi": dbus.MakeVariant(float64(-71)),
			"rsrp": dbus.MakeVariant(float64(-97)),
			"rsrq": dbus.MakeVariant(float64(-12)),
		}),
	}
	caller.resetInvocations()
	recovered, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("recovered Snapshot() error = %v", err)
	}
	if len(recovered.Lines) != 1 ||
		recovered.Lines[0].SignalDBM == nil ||
		*recovered.Lines[0].SignalDBM != -71 {
		t.Fatalf("recovered signal = %+v", recovered.Lines)
	}
	assertMethods(
		t,
		caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		signalInterface+".Setup",
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".List",
	)
}

func TestProviderIdentityFollowsDBusAndModemManagerAcrossRestarts(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	addCall(objects, "/org/freedesktop/ModemManager1/Call/17", 4)
	caller := newFakeCaller(objects)
	caller.owner = true
	caller.setOwnerName(":1.41")

	firstProvider, err := New(caller)
	if err != nil {
		t.Fatalf("first New() error = %v", err)
	}
	first, err := firstProvider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("first Snapshot() error = %v", err)
	}
	restartedAgentProvider, err := New(caller)
	if err != nil {
		t.Fatalf("restarted agent New() error = %v", err)
	}
	restartedAgent, err := restartedAgentProvider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("restarted agent Snapshot() error = %v", err)
	}
	if len(first.Calls) != 1 || len(restartedAgent.Calls) != 1 ||
		first.Calls[0].ID != restartedAgent.Calls[0].ID {
		t.Fatalf("agent restart changed call identity: first=%+v restarted=%+v", first.Calls, restartedAgent.Calls)
	}

	caller.setOwnerName(":1.42")
	restartedModemManager, err := firstProvider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("new owner Snapshot() error = %v", err)
	}
	if len(restartedModemManager.Calls) != 1 ||
		restartedModemManager.Calls[0].ID == first.Calls[0].ID {
		t.Fatalf("ModemManager owner change did not change call identity: before=%+v after=%+v", first.Calls, restartedModemManager.Calls)
	}
	health, err := firstProvider.Health(context.Background())
	if err != nil {
		t.Fatalf("Health() error = %v", err)
	}
	if health.BootEpoch != "bus-1/:1.42" {
		t.Fatalf("provider boot_epoch = %q, want bus-1/:1.42", health.BootEpoch)
	}

	caller.setBusID("bus-2")
	restartedBus, err := firstProvider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("new D-Bus Snapshot() error = %v", err)
	}
	if len(restartedBus.Calls) != 1 ||
		restartedBus.Calls[0].ID == restartedModemManager.Calls[0].ID {
		t.Fatalf(
			"D-Bus restart did not change call identity: before=%+v after=%+v",
			restartedModemManager.Calls,
			restartedBus.Calls,
		)
	}
}

func TestProviderDoesNotFallbackWhenOwnerCannotBeResolved(t *testing.T) {
	t.Parallel()

	caller := newFakeCaller(emptyLineObjects(true, false))
	caller.owner = true
	caller.errors[busInterface+".GetNameOwner"] = dbus.NewError(
		"org.freedesktop.DBus.Error.NameHasNoOwner",
		nil,
	)
	provider, err := New(caller)
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	_, err = provider.Snapshot(context.Background())
	assertOperationError(t, err, domain.ErrorUnavailable, "snapshot")
	assertMethods(t, caller.invocations(), busInterface+".GetNameOwner")
}

func TestSnapshotRetainsTerminatedCallForBoundedProjection(t *testing.T) {
	objects := emptyLineObjects(true, false)
	callPath := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/8")
	addCall(objects, callPath, callStateTerminated)
	caller := newFakeCaller(objects)
	provider := newTestProvider(caller)
	start := time.Date(2026, 7, 23, 1, 2, 3, 0, time.UTC)
	now := start
	provider.now = func() time.Time { return now }

	observed, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot with terminal call: %v", err)
	}
	if len(observed.Calls) != 1 || observed.Calls[0].State != "terminated" {
		t.Fatalf("terminal call was not projected: %+v", observed.Calls)
	}
	terminalID := observed.Calls[0].ID
	delete(objects, callPath)
	objects[testModemPath][voiceInterface]["Calls"] = dbus.MakeVariant([]dbus.ObjectPath{})

	now = start.Add(10 * time.Second)
	retained, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot during terminal retention: %v", err)
	}
	if len(retained.Calls) != 1 || retained.Calls[0].ID != terminalID {
		t.Fatalf("terminal call was not retained: %+v", retained.Calls)
	}
	if len(retained.Lines[0].CallIDs) != 1 || retained.Lines[0].CallIDs[0] != terminalID {
		t.Fatalf("retained terminal call missing from line: %+v", retained.Lines[0].CallIDs)
	}
	if retained.Revision != observed.Revision {
		t.Fatalf("unchanged retained projection changed revision: %q != %q", retained.Revision, observed.Revision)
	}

	now = start.Add(terminalCallRetention + time.Second)
	expired, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot after terminal retention: %v", err)
	}
	if len(expired.Calls) != 0 || len(expired.Lines[0].CallIDs) != 0 {
		t.Fatalf("expired terminal call remained projected: %+v", expired)
	}
	if expired.Revision == retained.Revision {
		t.Fatalf("terminal expiry did not change revision %q", expired.Revision)
	}
	assertMethods(t, caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		objectManagerInterface+".GetManagedObjects",
		objectManagerInterface+".GetManagedObjects",
	)
}

func TestStartCallUsesVoiceCreateThenCallStartAndOpaqueReceipt(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(true, false))
	provider := newTestProvider(caller)
	lineID := parsedLineID(caller.objects, provider.ids)
	ctx := context.WithValue(context.Background(), contextKey{}, "dial")

	receipt, err := provider.StartCall(ctx, domain.StartCallRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "request-dial-1",
		LineID:                lineID,
		Number:                " +818012345678 ",
	})
	if err != nil {
		t.Fatalf("StartCall: %v", err)
	}
	if receipt.RequestID != "request-dial-1" ||
		!strings.HasPrefix(receipt.ResourceID, "call_") ||
		strings.Contains(receipt.ResourceID, "/") {
		t.Fatalf("unexpected receipt: %+v", receipt)
	}

	calls := caller.invocations()
	assertMethods(t, calls,
		objectManagerInterface+".GetManagedObjects",
		voiceInterface+".CreateCall",
		callInterface+".Start",
	)
	assertContexts(t, calls[:1], ctx)
	if calls[1].Path != testModemPath {
		t.Fatalf("CreateCall path = %q", calls[1].Path)
	}
	properties, ok := calls[1].Args[0].(map[string]dbus.Variant)
	if !ok || properties["number"].Value() != "+818012345678" {
		t.Fatalf("CreateCall properties = %#v", calls[1].Args)
	}
	if calls[2].Path != caller.createdCallPath {
		t.Fatalf("Start path = %q", calls[2].Path)
	}
}

// ModemManager exports SIM objects outside GetManagedObjects. A dial or message
// must read that SIM before comparing it with the caller's expectation.
func TestCommandsMatchExpectedSIMOutsideManagedObjects(t *testing.T) {
	t.Parallel()
	newProvider := func(t *testing.T) (*fakeCaller, *Provider, string) {
		t.Helper()
		objects := emptyLineObjects(true, true)
		simProperties := objects[testSIMPath][simInterface]
		delete(objects, testSIMPath)
		caller := newFakeCaller(objects)
		caller.externalSIMs[testSIMPath] = simProperties
		provider := newTestProvider(caller)
		return caller, provider, parsedLineID(objects, provider.ids)
	}

	t.Run("start call", func(t *testing.T) {
		t.Parallel()
		caller, provider, lineID := newProvider(t)
		if _, err := provider.StartCall(context.Background(), domain.StartCallRequest{
			ExpectedSIMIdentifier: testSIMIdentifier,
			RequestID:             "request-dial-external-sim",
			LineID:                lineID,
			Number:                "+818012345678",
		}); err != nil {
			t.Fatalf("StartCall: %v", err)
		}
		assertMethods(t, caller.invocations(),
			objectManagerInterface+".GetManagedObjects",
			propertiesInterface+".GetAll",
			voiceInterface+".CreateCall",
			callInterface+".Start",
		)
	})

	t.Run("send message", func(t *testing.T) {
		t.Parallel()
		caller, provider, lineID := newProvider(t)
		if _, err := provider.SendMessage(context.Background(), domain.SendMessageRequest{
			ExpectedSIMIdentifier: testSIMIdentifier,
			RequestID:             "request-sms-external-sim",
			LineID:                lineID,
			Number:                "+818012345678",
			Text:                  "hello",
		}); err != nil {
			t.Fatalf("SendMessage: %v", err)
		}
		assertMethods(t, caller.invocations(),
			objectManagerInterface+".GetManagedObjects",
			propertiesInterface+".GetAll",
			messagingInterface+".Create",
			smsInterface+".Send",
		)
	})

	t.Run("changed SIM is still refused", func(t *testing.T) {
		t.Parallel()
		caller, provider, lineID := newProvider(t)
		_, err := provider.StartCall(context.Background(), domain.StartCallRequest{
			ExpectedSIMIdentifier: "8986019999999999999",
			RequestID:             "request-dial-other-sim",
			LineID:                lineID,
			Number:                "+818012345678",
		})
		assertOperationError(t, err, domain.ErrorConflict, "start_call")
		assertMethods(t, caller.invocations(),
			objectManagerInterface+".GetManagedObjects",
			propertiesInterface+".GetAll",
		)
	})
}

func TestDialCancelledDuringCreationLeavesTheLineFree(t *testing.T) {
	t.Parallel()
	objects := emptyLineObjects(true, false)
	caller := newFakeCaller(objects)
	const abandoned = dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/98")
	caller.createdCallPath = abandoned
	cancelled, cancel := context.WithCancel(context.Background())
	defer cancel()
	provider := newTestProvider(cleanupTestBus{caller, func(ctx context.Context, _ string, _ dbus.ObjectPath, method string, _ []any) error {
		if method == voiceInterface+".CreateCall" && caller.createdCallPath == abandoned && cancelled.Err() == nil {
			addCall(objects, abandoned, 0)
			cancel()
		}
		return ctx.Err()
	}})
	dial := func(ctx context.Context, requestID string) error {
		_, err := provider.StartCall(ctx, domain.StartCallRequest{
			ExpectedSIMIdentifier: testSIMIdentifier,
			RequestID:             requestID,
			LineID:                parsedLineID(objects, provider.ids),
			Number:                "+818012345678",
		})
		return err
	}

	if err := dial(cancelled, "request-cancelled-dial"); err == nil {
		t.Error("cancelled StartCall() reported a call")
	}
	if starts := countInvocations(caller.invocations(), abandoned, callInterface+".Start"); starts != 0 {
		t.Errorf("cancelled call was started %d times", starts)
	}
	caller.createdCallPath = "/org/freedesktop/ModemManager1/Call/99"
	if err := dial(context.Background(), "request-next-dial"); err != nil {
		t.Errorf("next StartCall() error = %v", err)
	}
}

func TestStartCallRejectsSecondOngoingCallOnSameLine(t *testing.T) {
	objects := emptyLineObjects(true, false)
	addCall(objects, "/org/freedesktop/ModemManager1/Call/1", 4)
	caller := newFakeCaller(objects)
	provider := newTestProvider(caller)

	_, err := provider.StartCall(context.Background(), domain.StartCallRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "request-dial-2",
		LineID:                parsedLineID(objects, provider.ids),
		Number:                "+818012345678",
	})
	assertOperationError(t, err, domain.ErrorConflict, "start_call")
	assertMethods(t, caller.invocations(), objectManagerInterface+".GetManagedObjects")
}

func TestStartCallDoesNotTreatTerminatedCallAsLineConflict(t *testing.T) {
	objects := emptyLineObjects(true, false)
	addCall(objects, "/org/freedesktop/ModemManager1/Call/1", callStateTerminated)
	caller := newFakeCaller(objects)
	provider := newTestProvider(caller)

	_, err := provider.StartCall(context.Background(), domain.StartCallRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "request-after-terminal",
		LineID:                parsedLineID(objects, provider.ids),
		Number:                "+818012345678",
	})
	if err != nil {
		t.Fatalf("StartCall after terminal call: %v", err)
	}
	assertMethods(t, caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		voiceInterface+".CreateCall",
		callInterface+".Start",
	)
}

func TestStartCallConflictIsScopedToOneLine(t *testing.T) {
	objects := emptyLineObjects(true, false)
	addCall(objects, "/org/freedesktop/ModemManager1/Call/1", 4)
	secondModemPath := dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/1")
	objects[secondModemPath] = Interfaces{
		modemInterface: {
			"EquipmentIdentifier": dbus.MakeVariant("867530900000002"),
			"DeviceIdentifier":    dbus.MakeVariant("device-1"),
			"Physdev":             dbus.MakeVariant("/sys/devices/usb1/1-3"),
			"State":               dbus.MakeVariant(int32(8)),
		},
		voiceInterface: {
			"Calls": dbus.MakeVariant([]dbus.ObjectPath{}),
		},
	}
	caller := newFakeCaller(objects)
	provider := newTestProvider(caller)
	parsed := ParseManagedObjects(objects, provider.ids)
	var secondLineID string
	for id, path := range parsed.LinePaths {
		if path == secondModemPath {
			secondLineID = id
		}
	}
	if secondLineID == "" {
		t.Fatal("second line was not parsed")
	}

	_, err := provider.StartCall(context.Background(), domain.StartCallRequest{
		// The second modem fixture carries no SIM.
		ExpectedSIMIdentifier: "",
		RequestID:             "request-second-line",
		LineID:                secondLineID,
		Number:                "+818012345678",
	})
	if err != nil {
		t.Fatalf("StartCall on idle second line: %v", err)
	}
	calls := caller.invocations()
	assertMethods(t, calls,
		objectManagerInterface+".GetManagedObjects",
		voiceInterface+".CreateCall",
		callInterface+".Start",
	)
	if calls[1].Path != secondModemPath {
		t.Fatalf("CreateCall path = %q, want second line %q", calls[1].Path, secondModemPath)
	}
}

func TestCallControlsEnforceStateAndUseCurrentOpaqueMapping(t *testing.T) {
	tests := []struct {
		name        string
		state       int32
		run         func(*Provider, string) (domain.CommandReceipt, error)
		wantMethods []string
		terminate   bool
	}{
		{
			name:  "answer",
			state: 3,
			run: func(provider *Provider, callID string) (domain.CommandReceipt, error) {
				return provider.AnswerCall(context.Background(), domain.CallCommandRequest{
					RequestID: "request-answer",
					CallID:    callID,
				})
			},
			wantMethods: []string{callInterface + ".Accept"},
		},
		{
			name:  "reject",
			state: 3,
			run: func(provider *Provider, callID string) (domain.CommandReceipt, error) {
				return provider.RejectCall(context.Background(), domain.CallCommandRequest{
					RequestID: "request-reject",
					CallID:    callID,
				})
			},
			wantMethods: []string{
				callInterface + ".Hangup",
				propertiesInterface + ".GetAll",
			},
			terminate: true,
		},
		{
			name:  "hangup",
			state: 4,
			run: func(provider *Provider, callID string) (domain.CommandReceipt, error) {
				return provider.HangupCall(context.Background(), domain.CallCommandRequest{
					RequestID: "request-hangup",
					CallID:    callID,
				})
			},
			wantMethods: []string{
				callInterface + ".Hangup",
				propertiesInterface + ".GetAll",
			},
			terminate: true,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			objects := emptyLineObjects(true, false)
			path := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/7")
			addCall(objects, path, test.state)
			caller := newFakeCaller(objects)
			caller.terminateOnHangup = test.terminate
			provider := newTestProvider(caller)
			callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID

			receipt, err := test.run(provider, callID)
			if err != nil {
				t.Fatalf("%s: %v", test.name, err)
			}
			if receipt.ResourceID != callID {
				t.Fatalf("receipt = %+v", receipt)
			}
			calls := caller.invocations()
			wantMethods := append(
				[]string{objectManagerInterface + ".GetManagedObjects"},
				test.wantMethods...,
			)
			assertMethods(t, calls, wantMethods...)
			if calls[1].Path != path {
				t.Fatalf("D-Bus path = %q, want %q", calls[1].Path, path)
			}
		})
	}
}

func TestCallControlsRejectInvalidStateAndOldBootID(t *testing.T) {
	objects := emptyLineObjects(true, false)
	addCall(objects, "/org/freedesktop/ModemManager1/Call/7", 4)

	t.Run("answer active call", func(t *testing.T) {
		caller := newFakeCaller(objects)
		provider := newTestProvider(caller)
		callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID
		_, err := provider.AnswerCall(context.Background(), domain.CallCommandRequest{
			RequestID: "request-answer-conflict",
			CallID:    callID,
		})
		assertOperationError(t, err, domain.ErrorConflict, "answer_call")
		assertMethods(t, caller.invocations(), objectManagerInterface+".GetManagedObjects")
	})

	t.Run("answer while another call consumes line", func(t *testing.T) {
		twoCalls := emptyLineObjects(true, false)
		addCall(twoCalls, "/org/freedesktop/ModemManager1/Call/7", 3)
		addCall(twoCalls, "/org/freedesktop/ModemManager1/Call/8", 4)
		caller := newFakeCaller(twoCalls)
		provider := newTestProvider(caller)
		parsed := ParseManagedObjects(twoCalls, provider.ids)
		var ringingID string
		for _, call := range parsed.Calls {
			if call.StateCode == 3 {
				ringingID = call.ID
			}
		}
		_, err := provider.AnswerCall(context.Background(), domain.CallCommandRequest{
			RequestID: "request-answer-busy",
			CallID:    ringingID,
		})
		assertOperationError(t, err, domain.ErrorConflict, "answer_call")
		assertMethods(t, caller.invocations(), objectManagerInterface+".GetManagedObjects")
	})

	t.Run("old boot id", func(t *testing.T) {
		caller := newFakeCaller(objects)
		provider := newTestProvider(caller)
		oldIDs := newInstanceIDsForTest(":1.40")
		oldCallID := ParseManagedObjects(objects, oldIDs).Calls[0].ID
		_, err := provider.HangupCall(context.Background(), domain.CallCommandRequest{
			RequestID: "request-old-id",
			CallID:    oldCallID,
		})
		assertOperationError(t, err, domain.ErrorNotFound, "hangup_call")
		assertMethods(t, caller.invocations(), objectManagerInterface+".GetManagedObjects")
	})

	t.Run("hangup terminal call", func(t *testing.T) {
		terminalObjects := emptyLineObjects(true, false)
		addCall(terminalObjects, "/org/freedesktop/ModemManager1/Call/9", callStateTerminated)
		caller := newFakeCaller(terminalObjects)
		provider := newTestProvider(caller)
		callID := ParseManagedObjects(terminalObjects, provider.ids).Calls[0].ID
		_, err := provider.HangupCall(context.Background(), domain.CallCommandRequest{
			RequestID: "request-terminal-hangup",
			CallID:    callID,
		})
		assertOperationError(t, err, domain.ErrorConflict, "hangup_call")
		assertMethods(t, caller.invocations(), objectManagerInterface+".GetManagedObjects")
	})
}

func TestHangupFailureForcesModemResetAndRemainsRecordedAsFailure(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		objects := emptyLineObjects(true, false)
		callPath := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/7")
		addCall(objects, callPath, 4)
		caller := newFakeCaller(objects)
		caller.errors[callInterface+".Hangup"] = errors.New("voice service rejected hangup")
		caller.atResponses[quectelCallListQuery] = connectedTestCallList
		provider := newTestProvider(caller)
		callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID
		commandContext, cancelCommand := context.WithCancel(context.Background())
		cancelCommand()

		_, err := provider.HangupCall(
			commandContext,
			domain.CallCommandRequest{
				RequestID: "request-force-reset",
				CallID:    callID,
			},
		)
		assertOperationError(t, err, domain.ErrorVerification, "hangup_call")

		invocations := withoutRepeatedReads(caller.invocations())
		assertMethods(
			t,
			invocations,
			objectManagerInterface+".GetManagedObjects",
			callInterface+".Hangup",
			modemInterface+".Command",
			modemInterface+".Reset",
		)
		for _, invocation := range invocations {
			if invocation.ContextErr != nil {
				t.Fatalf("%s inherited a canceled command context: %v", invocation.Method, invocation.ContextErr)
			}
		}
		if invocations[3].Path != testModemPath {
			t.Fatalf(
				"forced Reset path = %q, want %q",
				invocations[3].Path,
				testModemPath,
			)
		}
	})
}

func TestRejectFailureUsesTheSameForcedTerminationPath(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		objects := emptyLineObjects(true, false)
		addCall(objects, "/org/freedesktop/ModemManager1/Call/7", 3)
		caller := newFakeCaller(objects)
		caller.errors[callInterface+".Hangup"] = errors.New("voice service rejected call rejection")
		caller.atResponses[quectelCallListQuery] = `+CLCC: 1,1,4,0,0,"+818012345678",145`
		provider := newTestProvider(caller)
		callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID

		_, err := provider.RejectCall(
			context.Background(),
			domain.CallCommandRequest{
				RequestID: "request-force-reject-reset",
				CallID:    callID,
			},
		)
		assertOperationError(t, err, domain.ErrorVerification, "reject_call")
		assertMethods(
			t,
			withoutRepeatedReads(caller.invocations()),
			objectManagerInterface+".GetManagedObjects",
			callInterface+".Hangup",
			modemInterface+".Command",
			modemInterface+".Reset",
		)
	})
}

func TestHangupOKWithoutTerminationForcesModemReset(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	addCall(objects, "/org/freedesktop/ModemManager1/Call/7", 4)
	caller := newFakeCaller(objects)
	provider := newTestProvider(caller)
	callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID

	_, err := provider.HangupCall(
		context.Background(),
		domain.CallCommandRequest{
			RequestID: "request-stuck-mm-call",
			CallID:    callID,
		},
	)
	assertOperationError(t, err, domain.ErrorVerification, "hangup_call")
	invocations := caller.invocations()
	if countMethod(invocations, callInterface+".Hangup") != 1 {
		t.Fatalf("Hangup calls = %d, want 1", countMethod(invocations, callInterface+".Hangup"))
	}
	if countMethod(invocations, modemInterface+".Reset") != 1 {
		t.Fatalf("Reset calls = %d, want 1", countMethod(invocations, modemInterface+".Reset"))
	}
	if countMethod(invocations, propertiesInterface+".GetAll") < 2 {
		t.Fatalf("state observations = %d, want at least 2", countMethod(
			invocations,
			propertiesInterface+".GetAll",
		))
	}
	if invocations[len(invocations)-1].Method != modemInterface+".Reset" {
		t.Fatalf("last method = %q, want Reset", invocations[len(invocations)-1].Method)
	}
}

func TestHangupAllowsBoundedStatePropagationBeforeReset(t *testing.T) {
	t.Parallel()

	objects := emptyLineObjects(true, false)
	addCall(objects, "/org/freedesktop/ModemManager1/Call/7", 4)
	caller := newFakeCaller(objects)
	caller.terminateAfterPoll = 2
	provider := newTestProvider(caller)
	callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID

	if _, err := provider.HangupCall(
		context.Background(),
		domain.CallCommandRequest{
			RequestID: "request-delayed-hangup",
			CallID:    callID,
		},
	); err != nil {
		t.Fatalf("HangupCall() error = %v", err)
	}
	invocations := caller.invocations()
	if countMethod(invocations, callInterface+".Hangup") != 1 {
		t.Fatalf("Hangup calls = %d, want 1", countMethod(invocations, callInterface+".Hangup"))
	}
	if countMethod(invocations, propertiesInterface+".GetAll") != 2 {
		t.Fatalf("call observations = %d, want 2", countMethod(
			invocations,
			propertiesInterface+".GetAll",
		))
	}
	if countMethod(invocations, modemInterface+".Reset") != 0 {
		t.Fatalf("Reset calls = %d, want 0", countMethod(invocations, modemInterface+".Reset"))
	}
}

func TestHangupReportsWhenForcedModemResetAlsoFails(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		objects := emptyLineObjects(true, false)
		addCall(objects, "/org/freedesktop/ModemManager1/Call/7", 4)
		caller := newFakeCaller(objects)
		caller.errors[callInterface+".Hangup"] = errors.New("voice service rejected hangup")
		caller.errors[modemInterface+".Reset"] = errors.New("modem reset failed")
		caller.atResponses[quectelCallListQuery] = connectedTestCallList
		provider := newTestProvider(caller)
		callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID

		_, err := provider.HangupCall(
			context.Background(),
			domain.CallCommandRequest{
				RequestID: "request-force-reset-failed",
				CallID:    callID,
			},
		)
		assertOperationError(t, err, domain.ErrorInternal, "hangup_call")
		assertMethods(
			t,
			withoutRepeatedReads(caller.invocations()),
			objectManagerInterface+".GetManagedObjects",
			callInterface+".Hangup",
			modemInterface+".Command",
			modemInterface+".Reset",
		)
	})
}

func TestHangupFailureOnRemotelyEndedCallDoesNotResetModem(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name    string
		removes bool
		reject  bool
		err     error
	}{
		{
			name: "hangup of terminated call",
			err: dbus.NewError(
				modemManagerCoreErrorPrefix+"WrongState",
				[]any{"call is already terminated"},
			),
		},
		{
			name:    "reject of removed call",
			removes: true,
			reject:  true,
			err:     removedObjectError("/org/freedesktop/ModemManager1/Call/7"),
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			objects := emptyLineObjects(true, false)
			state := int32(4)
			if test.reject {
				state = 3
			}
			addCall(objects, "/org/freedesktop/ModemManager1/Call/7", state)
			caller := newFakeCaller(objects)
			caller.hangupRaceErr = test.err
			caller.hangupRaceRemoves = test.removes
			provider := newTestProvider(caller)
			callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID
			request := domain.CallCommandRequest{
				RequestID: "request-remote-ended-" + test.name,
				CallID:    callID,
			}

			var err error
			if test.reject {
				_, err = provider.RejectCall(context.Background(), request)
			} else {
				_, err = provider.HangupCall(context.Background(), request)
			}
			if err != nil {
				t.Fatalf("termination error = %v", err)
			}
			if count := countMethod(caller.invocations(), modemInterface+".Reset"); count != 0 {
				t.Fatalf("Reset calls = %d, want 0", count)
			}
		})
	}
}

func TestSendDTMFUsesSequentialDigitsBeforeModemManager126(t *testing.T) {
	objects := emptyLineObjects(true, false)
	path := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/4")
	addCall(objects, path, 4)
	caller := newFakeCaller(objects)
	provider := newTestProvider(caller)
	callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID
	ctx := context.WithValue(context.Background(), contextKey{}, "dtmf-old")

	receipt, err := provider.SendDTMF(ctx, domain.DTMFRequest{
		RequestID: "request-dtmf",
		CallID:    callID,
		Digits:    "12a#",
	})
	if err != nil {
		t.Fatalf("SendDTMF: %v", err)
	}
	if receipt.ResourceID != callID {
		t.Fatalf("receipt = %+v", receipt)
	}
	calls := caller.invocations()
	assertMethods(t, calls,
		objectManagerInterface+".GetManagedObjects",
		introspectableInterface+".Introspect",
		propertiesInterface+".Get",
		callInterface+".SendDtmf",
		callInterface+".SendDtmf",
		callInterface+".SendDtmf",
		callInterface+".SendDtmf",
	)
	wantDigits := []string{"1", "2", "A", "#"}
	for index, digit := range wantDigits {
		invocation := calls[index+3]
		if len(invocation.Args) != 1 || invocation.Args[0] != digit {
			t.Fatalf("DTMF call %d args = %#v, want %q", index, invocation.Args, digit)
		}
	}
	assertContexts(t, calls, ctx)

	caller = newFakeCaller(objects)
	provider = newTestProvider(caller)
	_, err = provider.SendDTMF(context.Background(), domain.DTMFRequest{
		RequestID: "request-dtmf-invalid",
		CallID:    callID,
		Digits:    "12X",
	})
	assertOperationError(t, err, domain.ErrorInvalidArgument, "send_dtmf")
	if len(caller.invocations()) != 0 {
		t.Fatalf("invalid DTMF reached D-Bus: %#v", caller.invocations())
	}
}

func TestSendDTMFUsesFullSequenceWithModemManager126(t *testing.T) {
	objects := emptyLineObjects(true, false)
	path := dbus.ObjectPath("/org/freedesktop/ModemManager1/Call/4")
	addCall(objects, path, 4)
	caller := newFakeCaller(objects)
	caller.runtimeVersion = "1.26.0"
	provider := newTestProvider(caller)
	callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID

	_, err := provider.SendDTMF(context.Background(), domain.DTMFRequest{
		RequestID: "request-dtmf-new",
		CallID:    callID,
		Digits:    "12a#",
	})
	if err != nil {
		t.Fatalf("SendDTMF: %v", err)
	}
	calls := caller.invocations()
	assertMethods(t, calls,
		objectManagerInterface+".GetManagedObjects",
		introspectableInterface+".Introspect",
		propertiesInterface+".Get",
		callInterface+".SendDtmf",
	)
	if len(calls[3].Args) != 1 || calls[3].Args[0] != "12A#" {
		t.Fatalf("DTMF args = %#v", calls[3].Args)
	}
}

func TestSendDTMFGatesMissingIntrospectedMethod(t *testing.T) {
	objects := emptyLineObjects(true, false)
	addCall(objects, "/org/freedesktop/ModemManager1/Call/4", 4)
	caller := newFakeCaller(objects)
	caller.callIntrospection = `<node>
		<interface name="org.freedesktop.ModemManager1.Call">
			<method name="Start"/>
		</interface>
	</node>`
	provider := newTestProvider(caller)
	callID := ParseManagedObjects(objects, provider.ids).Calls[0].ID

	_, err := provider.SendDTMF(context.Background(), domain.DTMFRequest{
		RequestID: "request-dtmf-unsupported",
		CallID:    callID,
		Digits:    "1",
	})
	assertOperationError(t, err, domain.ErrorNotSupported, "send_dtmf")
	assertMethods(t, caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		introspectableInterface+".Introspect",
	)
}

func TestVersionAtLeastUsesMajorMinorAndRejectsUnknownVersions(t *testing.T) {
	tests := []struct {
		version string
		want    bool
	}{
		{version: "1.25.99", want: false},
		{version: "1.26.0", want: true},
		{version: "1.26.0-custom", want: true},
		{version: "2.0.0", want: true},
		{version: "", want: false},
		{version: "development", want: false},
	}
	for _, test := range tests {
		if got := versionAtLeast(test.version, 1, 26); got != test.want {
			t.Fatalf("versionAtLeast(%q) = %t, want %t", test.version, got, test.want)
		}
	}
}

func TestSendMessageUsesMessagingCreateThenSmsSend(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(false, true))
	provider := newTestProvider(caller)
	lineID := parsedLineID(caller.objects, provider.ids)

	receipt, err := provider.SendMessage(context.Background(), domain.SendMessageRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "request-sms",
		LineID:                lineID,
		Number:                "+818012345678",
		Text:                  "hello",
	})
	if err != nil {
		t.Fatalf("SendMessage: %v", err)
	}
	if receipt.RequestID != "request-sms" ||
		!strings.HasPrefix(receipt.ResourceID, "message_") ||
		strings.Contains(receipt.ResourceID, "/") {
		t.Fatalf("unexpected receipt: %+v", receipt)
	}
	calls := caller.invocations()
	assertMethods(t, calls,
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".Create",
		smsInterface+".Send",
	)
	properties := calls[1].Args[0].(map[string]dbus.Variant)
	if properties["number"].Value() != "+818012345678" || properties["text"].Value() != "hello" {
		t.Fatalf("Create SMS properties = %#v", properties)
	}
	if _, found := properties["delivery-report-request"]; found {
		t.Fatalf("default Create unexpectedly requested a delivery report: %#v", properties)
	}
	if calls[2].Path != caller.createdMessagePath {
		t.Fatalf("Send SMS path = %q", calls[2].Path)
	}
}

func TestSendMessageRequestsDeliveryReportWhenEnabled(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(false, true))
	provider := newTestProvider(caller)

	receipt, err := provider.SendMessage(context.Background(), domain.SendMessageRequest{
		ExpectedSIMIdentifier:   testSIMIdentifier,
		RequestID:               "request-sms-report",
		LineID:                  parsedLineID(caller.objects, provider.ids),
		Number:                  "+818012345678",
		Text:                    "hello",
		DeliveryReportRequested: true,
	})
	if err != nil {
		t.Fatalf("SendMessage: %v", err)
	}
	if receipt.DeliveryReportUnsupported {
		t.Fatalf("receipt = %+v", receipt)
	}
	calls := caller.invocations()
	properties := calls[1].Args[0].(map[string]dbus.Variant)
	if value, found := properties["delivery-report-request"]; !found || value.Value() != true {
		t.Fatalf("Create SMS properties = %#v", properties)
	}
}

func TestSendMessageFallsBackOnlyAfterExplicitDeliveryReportRejection(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(false, true))
	caller.errorSequences[smsInterface+".Send"] = []error{
		dbus.NewError(
			"org.freedesktop.ModemManager1.Error.Message.Unknown",
			[]any{"Unknown message error: 50"},
		),
		nil,
	}
	provider := newTestProvider(caller)

	receipt, err := provider.SendMessage(context.Background(), domain.SendMessageRequest{
		ExpectedSIMIdentifier:   testSIMIdentifier,
		RequestID:               "request-sms-report-fallback",
		LineID:                  parsedLineID(caller.objects, provider.ids),
		Number:                  "+818012345678",
		Text:                    "hello",
		DeliveryReportRequested: true,
	})
	if err != nil {
		t.Fatalf("SendMessage: %v", err)
	}
	if !receipt.DeliveryReportUnsupported {
		t.Fatalf("receipt = %+v", receipt)
	}
	calls := caller.invocations()
	assertMethods(t, calls,
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".Create",
		smsInterface+".Send",
		messagingInterface+".Delete",
		messagingInterface+".Create",
		smsInterface+".Send",
	)
	first := calls[1].Args[0].(map[string]dbus.Variant)
	second := calls[4].Args[0].(map[string]dbus.Variant)
	if _, found := first["delivery-report-request"]; !found {
		t.Fatalf("first Create properties = %#v", first)
	}
	if _, found := second["delivery-report-request"]; found {
		t.Fatalf("fallback Create properties = %#v", second)
	}
}

func TestSendMessageDeliveryReportRetryBoundaries(t *testing.T) {
	for _, test := range []struct {
		name      string
		text      string
		wantRetry bool
	}{
		{"350 ASCII characters", strings.Repeat("a", 350), false},
		{"160 GSM septets", strings.Repeat("é", 160), true},
		{"161 GSM septets", strings.Repeat("é", 161), false},
		{"160 septets with euro", strings.Repeat("a", 158) + "€", true},
		{"161 septets with euro", strings.Repeat("a", 159) + "€", false},
		{"70 UTF-16 units", strings.Repeat("€", 69) + "界", true},
		{"71 UTF-16 units", strings.Repeat("€", 70) + "界", false},
		{"35 surrogate pairs", strings.Repeat("🙂", 35), true},
		{"35 surrogate pairs and one ASCII character", strings.Repeat("🙂", 35) + "a", false},
	} {
		t.Run(test.name, func(t *testing.T) {
			caller := newFakeCaller(emptyLineObjects(false, true))
			caller.errorSequences[smsInterface+".Send"] = []error{
				dbus.NewError(messageErrorPrefix+"Unknown", []any{"+CMS ERROR: 50"}),
			}
			provider := newTestProvider(caller)
			receipt, err := provider.SendMessage(context.Background(), domain.SendMessageRequest{
				RequestID:               "request-sms-boundary",
				LineID:                  parsedLineID(caller.objects, provider.ids),
				ExpectedSIMIdentifier:   testSIMIdentifier,
				Number:                  "+818012345678",
				Text:                    test.text,
				DeliveryReportRequested: true,
			})
			sends := countMethod(caller.invocations(), smsInterface+".Send")
			if test.wantRetry {
				if sends != 2 || err != nil || !receipt.DeliveryReportUnsupported {
					t.Fatalf("Send calls = %d, receipt = %+v, error = %v; want one successful retry", sends, receipt, err)
				}
				return
			}
			var sendErr *domain.MessageSendError
			if sends != 1 || !errors.As(err, &sendErr) || sendErr.Outcome != domain.MessageSendUnknown {
				t.Fatalf("Send calls = %d, error = %#v; want one send and unknown outcome", sends, err)
			}
		})
	}
}

func TestSendMessageMultipartFallsBackWhenCreateRejectsReport(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(false, true))
	caller.errorSequences[messagingInterface+".Create"] = []error{
		dbus.NewError(modemManagerCoreErrorPrefix+"Unsupported", nil),
	}
	provider := newTestProvider(caller)
	receipt, err := provider.SendMessage(context.Background(), domain.SendMessageRequest{
		RequestID:               "request-sms-create-fallback",
		LineID:                  parsedLineID(caller.objects, provider.ids),
		ExpectedSIMIdentifier:   testSIMIdentifier,
		Number:                  "+818012345678",
		Text:                    strings.Repeat("a", 350),
		DeliveryReportRequested: true,
	})
	if err != nil || !receipt.DeliveryReportUnsupported {
		t.Fatalf("SendMessage() = %+v, %v", receipt, err)
	}
	calls := caller.invocations()
	assertMethods(t, calls,
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".Create",
		messagingInterface+".Create",
		smsInterface+".Send",
	)
	properties := calls[2].Args[0].(map[string]dbus.Variant)
	if _, found := properties["delivery-report-request"]; found {
		t.Fatalf("fallback Create properties = %#v", properties)
	}
}

func TestSendMessageDoesNotRetryAmbiguousDeliveryReportFailure(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(false, true))
	caller.errors[smsInterface+".Send"] = dbus.NewError(
		"org.freedesktop.ModemManager1.Error.Message.NetworkTimeout",
		[]any{"network timeout"},
	)
	provider := newTestProvider(caller)

	_, err := provider.SendMessage(context.Background(), domain.SendMessageRequest{
		ExpectedSIMIdentifier:   testSIMIdentifier,
		RequestID:               "request-sms-report-timeout",
		LineID:                  parsedLineID(caller.objects, provider.ids),
		Number:                  "+818012345678",
		Text:                    "hello",
		DeliveryReportRequested: true,
	})
	assertOperationError(t, err, domain.ErrorUnavailable, "send_message")
	var sendError *domain.MessageSendError
	if !errors.As(err, &sendError) || sendError.Outcome != domain.MessageSendUnknown {
		t.Fatalf("SendMessage() error = %#v, want unknown outcome", err)
	}
	assertMethods(t, caller.invocations(),
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".Create",
		smsInterface+".Send",
		messagingInterface+".Delete",
	)
}

func TestSendMessageFailureDeletesUnsentSMSWithoutFallback(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(false, true))
	caller.errors[smsInterface+".Send"] = dbus.NewError(
		"org.freedesktop.ModemManager1.Error.Core.WrongState",
		[]any{"wrong state"},
	)
	provider := newTestProvider(caller)

	_, err := provider.SendMessage(context.Background(), domain.SendMessageRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "request-sms-fail",
		LineID:                parsedLineID(caller.objects, provider.ids),
		Number:                "+818012345678",
		Text:                  "hello",
	})
	assertOperationError(t, err, domain.ErrorFailedPrecondition, "send_message")
	calls := caller.invocations()
	assertMethods(t, calls,
		objectManagerInterface+".GetManagedObjects",
		messagingInterface+".Create",
		smsInterface+".Send",
		messagingInterface+".Delete",
	)
	if calls[3].Path != testModemPath ||
		len(calls[3].Args) != 1 ||
		calls[3].Args[0] != caller.createdMessagePath {
		t.Fatalf("Delete invocation = %+v, want the created SMS on the line", calls[3])
	}
}

func TestMessageSentAfterTheRequestGaveUpIsStillReported(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(false, true))
	messagePath := caller.createdMessagePath
	caller.messageLists[testModemPath] = []dbus.ObjectPath{messagePath}
	caller.externalMessages[messagePath] = Properties{
		"Number":  dbus.MakeVariant("+818012345678"),
		"Text":    dbus.MakeVariant("slow network"),
		"PduType": dbus.MakeVariant(uint32(2)),
		"State":   dbus.MakeVariant(uint32(4)),
	}
	requestContext, giveUp := context.WithCancel(context.Background())
	defer giveUp()
	caller.onSend = giveUp
	caller.errors[smsInterface+".Send"] = context.Canceled
	provider := newTestProvider(caller)

	_, err := provider.SendMessage(requestContext, domain.SendMessageRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "request-sms-slow",
		LineID:                parsedLineID(caller.objects, provider.ids),
		Number:                "+818012345678",
		Text:                  "slow network",
	})
	var sendError *domain.MessageSendError
	if !errors.As(err, &sendError) || sendError.Outcome != domain.MessageSendUnknown {
		t.Fatalf("SendMessage() error = %#v, want unknown outcome", err)
	}

	caller.externalMessages[messagePath]["State"] = dbus.MakeVariant(uint32(5))
	snapshot, err := provider.Snapshot(context.Background())
	if err != nil {
		t.Fatalf("Snapshot() error = %v", err)
	}
	if len(snapshot.Messages) != 1 ||
		snapshot.Messages[0].State != "sent" ||
		snapshot.Messages[0].Text != "slow network" {
		t.Fatalf("messages = %+v, want the SMS the modem sent", snapshot.Messages)
	}
}

func TestSendMessageReportsSendAndCleanupFailuresTogether(t *testing.T) {
	caller := newFakeCaller(emptyLineObjects(false, true))
	caller.errors[smsInterface+".Send"] = dbus.NewError(
		"org.freedesktop.ModemManager1.Error.Core.WrongState",
		[]any{"wrong state"},
	)
	caller.errors[messagingInterface+".Delete"] = errors.New("delete failed")
	provider := newTestProvider(caller)
	commandContext, cancelCommand := context.WithCancel(context.Background())
	defer cancelCommand()
	caller.onSend = cancelCommand

	_, err := provider.SendMessage(commandContext, domain.SendMessageRequest{
		ExpectedSIMIdentifier: testSIMIdentifier,
		RequestID:             "request-sms-fail-cleanup",
		LineID:                parsedLineID(caller.objects, provider.ids),
		Number:                "+818012345678",
		Text:                  "hello",
	})
	assertOperationError(t, err, domain.ErrorFailedPrecondition, "send_message")
	if !strings.Contains(err.Error(), "remove the unsent SMS") {
		t.Fatalf("error = %v, want the cleanup failure reported", err)
	}
	calls := caller.invocations()
	if calls[len(calls)-1].Method != messagingInterface+".Delete" {
		t.Fatalf("last method = %q, want Delete", calls[len(calls)-1].Method)
	}
	if err := calls[len(calls)-1].ContextErr; err != nil {
		t.Fatalf("SMS cleanup inherited a canceled request context: %v", err)
	}
}

func TestProviderMapsContextAndDBusErrorsToTypedErrors(t *testing.T) {
	tests := []struct {
		name string
		err  error
		code domain.ErrorCode
	}{
		{
			name: "context deadline",
			err:  context.DeadlineExceeded,
			code: domain.ErrorUnavailable,
		},
		{
			name: "not found",
			err:  dbus.NewError("org.freedesktop.ModemManager1.Error.Core.NotFound", nil),
			code: domain.ErrorNotFound,
		},
		{
			name: "unsupported",
			err:  dbus.NewError("org.freedesktop.DBus.Error.UnknownMethod", nil),
			code: domain.ErrorNotSupported,
		},
		{
			name: "permission",
			err:  dbus.NewError("org.freedesktop.ModemManager1.Error.Core.Unauthorized", nil),
			code: domain.ErrorPermissionDenied,
		},
		{
			name: "SIM precondition",
			err:  dbus.NewError("org.freedesktop.ModemManager1.Error.MobileEquipment.SimPin", nil),
			code: domain.ErrorFailedPrecondition,
		},
		{
			name: "network rejected",
			err:  dbus.NewError("org.freedesktop.ModemManager1.Error.MobileEquipment.MissingOrUnknownApn", nil),
			code: domain.ErrorNetworkRejected,
		},
		{
			name: "internal",
			err:  errors.New("broken transport"),
			code: domain.ErrorInternal,
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			caller := newFakeCaller(ManagedObjects{})
			caller.errors[objectManagerInterface+".GetManagedObjects"] = test.err
			provider := newTestProvider(caller)
			_, err := provider.Snapshot(context.Background())
			assertOperationError(t, err, test.code, "snapshot")
		})
	}
}

func TestProviderRequiresRequestContextAndCaller(t *testing.T) {
	provider := newTestProvider(nil)
	_, err := provider.Snapshot(context.Background())
	assertOperationError(t, err, domain.ErrorUnavailable, "snapshot")

	provider = newTestProvider(newFakeCaller(ManagedObjects{}))
	_, err = provider.Snapshot(nil)
	assertOperationError(t, err, domain.ErrorInvalidArgument, "snapshot")
}

type contextKey struct{}

var (
	testModemPath = dbus.ObjectPath("/org/freedesktop/ModemManager1/Modem/0")
	testSIMPath   = dbus.ObjectPath("/org/freedesktop/ModemManager1/SIM/0")
)

func newTestProvider(caller Caller) *Provider {
	return newProvider(
		caller,
		newInstanceIDsForTest("bus-1/:1.41"),
	)
}

func newFakeCaller(objects ManagedObjects) *fakeCaller {
	return &fakeCaller{
		objects:            objects,
		ownerName:          ":1.41",
		busID:              "bus-1",
		createdCallPath:    "/org/freedesktop/ModemManager1/Call/99",
		createdMessagePath: "/org/freedesktop/ModemManager1/SMS/99",
		runtimeVersion:     "1.24.2",
		callIntrospection: `<node>
			<interface name="org.freedesktop.ModemManager1.Call">
				<method name="SendDtmf"/>
			</interface>
		</node>`,
		externalSIMs:     make(map[dbus.ObjectPath]Properties),
		externalCalls:    make(map[dbus.ObjectPath]Properties),
		externalMessages: make(map[dbus.ObjectPath]Properties),
		callLists:        make(map[dbus.ObjectPath][]dbus.ObjectPath),
		messageLists:     make(map[dbus.ObjectPath][]dbus.ObjectPath),
		signalAfterSetup: make(map[dbus.ObjectPath]Properties),
		atResponses:      make(map[string]string),
		atResponsesAfter: make(map[string]string),
		atCommandErrors:  make(map[string]error),
		errors:           make(map[string]error),
		errorSequences:   make(map[string][]error),
	}
}

// connectedTestCallList is the modem's own list while the addCall call is up.
const connectedTestCallList = `+CLCC: 1,1,0,0,0,"+818012345678",145`

// withoutRepeatedReads keeps one of consecutive identical calls, so polling
// can be compared as one step.
func withoutRepeatedReads(invocations []dbusInvocation) []dbusInvocation {
	return slices.CompactFunc(invocations, func(left, right dbusInvocation) bool {
		return left.Method == right.Method && left.Path == right.Path
	})
}

// testSIMIdentifier is the SIM the line fixtures carry.
const testSIMIdentifier = "8986012345678901234"

func emptyLineObjects(voice, messaging bool) ManagedObjects {
	interfaces := Interfaces{
		modemInterface: {
			"Manufacturer":        dbus.MakeVariant("Quectel"),
			"Model":               dbus.MakeVariant("EG25-G"),
			"EquipmentIdentifier": dbus.MakeVariant("867530900000001"),
			"DeviceIdentifier":    dbus.MakeVariant("device-0"),
			"Physdev":             dbus.MakeVariant("/sys/devices/usb1/1-2"),
			"PrimaryPort":         dbus.MakeVariant("cdc-wdm0"),
			"State":               dbus.MakeVariant(int32(8)),
			"Sim":                 dbus.MakeVariant(testSIMPath),
		},
	}
	if voice {
		interfaces[voiceInterface] = Properties{
			"Calls": dbus.MakeVariant([]dbus.ObjectPath{}),
		}
	}
	if messaging {
		interfaces[messagingInterface] = Properties{
			"Messages": dbus.MakeVariant([]dbus.ObjectPath{}),
		}
	}
	return ManagedObjects{
		testModemPath: interfaces,
		testSIMPath: {
			simInterface: {
				"SimIdentifier": dbus.MakeVariant("8986012345678901234"),
			},
		},
	}
}

func addCall(objects ManagedObjects, path dbus.ObjectPath, state int32) {
	modem := objects[testModemPath]
	if _, ok := modem[voiceInterface]; !ok {
		modem[voiceInterface] = Properties{}
	}
	paths, _ := objectPathValuesProperty(modem[voiceInterface], "Calls")
	paths = append(paths, path)
	modem[voiceInterface]["Calls"] = dbus.MakeVariant(paths)
	objects[path] = Interfaces{
		callInterface: {
			"Number":    dbus.MakeVariant("+818012345678"),
			"Direction": dbus.MakeVariant(int32(1)),
			"State":     dbus.MakeVariant(state),
		},
	}
}

func addMessage(objects ManagedObjects, path dbus.ObjectPath, pduType, state uint32, text string) {
	modem := objects[testModemPath]
	if _, ok := modem[messagingInterface]; !ok {
		modem[messagingInterface] = Properties{}
	}
	paths, _ := objectPathValuesProperty(modem[messagingInterface], "Messages")
	paths = append(paths, path)
	modem[messagingInterface]["Messages"] = dbus.MakeVariant(paths)
	objects[path] = Interfaces{
		smsInterface: {
			"Number":    dbus.MakeVariant("+818012345678"),
			"Text":      dbus.MakeVariant(text),
			"PduType":   dbus.MakeVariant(pduType),
			"State":     dbus.MakeVariant(state),
			"Timestamp": dbus.MakeVariant("2026-07-23T10:00:00+09:00"),
		},
	}
}

func parsedLineID(objects ManagedObjects, ids *instanceIDs) string {
	return ParseManagedObjects(objects, ids).Lines[0].ID
}

func assertMethods(t *testing.T, calls []dbusInvocation, methods ...string) {
	t.Helper()
	if len(calls) != len(methods) {
		t.Fatalf("D-Bus call count = %d, want %d: %#v", len(calls), len(methods), calls)
	}
	for index, method := range methods {
		if calls[index].Method != method {
			t.Fatalf("D-Bus call %d method = %q, want %q", index, calls[index].Method, method)
		}
		if calls[index].Flags != dbus.FlagNoAutoStart {
			t.Fatalf("D-Bus call %d flags = %v", index, calls[index].Flags)
		}
	}
}

func countMethod(calls []dbusInvocation, method string) int {
	count := 0
	for _, call := range calls {
		if call.Method == method {
			count++
		}
	}
	return count
}

func assertContexts(t *testing.T, calls []dbusInvocation, want context.Context) {
	t.Helper()
	for index, call := range calls {
		if call.Context != want {
			t.Fatalf("D-Bus call %d did not receive request context", index)
		}
	}
}

func assertOperationError(t *testing.T, err error, code domain.ErrorCode, operation string) {
	t.Helper()
	operationError, ok := domain.AsOperationError(err)
	if !ok {
		t.Fatalf("expected OperationError, got %T: %v", err, err)
	}
	if operationError.Code != code || operationError.Operation != operation {
		t.Fatalf("unexpected OperationError: %+v", operationError)
	}
}

func TestRefusedExtendedSignalSetupIsRetriedAndUnsupportedIsNot(t *testing.T) {
	for _, test := range []struct {
		name, dbusError string
		retried         bool
	}{
		{"refused by the host", dbusErrorPrefix + "AccessDenied", true},
		{"unsupported by the modem", modemManagerCoreErrorPrefix + "Unsupported", false},
	} {
		t.Run(test.name, func(t *testing.T) {
			objects := emptyLineObjects(true, true)
			objects[testModemPath][signalInterface] = Properties{
				"Rate": dbus.MakeVariant(uint32(0)),
			}
			caller := newFakeCaller(objects)
			caller.errors[signalInterface+".Setup"] = dbus.NewError(test.dbusError, []any{"setup failed"})
			provider := newTestProvider(caller)
			now := time.Date(2026, 11, 12, 1, 2, 3, 0, time.UTC)
			provider.now = func() time.Time { return now }

			setups := func() int {
				caller.resetInvocations()
				if _, err := provider.Snapshot(context.Background()); err != nil {
					t.Fatalf("Snapshot() error = %v", err)
				}
				count := 0
				for _, invocation := range caller.invocations() {
					if invocation.Method == signalInterface+".Setup" {
						count++
					}
				}
				return count
			}

			if got := setups(); got != 1 {
				t.Fatalf("first snapshot Setup calls = %d, want 1", got)
			}
			now = now.Add(signalSetupRetryDelay)
			if got := setups(); got != 0 {
				t.Fatalf("Setup calls after the ordinary retry delay = %d, want 0", got)
			}
			now = now.Add(signalSetupDeniedRetryDelay)
			want := 0
			if test.retried {
				want = 1
			}
			if got := setups(); got != want {
				t.Fatalf("Setup calls after the refusal retry delay = %d, want %d", got, want)
			}
		})
	}
}

func TestDialAndMessageAreRefusedBeforeTheModemWhenTheSIMChanged(t *testing.T) {
	for _, expected := range []string{"8986000000000000000", ""} {
		caller := newFakeCaller(emptyLineObjects(true, true))
		provider := newTestProvider(caller)
		lineID := parsedLineID(caller.objects, provider.ids)

		_, callErr := provider.StartCall(context.Background(), domain.StartCallRequest{
			RequestID:             "request-dial-swapped",
			LineID:                lineID,
			Number:                "+818012345678",
			ExpectedSIMIdentifier: expected,
		})
		_, messageErr := provider.SendMessage(context.Background(), domain.SendMessageRequest{
			RequestID:             "request-sms-swapped",
			LineID:                lineID,
			Number:                "+818012345678",
			Text:                  "hello",
			ExpectedSIMIdentifier: expected,
		})
		for name, err := range map[string]error{"StartCall": callErr, "SendMessage": messageErr} {
			operationError, ok := domain.AsOperationError(err)
			if !ok || operationError.Code != domain.ErrorConflict {
				t.Fatalf("expected SIM %q: %s error = %v, want a conflict", expected, name, err)
			}
		}
		var sendError *domain.MessageSendError
		if !errors.As(messageErr, &sendError) || sendError.Outcome != domain.MessageNotSent {
			t.Fatalf("SendMessage() error = %#v, want not_sent outcome", messageErr)
		}
		for _, invocation := range caller.invocations() {
			switch invocation.Method {
			case voiceInterface + ".CreateCall", callInterface + ".Start",
				messagingInterface + ".Create", smsInterface + ".Send":
				t.Fatalf("expected SIM %q: %s reached the modem", expected, invocation.Method)
			}
		}
	}
}
