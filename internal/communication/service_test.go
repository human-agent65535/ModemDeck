package communication

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/agentclient"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/store"
	"log/slog"
)

type fakeAgent struct {
	health                           agentclient.Health
	healthError                      error
	snapshot                         agentclient.Snapshot
	snapshotError                    error
	startResult                      agentclient.CommandReceipt
	startError                       error
	snapshotAfterStart               *agentclient.Snapshot
	startRequests                    []agentclient.StartCallRequest
	actionResult                     agentclient.CommandReceipt
	actionError                      error
	actionCallID                     string
	actionName                       string
	actionRequest                    agentclient.CallActionRequest
	actionRequests                   []agentclient.CallActionRequest
	dtmfResult                       agentclient.CommandReceipt
	dtmfError                        error
	dtmfCallID                       string
	dtmfRequest                      agentclient.DTMFRequest
	messageResult                    agentclient.CommandReceipt
	messageError                     error
	messageRequests                  []agentclient.SendMessageRequest
	deviceConfiguration              agentclient.DeviceConfiguration
	deviceConfigurationError         error
	deviceConfigurationLineIDs       []string
	applyDeviceConfigurationRequests []agentclient.ApplyDeviceConfigurationRequest
	applyDeviceConfigurationError    error
}

type messageDeletingAgent struct {
	*fakeAgent
	deleted chan string
	err     error
}

type snapshotBarrierAgent struct {
	*fakeAgent
	snapshotStarted chan struct{}
	releaseSnapshot chan struct{}
	startCalled     chan struct{}
	snapshotCalls   int
}

func (agent *messageDeletingAgent) DeleteMessage(_ context.Context, messageID string) error {
	agent.deleted <- messageID
	return agent.err
}

func (agent *snapshotBarrierAgent) Snapshot(ctx context.Context) (agentclient.Snapshot, error) {
	agent.snapshotCalls++
	if agent.snapshotCalls == 1 {
		close(agent.snapshotStarted)
		select {
		case <-agent.releaseSnapshot:
		case <-ctx.Done():
			return agentclient.Snapshot{}, ctx.Err()
		}
	}
	return agent.fakeAgent.Snapshot(ctx)
}

func (agent *snapshotBarrierAgent) StartCall(
	ctx context.Context,
	request agentclient.StartCallRequest,
) (agentclient.CommandReceipt, error) {
	close(agent.startCalled)
	return agent.fakeAgent.StartCall(ctx, request)
}

func (agent *fakeAgent) Health(context.Context) (agentclient.Health, error) {
	return agent.health, agent.healthError
}

func (agent *fakeAgent) Snapshot(context.Context) (agentclient.Snapshot, error) {
	return agent.snapshot, agent.snapshotError
}

func (agent *fakeAgent) StartCall(
	_ context.Context,
	request agentclient.StartCallRequest,
) (agentclient.CommandReceipt, error) {
	agent.startRequests = append(agent.startRequests, request)
	if agent.snapshotAfterStart != nil {
		agent.snapshot = *agent.snapshotAfterStart
	}
	return agent.startResult, agent.startError
}

func (agent *fakeAgent) CallAction(
	_ context.Context,
	callID string,
	action string,
	request agentclient.CallActionRequest,
) (agentclient.CommandReceipt, error) {
	agent.actionCallID = callID
	agent.actionName = action
	agent.actionRequest = request
	agent.actionRequests = append(agent.actionRequests, request)
	return agent.actionResult, agent.actionError
}

func (agent *fakeAgent) SendDTMF(
	_ context.Context,
	callID string,
	request agentclient.DTMFRequest,
) (agentclient.CommandReceipt, error) {
	agent.dtmfCallID = callID
	agent.dtmfRequest = request
	return agent.dtmfResult, agent.dtmfError
}

func (agent *fakeAgent) SendMessage(
	_ context.Context,
	request agentclient.SendMessageRequest,
) (agentclient.CommandReceipt, error) {
	agent.messageRequests = append(agent.messageRequests, request)
	return agent.messageResult, agent.messageError
}

func (agent *fakeAgent) DeviceConfiguration(
	_ context.Context,
	lineID string,
) (agentclient.DeviceConfiguration, error) {
	agent.deviceConfigurationLineIDs = append(agent.deviceConfigurationLineIDs, lineID)
	return agent.deviceConfiguration, agent.deviceConfigurationError
}

func (agent *fakeAgent) ApplyDeviceConfiguration(
	_ context.Context,
	lineID string,
	request agentclient.ApplyDeviceConfigurationRequest,
) (agentclient.DeviceConfiguration, error) {
	agent.deviceConfigurationLineIDs = append(agent.deviceConfigurationLineIDs, lineID)
	agent.applyDeviceConfigurationRequests = append(agent.applyDeviceConfigurationRequests, request)
	return agent.deviceConfiguration, agent.applyDeviceConfigurationError
}

type fakeRepository struct {
	snapshot                    store.HardwareSnapshot
	snapshotResult              store.HardwareSnapshotResult
	snapshotError               error
	lines                       []store.LineSummary
	linesError                  error
	message                     store.Message
	messageInput                store.HardwareMessage
	messageError                error
	call                        store.Call
	callInput                   store.HardwareCall
	callError                   error
	target                      store.CallControlTarget
	targetError                 error
	activeCalls                 []store.Call
	activeCallsError            error
	commands                    map[string]store.HardwareCommand
	globalCallSettings          store.GlobalCallSettings
	lineCallPolicies            map[string]store.LineCallPolicy
	messageDeliveryPolicies     map[string]store.MessageDeliveryPolicy
	messageDeliveryPolicyError  error
	incomingCallActions         []store.IncomingCallAction
	finishedIncomingCallActions []store.IncomingCallAction
}

type fakeCallLifecycleObserver struct {
	snapshots   [][]store.Call
	err         error
	onReconcile func()
}

func (observer *fakeCallLifecycleObserver) ReconcileAuthoritativeCalls(
	_ context.Context,
	calls []store.Call,
) error {
	observer.snapshots = append(observer.snapshots, append([]store.Call(nil), calls...))
	if observer.onReconcile != nil {
		observer.onReconcile()
	}
	return observer.err
}

func (repository *fakeRepository) ApplyHardwareSnapshotWithResult(
	ctx context.Context,
	snapshot store.HardwareSnapshot,
) (store.HardwareSnapshotResult, error) {
	repository.snapshot = snapshot
	if repository.snapshotError != nil {
		return repository.snapshotResult, repository.snapshotError
	}
	if repository.snapshotResult.LineIDsByEndpoint == nil {
		repository.snapshotResult.LineIDsByEndpoint = make(map[string]string, len(snapshot.Lines))
		for _, line := range snapshot.Lines {
			repository.snapshotResult.LineIDsByEndpoint[line.ID] = line.ID
		}
	}
	for _, call := range snapshot.Calls {
		if strings.TrimSpace(call.RequestID) == "" {
			continue
		}
		if lineID := repository.snapshotResult.LineIDsByEndpoint[call.EndpointLineID]; lineID != "" {
			call.LineID = lineID
		}
		if _, err := repository.UpsertHardwareCall(ctx, call); err != nil {
			return repository.snapshotResult, err
		}
	}
	return repository.snapshotResult, nil
}

func (repository *fakeRepository) Lines(context.Context) ([]store.LineSummary, error) {
	return append([]store.LineSummary(nil), repository.lines...), repository.linesError
}

func (repository *fakeRepository) UpsertHardwareMessage(
	_ context.Context,
	message store.HardwareMessage,
) (store.Message, bool, error) {
	repository.messageInput = message
	if repository.message.ID == 0 {
		repository.message = store.Message{
			ID:                1,
			RequestID:         message.RequestID,
			LineID:            message.LineID,
			EndpointLineID:    message.EndpointLineID,
			EndpointMessageID: message.EndpointMessageID,
			Peer:              message.Number,
			Content:           message.Text,
			Direction:         message.Direction,
			State:             message.State,
			DeliveryStatus:    message.DeliveryStatus,
		}
	}
	return repository.message, true, repository.messageError
}

func (repository *fakeRepository) UpsertHardwareCall(
	_ context.Context,
	call store.HardwareCall,
) (store.Call, error) {
	repository.callInput = call
	if repository.call.ID == "" {
		repository.call = store.Call{
			ID:             call.AppID,
			RequestID:      call.RequestID,
			LineID:         call.LineID,
			EndpointLineID: call.EndpointLineID,
			LocalPhone:     call.LocalPhone,
			LineIMSI:       call.LineIMSI,
			LineICCID:      call.LineICCID,
			Direction:      call.Direction,
			RemoteNumber:   call.Number,
			EndpointCallID: call.EndpointCallID,
			Phase:          call.Phase,
			Revision:       call.Revision,
			Bearer:         call.Bearer,
		}
	}
	return repository.call, repository.callError
}

func (repository *fakeRepository) CallControlTarget(context.Context, string) (store.CallControlTarget, error) {
	return repository.target, repository.targetError
}

func (repository *fakeRepository) ActiveCalls(context.Context) ([]store.Call, error) {
	return repository.activeCalls, repository.activeCallsError
}

func (repository *fakeRepository) BeginHardwareCommand(
	_ context.Context,
	requestID, operation string,
	digest []byte,
) (store.HardwareCommand, bool, error) {
	if repository.commands == nil {
		repository.commands = make(map[string]store.HardwareCommand)
	}
	if existing, ok := repository.commands[requestID]; ok {
		if existing.Operation != operation || !bytes.Equal(existing.PayloadDigest, digest) {
			return store.HardwareCommand{}, false, store.ErrHardwareCommandConflict
		}
		return existing, false, nil
	}
	command := store.HardwareCommand{
		RequestID:     requestID,
		Operation:     operation,
		PayloadDigest: append([]byte(nil), digest...),
		Status:        store.HardwareCommandPending,
	}
	repository.commands[requestID] = command
	return command, true, nil
}

func (repository *fakeRepository) HardwareCommand(
	_ context.Context,
	requestID string,
) (store.HardwareCommand, error) {
	command, ok := repository.commands[requestID]
	if !ok {
		return store.HardwareCommand{}, store.ErrHardwareCommandConflict
	}
	command.PayloadDigest = append([]byte(nil), command.PayloadDigest...)
	return command, nil
}

func (repository *fakeRepository) FinishHardwareCommand(
	_ context.Context,
	requestID, status, resourceID, errorCode string,
) error {
	command, ok := repository.commands[requestID]
	if !ok {
		return store.ErrHardwareCommandConflict
	}
	command.Status = status
	command.ResourceID = resourceID
	command.ErrorCode = errorCode
	repository.commands[requestID] = command
	return nil
}

func (repository *fakeRepository) MessageByRequestID(context.Context, string) (store.Message, error) {
	if repository.message.ID == 0 {
		return store.Message{}, store.ErrMessageNotFound
	}
	return repository.message, nil
}

func (repository *fakeRepository) CallByRequestID(context.Context, string) (store.Call, error) {
	if repository.call.ID == "" {
		return store.Call{}, store.ErrCallNotFound
	}
	return repository.call, nil
}

func (repository *fakeRepository) CallByID(_ context.Context, id string) (store.Call, error) {
	if repository.call.ID == "" || repository.call.ID != id {
		return store.Call{}, store.ErrCallNotFound
	}
	return repository.call, nil
}

func (repository *fakeRepository) GlobalCallSettings(
	context.Context,
) (store.GlobalCallSettings, error) {
	if repository.globalCallSettings.Revision == 0 {
		repository.globalCallSettings = store.GlobalCallSettings{
			ReceiveCalls: true,
			Revision:     1,
		}
	}
	return repository.globalCallSettings, nil
}

func (repository *fakeRepository) UpdateGlobalCallSettings(
	_ context.Context,
	receiveCalls bool,
	expectedRevision int64,
) (store.GlobalCallSettings, error) {
	current, _ := repository.GlobalCallSettings(context.Background())
	if current.Revision != expectedRevision {
		return store.GlobalCallSettings{}, store.ErrRevisionConflict
	}
	current.ReceiveCalls = receiveCalls
	current.Revision++
	repository.globalCallSettings = current
	return current, nil
}

func (repository *fakeRepository) LineCallPolicy(
	_ context.Context,
	lineID string,
) (store.LineCallPolicy, error) {
	if repository.lineCallPolicies == nil {
		repository.lineCallPolicies = make(map[string]store.LineCallPolicy)
	}
	policy, found := repository.lineCallPolicies[lineID]
	if !found {
		policy = store.LineCallPolicy{
			LineID:   lineID,
			Policy:   store.LineCallPolicyFollowGlobal,
			Revision: 1,
		}
		repository.lineCallPolicies[lineID] = policy
	}
	return policy, nil
}

func (repository *fakeRepository) UpdateLineCallPolicy(
	_ context.Context,
	lineID string,
	value store.LineCallPolicyValue,
	expectedRevision int64,
) (store.LineCallPolicy, error) {
	policy, _ := repository.LineCallPolicy(context.Background(), lineID)
	if policy.Revision != expectedRevision {
		return store.LineCallPolicy{}, store.ErrRevisionConflict
	}
	policy.Policy = value
	policy.Revision++
	repository.lineCallPolicies[lineID] = policy
	return policy, nil
}

func (repository *fakeRepository) MessageDeliveryPolicy(
	_ context.Context,
	lineID string,
) (store.MessageDeliveryPolicy, error) {
	if repository.messageDeliveryPolicyError != nil {
		return store.MessageDeliveryPolicy{}, repository.messageDeliveryPolicyError
	}
	if repository.messageDeliveryPolicies == nil {
		repository.messageDeliveryPolicies = make(map[string]store.MessageDeliveryPolicy)
	}
	policy, found := repository.messageDeliveryPolicies[lineID]
	if !found {
		policy = store.MessageDeliveryPolicy{
			LineID:                 lineID,
			DeliveryReportsSupport: store.MessageDeliveryReportSupportUnknown,
			Revision:               1,
		}
		repository.messageDeliveryPolicies[lineID] = policy
	}
	return policy, nil
}

func (repository *fakeRepository) UpdateMessageDeliveryPolicy(
	_ context.Context,
	lineID string,
	enabled bool,
	expectedRevision int64,
) (store.MessageDeliveryPolicy, error) {
	policy, _ := repository.MessageDeliveryPolicy(context.Background(), lineID)
	if policy.Revision != expectedRevision {
		return store.MessageDeliveryPolicy{}, store.ErrRevisionConflict
	}
	policy.DeliveryReportsEnabled = enabled
	if enabled {
		policy.DeliveryReportsSupport = store.MessageDeliveryReportSupportUnknown
	}
	policy.Revision++
	repository.messageDeliveryPolicies[lineID] = policy
	return policy, nil
}

func (repository *fakeRepository) MarkMessageDeliveryReportsUnsupported(
	_ context.Context,
	lineID string,
	expectedRevision int64,
) (store.MessageDeliveryPolicy, error) {
	policy, _ := repository.MessageDeliveryPolicy(context.Background(), lineID)
	if policy.Revision != expectedRevision {
		return store.MessageDeliveryPolicy{}, store.ErrRevisionConflict
	}
	policy.DeliveryReportsEnabled = false
	policy.DeliveryReportsSupport = store.MessageDeliveryReportSupportUnsupported
	policy.Revision++
	repository.messageDeliveryPolicies[lineID] = policy
	return policy, nil
}

func (repository *fakeRepository) EffectiveCallPolicy(
	_ context.Context,
	lineID string,
) (store.EffectiveCallPolicy, error) {
	global, _ := repository.GlobalCallSettings(context.Background())
	line, _ := repository.LineCallPolicy(context.Background(), lineID)
	effective := store.EffectiveCallPolicyReceive
	if line.Policy == store.LineCallPolicyDND || !global.ReceiveCalls {
		effective = store.EffectiveCallPolicyDND
	}
	return store.EffectiveCallPolicy{
		LineID:         lineID,
		Policy:         effective,
		GlobalRevision: global.Revision,
		LineRevision:   line.Revision,
	}, nil
}

func (repository *fakeRepository) CallPolicyConfiguration(
	ctx context.Context,
	lineID string,
) (store.CallPolicyConfiguration, error) {
	global, _ := repository.GlobalCallSettings(ctx)
	line, _ := repository.LineCallPolicy(ctx, lineID)
	effective, _ := repository.EffectiveCallPolicy(ctx, lineID)
	return store.CallPolicyConfiguration{
		Global:    global,
		Line:      line,
		Effective: effective,
	}, nil
}

func (repository *fakeRepository) ClaimIncomingCallActions(
	_ context.Context,
	limit int,
) ([]store.IncomingCallAction, error) {
	if len(repository.incomingCallActions) > limit {
		claimed := append([]store.IncomingCallAction(nil), repository.incomingCallActions[:limit]...)
		repository.incomingCallActions = repository.incomingCallActions[limit:]
		return claimed, nil
	}
	claimed := append([]store.IncomingCallAction(nil), repository.incomingCallActions...)
	repository.incomingCallActions = nil
	return claimed, nil
}

func (repository *fakeRepository) FinishIncomingCallAction(
	_ context.Context,
	callID string,
	status string,
	errorCode string,
) error {
	repository.finishedIncomingCallActions = append(
		repository.finishedIncomingCallActions,
		store.IncomingCallAction{CallID: callID, Status: status, ErrorCode: errorCode},
	)
	return nil
}

func (repository *fakeRepository) LatestIncomingCallAction(
	_ context.Context,
	_ string,
) (*store.IncomingCallAction, error) {
	if len(repository.finishedIncomingCallActions) == 0 {
		return nil, nil
	}
	action := repository.finishedIncomingCallActions[len(repository.finishedIncomingCallActions)-1]
	return &action, nil
}

func TestServiceRequiresExplicitCapableLine(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 23, 12, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.startResult = agentclient.CommandReceipt{
		RequestID:  "request-call-1",
		ResourceID: "call-endpoint-1",
	}
	startedSnapshot := agent.snapshot
	startedSnapshot.ObservedAt = now.Add(time.Second)
	startedSnapshot.Calls = []agentclient.Call{{
		ID:        "call-endpoint-1",
		LineID:    "line-1",
		Number:    "09012345678",
		Direction: "outgoing",
		State:     "active",
		StateCode: 4,
		Bearer:    "volte",
	}}
	agent.snapshotAfterStart = &startedSnapshot
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
		lines: []store.LineSummary{{ID: "line-stable", HomeCountryISO: "JP"}},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }

	if _, err := service.StartCall(context.Background(), StartCallInput{
		Number: "+818012345678",
	}); !errors.Is(err, ErrInvalidArgument) {
		t.Fatalf("StartCall() without line error = %v, want invalid argument", err)
	}
	if len(agent.startRequests) != 0 {
		t.Fatalf("agent start requests = %+v, want none", agent.startRequests)
	}

	if _, err := service.StartCall(context.Background(), StartCallInput{
		LineID: "line-stable",
		Number: "819012345678",
	}); !errors.Is(err, ErrInvalidArgument) {
		t.Fatalf("StartCall() with bare country code error = %v, want invalid argument", err)
	}
	if len(agent.startRequests) != 0 {
		t.Fatalf("agent start requests = %+v, want none", agent.startRequests)
	}

	call, err := service.StartCall(context.Background(), StartCallInput{
		RequestID:    "request-call-1",
		RequestScope: "session-1",
		LineID:       "line-stable",
		Number:       "090-1234-5678",
	})
	if err != nil {
		t.Fatalf("StartCall() error = %v", err)
	}
	if len(agent.startRequests) != 1 {
		t.Fatalf("agent start request count = %d, want 1", len(agent.startRequests))
	}
	request := agent.startRequests[0]
	if request.LineID != "line-1" || request.Number != "+819012345678" ||
		request.RequestID != "request-call-1" {
		t.Fatalf("agent start request = %+v", request)
	}
	if call.LineID != "line-stable" || call.EndpointLineID != "line-1" ||
		call.RemoteNumber != "+819012345678" ||
		call.LocalPhone != "+819012345678" ||
		call.LineIMSI != "440500000000001" ||
		call.LineICCID != "8901000000000000001" ||
		call.Direction != "outgoing" ||
		call.Phase != "active" ||
		call.Bearer != "volte" {
		t.Fatalf("call = %+v", call)
	}
	preflight, foundReplay, err := service.ReplayStartCall(context.Background(), StartCallInput{
		RequestID:    "request-call-1",
		RequestScope: "session-1",
		LineID:       "line-stable",
		Number:       "09012345678",
	})
	if err != nil || !foundReplay || preflight.ID != call.ID {
		t.Fatalf("ReplayStartCall() = %+v, %t, %v", preflight, foundReplay, err)
	}
	if _, _, err := service.ReplayStartCall(context.Background(), StartCallInput{
		RequestID:    "request-call-1",
		RequestScope: "session-2",
		LineID:       "line-stable",
		Number:       "09012345678",
	}); !errors.Is(err, ErrConflict) {
		t.Fatalf("cross-session ReplayStartCall() error = %v, want ErrConflict", err)
	}
	replayed, err := service.StartCall(context.Background(), StartCallInput{
		RequestID:    "request-call-1",
		RequestScope: "session-1",
		LineID:       "line-stable",
		Number:       "09012345678",
	})
	if err != nil {
		t.Fatalf("replayed StartCall() error = %v", err)
	}
	if replayed.ID != call.ID || len(agent.startRequests) != 1 {
		t.Fatalf("replayed call = %+v, agent requests = %d", replayed, len(agent.startRequests))
	}
	if _, err := service.StartCall(context.Background(), StartCallInput{
		RequestID:    "request-call-1",
		RequestScope: "session-2",
		LineID:       "line-stable",
		Number:       "09012345678",
	}); !errors.Is(err, ErrConflict) {
		t.Fatalf("cross-session replay error = %v, want ErrConflict", err)
	}
}

func TestStartCallWaitsForEarlierSnapshotCommit(t *testing.T) {
	now := time.Date(2026, time.August, 1, 12, 0, 0, 0, time.UTC)
	baseAgent := connectedAgent(now)
	baseAgent.startResult = agentclient.CommandReceipt{
		RequestID:  "request-ordered-call",
		ResourceID: "call-endpoint-ordered",
	}
	startedSnapshot := baseAgent.snapshot
	startedSnapshot.ObservedAt = now.Add(time.Second)
	startedSnapshot.Calls = []agentclient.Call{{
		ID:        "call-endpoint-ordered",
		LineID:    "line-1",
		Number:    "+818012345678",
		Direction: "outgoing",
		State:     "dialing",
		StateCode: 1,
	}}
	baseAgent.snapshotAfterStart = &startedSnapshot
	agent := &snapshotBarrierAgent{
		fakeAgent:       baseAgent,
		snapshotStarted: make(chan struct{}),
		releaseSnapshot: make(chan struct{}),
		startCalled:     make(chan struct{}),
	}
	repository := &fakeRepository{}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }
	service.status = Status{
		Connected:  true,
		ObservedAt: now,
		Lines:      []store.LineSummary{projectLine(baseAgent.snapshot.Lines[0])},
	}

	refreshResult := make(chan error, 1)
	go func() {
		_, err := service.Refresh(context.Background())
		refreshResult <- err
	}()
	<-agent.snapshotStarted

	startResult := make(chan error, 1)
	go func() {
		_, err := service.StartCall(context.Background(), StartCallInput{
			RequestID: "request-ordered-call",
			LineID:    "line-1",
			Number:    "+818012345678",
		})
		startResult <- err
	}()

	select {
	case <-agent.startCalled:
		t.Fatal("StartCall reached the Agent before the earlier snapshot committed")
	case <-time.After(100 * time.Millisecond):
	}
	close(agent.releaseSnapshot)

	select {
	case err := <-refreshResult:
		if err != nil {
			t.Fatalf("Refresh() error = %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Refresh() did not finish")
	}
	select {
	case err := <-startResult:
		if err != nil {
			t.Fatalf("StartCall() error = %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("StartCall() did not finish")
	}
	if repository.callInput.EndpointCallID != "call-endpoint-ordered" {
		t.Fatalf("persisted call = %+v", repository.callInput)
	}
}

func TestStartCallDoesNotInventStateMissingFromAgentSnapshot(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 28, 12, 0, 0, 0, time.UTC)
	baseAgent := connectedAgent(now)
	baseAgent.health.Provider.Capabilities.ControlLease = true
	baseAgent.startResult = agentclient.CommandReceipt{
		RequestID:  "request-unobserved-call",
		ResourceID: "call-endpoint-missing",
	}
	baseAgent.actionResult = agentclient.CommandReceipt{
		RequestID: stableInstanceID(
			"end-call",
			"indeterminate-call",
			"call-endpoint-missing",
		),
		ResourceID: "call-endpoint-missing",
	}
	agent := &controlLeaseEventAgent{
		fakeAgent: baseAgent,
		released:  make(chan struct{}),
	}
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	_, err = service.StartCall(context.Background(), StartCallInput{
		RequestID: "request-unobserved-call",
		LineID:    "line-stable",
		Number:    "+818012345678",
	})
	if !errors.Is(err, ErrUnavailable) {
		t.Fatalf("StartCall() error = %v, want ErrUnavailable", err)
	}
	if repository.callInput.AppID != "" {
		t.Fatalf("invented call state was persisted: %+v", repository.callInput)
	}
	command := repository.commands["request-unobserved-call"]
	if command.Status != store.HardwareCommandIndeterminate {
		t.Fatalf("command status = %q, want indeterminate", command.Status)
	}
	if agent.actionCallID != "call-endpoint-missing" ||
		agent.actionName != "hangup" {
		t.Fatalf(
			"targeted cleanup = call %q action %q",
			agent.actionCallID,
			agent.actionName,
		)
	}
	if got := agent.releaseCalls.Load(); got != 0 {
		t.Fatalf("global control lease releases = %d, want 0", got)
	}
}

func TestStartCallFailureKeepsApplicationControlLease(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 28, 12, 0, 0, 0, time.UTC)
	baseAgent := connectedAgent(now)
	baseAgent.health.Provider.Capabilities.ControlLease = true
	baseAgent.startError = errors.New("socket closed without response")
	agent := &controlLeaseEventAgent{fakeAgent: baseAgent}
	service, err := New(agent, &fakeRepository{}, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	_, err = service.StartCall(context.Background(), StartCallInput{
		RequestID: "request-start-transport-failure",
		LineID:    "line-1",
		Number:    "+818012345678",
	})
	if !errors.Is(err, ErrUnavailable) {
		t.Fatalf("StartCall() error = %v, want ErrUnavailable", err)
	}
	if got := agent.renewals.Load(); got != 1 {
		t.Fatalf("control lease renewals = %d, want 1", got)
	}
	if got := agent.releaseCalls.Load(); got != 0 {
		t.Fatalf("global control lease releases = %d, want 0", got)
	}
	service.controlMu.RLock()
	wanted := service.controlLeaseWanted
	active := service.controlLeaseActive
	service.controlMu.RUnlock()
	if !wanted || !active {
		t.Fatalf("control lease state after failed start = wanted:%t active:%t", wanted, active)
	}
}

// The modem may have dialed although the command that asked for it failed.
func TestFailedDialIsLookedUpAtTheModem(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.August, 1, 13, 30, 0, 0, time.UTC)
	for name, startError := range map[string]error{
		"connection lost":  errors.New("socket closed without response"),
		"modem timed out":  &agentclient.OperationError{Status: http.StatusServiceUnavailable, Code: "unavailable", Message: "ModemManager failed to start the outgoing call"},
		"dial not visible": &agentclient.OperationError{Status: http.StatusBadGateway, Code: "verification_failed", Message: "CLCC did not report the outgoing call"},
	} {
		for _, readable := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s/readable=%t", name, readable), func(t *testing.T) {
				t.Parallel()
				agent := connectedAgent(now)
				started := agent.snapshot
				started.ObservedAt = now.Add(time.Second)
				started.Calls = []agentclient.Call{{
					ID: "call-endpoint-1", LineID: "line-1", Number: "+818012345678", Direction: "outgoing", State: "ringing_out",
				}}
				agent.snapshotAfterStart = &started
				agent.startError = startError
				repository := &fakeRepository{}
				service, err := New(agent, repository, messageevents.NewBuffer(8))
				if err != nil {
					t.Fatal(err)
				}
				service.now = func() time.Time { return now }
				if _, err := service.Refresh(t.Context()); err != nil {
					t.Fatal(err)
				}
				if !readable {
					agent.snapshotError = errors.New("snapshot transport unavailable")
				}

				_, err = service.StartCall(t.Context(), StartCallInput{
					RequestID: "request-unclear-dial", LineID: "line-1", Number: "+818012345678",
				})
				if err == nil {
					t.Fatal("StartCall() reported a dial it could not confirm")
				}
				// Without a snapshot the line stays reserved for this caller.
				if errors.Is(err, ErrCallOutcomeIndeterminate) == readable {
					t.Fatalf("StartCall() error = %v, readable snapshot = %t", err, readable)
				}
				if found := len(repository.snapshot.Calls) == 1; found != readable {
					t.Fatalf("stored calls = %+v, readable snapshot = %t", repository.snapshot.Calls, readable)
				}
				if agent.actionName != "" {
					t.Fatalf("the call was sent a %s", agent.actionName)
				}
				command := repository.commands["request-unclear-dial"]
				if !readable && command.Status != store.HardwareCommandIndeterminate {
					t.Fatalf("command status = %q, want indeterminate", command.Status)
				}
			})
		}
	}
}

func TestServiceRoutesStableLineThroughReplacementEndpoint(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 27, 11, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }

	status, err := service.Refresh(context.Background())
	if err != nil {
		t.Fatalf("initial Refresh() error = %v", err)
	}
	if len(status.Lines) != 1 ||
		status.Lines[0].ID != "line-stable" ||
		status.Lines[0].EndpointID != "line-1" {
		t.Fatalf("initial lines = %+v", status.Lines)
	}

	agent.snapshot.Revision = "snapshot-replacement"
	agent.snapshot.ObservedAt = now.Add(time.Minute)
	agent.snapshot.Lines[0].ID = "line-replacement"
	agent.snapshot.Lines[0].EquipmentIdentifier = "990000000000002"
	agent.snapshot.Lines[0].SIMIdentifier = "8901000000000000002"
	agent.snapshot.Lines[0].IMSI = "440500000000002"
	repository.snapshotResult.LineIDsByEndpoint = map[string]string{
		"line-replacement": "line-stable",
	}
	status, err = service.Refresh(context.Background())
	if err != nil {
		t.Fatalf("replacement Refresh() error = %v", err)
	}
	if len(status.Lines) != 1 ||
		status.Lines[0].ID != "line-stable" ||
		status.Lines[0].EndpointID != "line-replacement" {
		t.Fatalf("replacement lines = %+v", status.Lines)
	}

	agent.messageResult = agentclient.CommandReceipt{
		RequestID:  "request-message-replacement",
		ResourceID: "message-endpoint-1",
	}
	message, err := service.SendMessage(context.Background(), SendMessageInput{
		RequestID: "request-message-replacement",
		LineID:    "line-stable",
		Number:    "080-1234-5678",
		Text:      "replacement route",
	})
	if err != nil {
		t.Fatalf("SendMessage() error = %v", err)
	}
	if len(agent.messageRequests) != 1 ||
		agent.messageRequests[0].LineID != "line-replacement" ||
		agent.messageRequests[0].Number != "+818012345678" {
		t.Fatalf("agent message requests = %+v", agent.messageRequests)
	}
	if message.LineID != "line-stable" ||
		message.EndpointLineID != "line-replacement" ||
		repository.messageInput.LineID != "line-stable" ||
		repository.messageInput.EndpointLineID != "line-replacement" ||
		repository.messageInput.Number != "+818012345678" ||
		repository.messageInput.ReportedNumber != "080-1234-5678" {
		t.Fatalf("stored replacement message = %+v, input = %+v", message, repository.messageInput)
	}
}

func TestSendMessageDisablesRejectedDeliveryReportsAndStoresFallbackAsSubmitted(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.July, 29, 12, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.messageResult = agentclient.CommandReceipt{
		RequestID:                 "request-message-report-rejected",
		ResourceID:                "message-endpoint-report-rejected",
		DeliveryReportUnsupported: true,
	}
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
		messageDeliveryPolicies: map[string]store.MessageDeliveryPolicy{
			"line-stable": {
				LineID:                 "line-stable",
				DeliveryReportsEnabled: true,
				DeliveryReportsSupport: store.MessageDeliveryReportSupportUnknown,
				Revision:               4,
			},
		},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }
	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("Refresh() error = %v", err)
	}

	message, err := service.SendMessage(context.Background(), SendMessageInput{
		RequestID: "request-message-report-rejected",
		LineID:    "line-stable",
		Number:    "+818012345678",
		Text:      "delivery report fallback",
	})
	if err != nil {
		t.Fatalf("SendMessage() error = %v", err)
	}
	if len(agent.messageRequests) != 1 ||
		!agent.messageRequests[0].DeliveryReportRequested {
		t.Fatalf("agent message requests = %+v", agent.messageRequests)
	}
	policy := repository.messageDeliveryPolicies["line-stable"]
	if policy.DeliveryReportsEnabled ||
		policy.DeliveryReportsSupport !=
			store.MessageDeliveryReportSupportUnsupported ||
		policy.Revision != 5 {
		t.Fatalf("fallback policy = %+v", policy)
	}
	if repository.messageInput.DeliveryReportRequested ||
		repository.messageInput.DeliveryReportTrackable ||
		repository.messageInput.DeliveryStatus != store.MessageDeliverySubmitted ||
		message.DeliveryStatus != store.MessageDeliverySubmitted {
		t.Fatalf(
			"stored fallback message = %+v, hardware input = %+v",
			message,
			repository.messageInput,
		)
	}
}

func TestMessageThatNeverReachedTheModemCanBeSentAgain(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.July, 29, 12, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.messageResult = agentclient.CommandReceipt{
		RequestID:  "request-message-policy-error",
		ResourceID: "message-endpoint-1",
	}
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
		messageDeliveryPolicyError: errors.New("database unavailable"),
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }
	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("Refresh() error = %v", err)
	}
	input := SendMessageInput{
		RequestID: "request-message-policy-error",
		LineID:    "line-stable",
		Number:    "+818012345678",
		Text:      "policy error",
	}

	if _, err := service.SendMessage(context.Background(), input); !errors.Is(err, ErrInternal) {
		t.Fatalf("SendMessage() error = %v, want internal", err)
	}
	if len(agent.messageRequests) != 0 {
		t.Fatalf("agent message requests = %+v, want none", agent.messageRequests)
	}

	repository.messageDeliveryPolicyError = nil
	message, err := service.SendMessage(context.Background(), input)
	if err != nil {
		t.Fatalf("sending the same message again: error = %v", err)
	}
	if len(agent.messageRequests) != 1 || message.Content != "policy error" {
		t.Fatalf("sends = %d, message = %+v", len(agent.messageRequests), message)
	}
}

func TestSinglePartSMSUsesGSMSeptetsAndUTF16Units(t *testing.T) {
	t.Parallel()
	tests := []struct {
		name string
		text string
		want bool
	}{
		{name: "160 GSM basic", text: strings.Repeat("a", 160), want: true},
		{name: "161 GSM basic", text: strings.Repeat("a", 161)},
		{name: "80 GSM extension", text: strings.Repeat("^", 80), want: true},
		{name: "81 GSM extension", text: strings.Repeat("^", 81)},
		{name: "70 UCS2 units", text: strings.Repeat("界", 70), want: true},
		{name: "71 UCS2 units", text: strings.Repeat("界", 71)},
		{name: "35 surrogate pairs", text: strings.Repeat("🙂", 35), want: true},
		{name: "36 surrogate pairs", text: strings.Repeat("🙂", 36)},
	}
	for _, test := range tests {
		test := test
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			if got := singlePartSMS(test.text); got != test.want {
				t.Fatalf("singlePartSMS() = %t, want %t", got, test.want)
			}
		})
	}
}

func TestStableHomeCountryOverridesLiveCountryForPhoneIdentity(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name            string
		liveHomeCountry string
	}{
		{name: "live home country missing"},
		{name: "live home country is serving country", liveHomeCountry: "VN"},
	} {
		test := test
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()

			now := time.Date(2026, time.July, 29, 12, 0, 0, 0, time.UTC)
			agent := connectedAgent(now)
			line := &agent.snapshot.Lines[0]
			line.ID = "endpoint-cn"
			line.SIMIdentifier = "fixture-iccid-cn"
			line.IMSI = "fixture-imsi-cn"
			line.HomeCountryISO = test.liveHomeCountry
			line.ServingCountryISO = "VN"
			line.OwnNumbers = []string{"13123456789"}
			agent.snapshot.Calls = []agentclient.Call{{
				ID:        "incoming-call-cn",
				LineID:    line.ID,
				Number:    "13123456789",
				Direction: "incoming",
				State:     "ringing",
			}}
			agent.snapshot.Messages = []agentclient.Message{{
				ID:        "incoming-message-cn",
				LineID:    line.ID,
				Number:    "13123456789",
				Text:      "identity fixture",
				Direction: "incoming",
				State:     "received",
			}}
			repository := &fakeRepository{
				lines: []store.LineSummary{{
					ID:             "stable-cn",
					EndpointID:     line.ID,
					ICCID:          line.SIMIdentifier,
					IMSI:           line.IMSI,
					HomeCountryISO: "CN",
				}},
				snapshotResult: store.HardwareSnapshotResult{
					LineIDsByEndpoint: map[string]string{line.ID: "stable-cn"},
				},
			}
			service, err := New(agent, repository, messageevents.NewBuffer(8))
			if err != nil {
				t.Fatalf("New() error = %v", err)
			}
			service.now = func() time.Time { return now }

			status, err := service.Refresh(context.Background())
			if err != nil {
				t.Fatalf("Refresh() error = %v", err)
			}
			if len(status.Lines) != 1 ||
				status.Lines[0].HomeCountryISO != "CN" ||
				status.Lines[0].ServingCountryISO != "VN" {
				t.Fatalf("projected line = %+v, want stable CN home and live VN serving", status.Lines)
			}
			if len(repository.snapshot.Lines) != 1 ||
				repository.snapshot.Lines[0].HomeCountryISO != "CN" ||
				repository.snapshot.Lines[0].PhoneNumber != "+8613123456789" {
				t.Fatalf("persisted line projection = %+v", repository.snapshot.Lines)
			}
			if len(repository.snapshot.Calls) != 1 ||
				repository.snapshot.Calls[0].HomeCountryISO != "CN" ||
				repository.snapshot.Calls[0].Number != "+8613123456789" {
				t.Fatalf("incoming call projection = %+v", repository.snapshot.Calls)
			}
			if len(repository.snapshot.Messages) != 1 ||
				repository.snapshot.Messages[0].HomeCountryISO != "CN" ||
				repository.snapshot.Messages[0].Number != "+8613123456789" {
				t.Fatalf("incoming message projection = %+v", repository.snapshot.Messages)
			}

			agent.startResult = agentclient.CommandReceipt{
				RequestID:  "request-call-cn",
				ResourceID: "outgoing-call-cn",
			}
			startedSnapshot := agent.snapshot
			startedSnapshot.ObservedAt = now.Add(time.Second)
			startedSnapshot.Calls = []agentclient.Call{{
				ID:        "outgoing-call-cn",
				LineID:    line.ID,
				Number:    "13123456789",
				Direction: "outgoing",
				State:     "dialing",
			}}
			agent.snapshotAfterStart = &startedSnapshot
			if _, err := service.StartCall(context.Background(), StartCallInput{
				RequestID: "request-call-cn",
				LineID:    "stable-cn",
				Number:    "131 2345 6789",
			}); err != nil {
				t.Fatalf("StartCall() error = %v", err)
			}
			if len(agent.startRequests) != 1 ||
				agent.startRequests[0].Number != "+8613123456789" {
				t.Fatalf("start call requests = %+v", agent.startRequests)
			}

			agent.messageResult = agentclient.CommandReceipt{
				RequestID:  "request-message-cn",
				ResourceID: "outgoing-message-cn",
			}
			if _, err := service.SendMessage(context.Background(), SendMessageInput{
				RequestID: "request-message-cn",
				LineID:    "stable-cn",
				Number:    "131 2345 6789",
				Text:      "outgoing identity fixture",
			}); err != nil {
				t.Fatalf("SendMessage() error = %v", err)
			}
			if len(agent.messageRequests) != 1 ||
				agent.messageRequests[0].Number != "+8613123456789" {
				t.Fatalf("send message requests = %+v", agent.messageRequests)
			}
		})
	}
}

func TestStableHomeCountryDoesNotFollowEndpointAcrossSIMSwap(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name            string
		simIdentifier   string
		imsi            string
		liveHomeCountry string
	}{
		{
			name:            "new SIM identity is complete",
			simIdentifier:   "new-sim-iccid",
			imsi:            "new-sim-imsi",
			liveHomeCountry: "VN",
		},
		{
			name:            "new SIM identity is still pending",
			liveHomeCountry: "VN",
		},
		{
			name: "new SIM identity and home country are still pending",
		},
	} {
		test := test
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()

			snapshot := bindSnapshotHomeCountries(agentclient.Snapshot{
				Lines: []agentclient.Line{{
					ID:             "shared-endpoint",
					SIMIdentifier:  test.simIdentifier,
					IMSI:           test.imsi,
					HomeCountryISO: test.liveHomeCountry,
				}},
			}, []store.LineSummary{{
				ID:             "old-stable-line",
				EndpointID:     "shared-endpoint",
				ICCID:          "old-sim-iccid",
				IMSI:           "old-sim-imsi",
				HomeCountryISO: "CN",
			}})

			if got := snapshot.Lines[0].HomeCountryISO; got != test.liveHomeCountry {
				t.Fatalf(
					"home country after SIM swap = %q, want live value %q",
					got,
					test.liveHomeCountry,
				)
			}
		})
	}
}

func TestCallActionUsesReceiptWithoutInventingState(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 23, 12, 30, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.actionResult = agentclient.CommandReceipt{
		RequestID:  "request-hangup-1",
		ResourceID: "call-endpoint-4",
	}
	repository := &fakeRepository{target: store.CallControlTarget{
		AppID:          "call-app-1",
		LineID:         "line-1",
		EndpointCallID: "call-endpoint-4",
		Number:         "+818012345678",
		Direction:      "incoming",
		Phase:          "active",
		Bearer:         "volte",
		Revision:       7,
	}, call: store.Call{
		ID:             "call-app-1",
		LineID:         "line-1",
		EndpointLineID: "line-1",
		EndpointCallID: "call-endpoint-4",
		RemoteNumber:   "+818012345678",
		Direction:      "incoming",
		Phase:          "active",
		Bearer:         "volte",
	}}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }

	call, err := service.CallAction(context.Background(), CallActionInput{
		RequestID: "request-hangup-1",
		CallID:    "call-app-1",
		Action:    "hangup",
	})
	if err != nil {
		t.Fatalf("CallAction() error = %v", err)
	}
	if agent.actionCallID != repository.target.EndpointCallID || agent.actionName != "hangup" ||
		agent.actionRequest.RequestID != "request-hangup-1" {
		t.Fatalf("agent action = %q %q %+v", agent.actionCallID, agent.actionName, agent.actionRequest)
	}
	if call.Phase != "active" {
		t.Fatalf("call phase = %q, want last authoritative state", call.Phase)
	}
	if repository.callInput.AppID != "" {
		t.Fatalf("call action invented a projected state: %+v", repository.callInput)
	}
}

func TestCallActionReconcilesAgentNotFoundAsTerminalSuccess(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.August, 1, 12, 30, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.actionError = &agentclient.OperationError{
		Status:    http.StatusNotFound,
		Code:      "not_found",
		Operation: "hangup_call",
		Message:   "call no longer exists",
	}
	repository := &fakeRepository{
		target: store.CallControlTarget{
			AppID:          "call-app-1",
			LineID:         "line-1",
			EndpointCallID: "call-endpoint-1",
			Phase:          "active",
		},
		call: store.Call{
			ID:             "call-app-1",
			LineID:         "line-1",
			EndpointCallID: "call-endpoint-1",
			Phase:          "ended",
		},
		activeCalls: []store.Call{},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatal(err)
	}
	service.now = func() time.Time { return now }

	input := CallActionInput{
		RequestID:    "request-terminal-hangup",
		RequestScope: "session-1",
		CallID:       "call-app-1",
		Action:       "hangup",
	}
	call, err := service.CallAction(context.Background(), input)
	if err != nil {
		t.Fatalf("CallAction() error = %v", err)
	}
	if call.Phase != "ended" {
		t.Fatalf("reconciled call = %+v", call)
	}
	command := repository.commands[input.RequestID]
	if command.Status != store.HardwareCommandCompleted ||
		command.ResourceID != "call-app-1" {
		t.Fatalf("command = %+v", command)
	}
	preflight, foundReplay, err := service.ReplayCallAction(context.Background(), input)
	if err != nil || !foundReplay || preflight.Phase != "ended" {
		t.Fatalf("ReplayCallAction() = %+v, %t, %v", preflight, foundReplay, err)
	}
	crossSessionInput := input
	crossSessionInput.RequestScope = "session-2"
	if _, _, err := service.ReplayCallAction(context.Background(), crossSessionInput); !errors.Is(err, ErrConflict) {
		t.Fatalf("cross-session ReplayCallAction() error = %v, want ErrConflict", err)
	}

	replayed, err := service.CallAction(context.Background(), input)
	if err != nil {
		t.Fatalf("replayed CallAction() error = %v", err)
	}
	if replayed.Phase != "ended" || len(agent.actionRequests) != 1 {
		t.Fatalf("replayed call = %+v, agent actions = %d", replayed, len(agent.actionRequests))
	}
}

// The caller may hang up while the answer is on its way.
func TestAnswerToACallThatIsOverIsRefused(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.December, 23, 9, 0, 0, 0, time.UTC)
	for name, phase := range map[string]string{"already stored as ended": "ended", "found out by the modem": "ringing"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			agent := connectedAgent(now)
			agent.actionError = &agentclient.OperationError{Status: http.StatusNotFound, Code: "not_found", Message: "active call was not found"}
			repository := &fakeRepository{
				target: store.CallControlTarget{AppID: "call-app-1", EndpointCallID: "call-endpoint-1", Phase: phase},
				call:   store.Call{ID: "call-app-1", Phase: "ended"},
			}
			service, err := New(agent, repository, messageevents.NewBuffer(8))
			if err != nil {
				t.Fatal(err)
			}
			if call, err := service.CallAction(t.Context(), CallActionInput{
				RequestID: "request-late-answer", CallID: "call-app-1", Action: "answer",
			}); !errors.Is(err, ErrConflict) {
				t.Fatalf("CallAction(answer) = %+v, %v, want a conflict", call, err)
			}
			if command := repository.commands["request-late-answer"]; command.Status != store.HardwareCommandFailed {
				t.Fatalf("command status = %q, want failed", command.Status)
			}
		})
	}
}

// An error does not say whether the modem answered, so the call is looked up
// before anyone decides who may answer it next.
func TestFailedAnswerIsLookedUpAtTheModem(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.December, 23, 9, 0, 0, 0, time.UTC)
	refused := &agentclient.OperationError{Status: http.StatusServiceUnavailable, Code: "unavailable", Message: "ModemManager failed to answer the call"}
	unreadable := errors.New("snapshot transport unavailable")
	for name, test := range map[string]struct {
		answerError   error
		snapshotError error
		phase         string
		want          error
		unknown       bool
	}{
		"still ringing":               {answerError: refused, phase: "ringing", want: ErrUnavailable},
		"caller hung up":              {answerError: refused, phase: "ended", want: ErrConflict},
		"modem cannot be read":        {answerError: refused, snapshotError: unreadable, phase: "ringing", want: ErrUnavailable, unknown: true},
		"no reply, maybe still at it": {answerError: context.Canceled, phase: "ringing", want: ErrUnavailable, unknown: true},
		"accepted, then not readable": {snapshotError: unreadable, phase: "ringing", want: ErrUnavailable, unknown: true},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			agent := connectedAgent(now)
			agent.actionResult = agentclient.CommandReceipt{RequestID: "request-answer", ResourceID: "call-endpoint-1"}
			agent.actionError = test.answerError
			agent.snapshotError = test.snapshotError
			repository := &fakeRepository{
				target: store.CallControlTarget{AppID: "call-app-1", EndpointCallID: "call-endpoint-1", Phase: "ringing"},
				call:   store.Call{ID: "call-app-1", Phase: test.phase},
			}
			service, err := New(agent, repository, messageevents.NewBuffer(8))
			if err != nil {
				t.Fatal(err)
			}
			_, err = service.CallAction(t.Context(), CallActionInput{
				RequestID: "request-answer", CallID: "call-app-1", Action: "answer",
			})
			if !errors.Is(err, test.want) || errors.Is(err, ErrCallOutcomeIndeterminate) != test.unknown {
				t.Fatalf("CallAction(answer) error = %v, want %v, outcome unknown = %t", err, test.want, test.unknown)
			}
		})
	}
}

func TestEndCallTargetsOnlyRequestedCall(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 29, 12, 0, 0, 0, time.UTC)
	baseAgent := connectedAgent(now)
	// A zero random source makes the generated request id predictable.
	requestID := internalRequestIDPrefix + "end-call_00000000000040008000000000000000"
	baseAgent.actionResult = agentclient.CommandReceipt{
		RequestID:  requestID,
		ResourceID: "call-endpoint-2",
	}
	agent := &controlLeaseEventAgent{fakeAgent: baseAgent}
	repository := &fakeRepository{
		call: store.Call{
			ID:    "call-app-2",
			Phase: "active",
		},
		target: store.CallControlTarget{
			AppID:          "call-app-2",
			EndpointCallID: "call-endpoint-2",
			Phase:          "active",
		},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.random = zeroReader{}

	if err := service.EndCall(context.Background(), "call-app-2"); err != nil {
		t.Fatalf("EndCall() error = %v", err)
	}
	if agent.actionCallID != "call-endpoint-2" ||
		agent.actionName != "hangup" ||
		agent.actionRequest.RequestID != requestID {
		t.Fatalf(
			"targeted action = call %q action %q request %+v",
			agent.actionCallID,
			agent.actionName,
			agent.actionRequest,
		)
	}
	if got := agent.releaseCalls.Load(); got != 0 {
		t.Fatalf("global control lease releases = %d, want 0", got)
	}
}

func TestStartCallAllowsAnotherApplicationCallOnDifferentLine(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 23, 13, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.startResult = agentclient.CommandReceipt{
		RequestID:  "request-second-line",
		ResourceID: "call-endpoint-2",
	}
	startedSnapshot := agent.snapshot
	startedSnapshot.Calls = []agentclient.Call{{
		ID:        "call-endpoint-2",
		LineID:    "line-1",
		Number:    "+818012345678",
		Direction: "outgoing",
		State:     "dialing",
		StateCode: 1,
	}}
	agent.snapshotAfterStart = &startedSnapshot
	repository := &fakeRepository{activeCalls: []store.Call{{
		ID:     "call-active",
		LineID: "line-2",
		Phase:  "active",
	}}}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }

	_, err = service.StartCall(context.Background(), StartCallInput{
		RequestID: "request-second-line",
		LineID:    "line-1",
		Number:    "+818012345678",
	})
	if err != nil {
		t.Fatalf("StartCall() error = %v", err)
	}
	if len(agent.startRequests) != 1 {
		t.Fatalf("agent start requests = %+v, want one", agent.startRequests)
	}
}

func TestActiveCallsExposesEveryCall(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 23, 13, 30, 0, 0, time.UTC)
	agent := connectedAgent(now)
	repository := &fakeRepository{activeCalls: []store.Call{
		{ID: "call-oldest", LineID: "line-1", Phase: "ringing"},
		{ID: "call-later", LineID: "line-2", Phase: "ringing"},
	}}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }

	calls, err := service.ActiveCalls(context.Background())
	if err != nil {
		t.Fatalf("ActiveCalls() error = %v", err)
	}
	if len(calls) != 2 ||
		calls[0].ID != "call-oldest" ||
		calls[1].ID != "call-later" {
		t.Fatalf("ActiveCalls() = %+v, want both calls", calls)
	}
}

func TestRefreshDoesNotServeStaleConnectedStateAfterFailure(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 23, 14, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }
	status, err := service.Refresh(context.Background())
	if err != nil || !status.Connected {
		t.Fatalf("first Refresh() status = %+v, error = %v", status, err)
	}
	agent.healthError = errors.New("socket unavailable")
	status, err = service.Refresh(context.Background())
	if !errors.Is(err, ErrUnavailable) {
		t.Fatalf("second Refresh() error = %v, want unavailable", err)
	}
	if status.Connected || !strings.Contains(status.LastError, "socket unavailable") {
		t.Fatalf("second Refresh() status = %+v", status)
	}
}

func TestRefreshPublishesCommittedIncomingMessage(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 24, 7, 30, 0, 0, time.UTC)
	agent := connectedAgent(now)
	repository := &fakeRepository{snapshotResult: store.HardwareSnapshotResult{
		CreatedIncomingMessages: []store.Message{{
			ID:         42,
			LineID:     "line-1",
			LocalPhone: "+81 90 0000 0001",
			IMSI:       "440500000000001",
			ICCID:      "8901000000000000001",
			Peer:       "+818012345678",
			Content:    "hello",
			Direction:  "incoming",
			State:      "received",
			Timestamp:  now.Format(time.RFC3339),
		}},
	}}
	events := messageevents.NewBuffer(8)
	service, err := New(agent, repository, events)
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	updates, cancel := events.Subscribe()
	defer cancel()

	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("Refresh() error = %v", err)
	}
	event := <-updates
	if event.MessageID != "42" ||
		event.ThreadKey != "line-1|+818012345678" ||
		event.LineID != "line-1" || event.Content != "hello" ||
		!event.ObservedAt.Equal(now) {
		t.Fatalf("published event = %+v", event)
	}
}

func TestRefreshDoesNotPublishWhenSnapshotCommitFails(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 24, 7, 45, 0, 0, time.UTC)
	agent := connectedAgent(now)
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			CreatedIncomingMessages: []store.Message{{ID: 43}},
		},
		snapshotError: errors.New("commit failed"),
	}
	events := messageevents.NewBuffer(8)
	service, err := New(agent, repository, events)
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	updates, cancel := events.Subscribe()
	defer cancel()

	if _, err := service.Refresh(context.Background()); err == nil {
		t.Fatal("Refresh() error = nil, want commit failure")
	}
	select {
	case event := <-updates:
		t.Fatalf("published event = %+v, want none", event)
	default:
	}
}

func TestRefreshDeletesOnlyPersistedTerminalMessagesFromDevice(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 29, 5, 30, 0, 0, time.UTC)
	base := connectedAgent(now)
	base.snapshot.Messages = []agentclient.Message{
		{
			ID:        "message_received",
			LineID:    "line-1",
			Number:    "+818012345678",
			Text:      "received",
			Direction: "incoming",
			State:     "received",
			StateCode: 3,
			Timestamp: now.Format(time.RFC3339),
		},
		{
			ID:        "message_sent",
			LineID:    "line-1",
			Number:    "+818012345679",
			Text:      "sent",
			Direction: "outgoing",
			State:     "sent",
			StateCode: 5,
			Timestamp: now.Format(time.RFC3339),
		},
		{
			ID:        "message_stored",
			LineID:    "line-1",
			Number:    "+818012345670",
			Text:      "still pending",
			Direction: "outgoing",
			State:     "stored",
			StateCode: 1,
			Timestamp: now.Format(time.RFC3339),
		},
	}
	agent := &messageDeletingAgent{
		fakeAgent: base,
		deleted:   make(chan string, 3),
	}
	repository := &fakeRepository{}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("Refresh() error = %v", err)
	}
	deleted := make(map[string]bool, 2)
	for len(deleted) < 2 {
		select {
		case messageID := <-agent.deleted:
			deleted[messageID] = true
		case <-time.After(time.Second):
			t.Fatalf("deleted messages = %+v, want received and sent", deleted)
		}
	}
	if !deleted["message_received"] || !deleted["message_sent"] {
		t.Fatalf("deleted messages = %+v, want received and sent", deleted)
	}
	select {
	case messageID := <-agent.deleted:
		t.Fatalf("unexpected device message deletion = %q", messageID)
	case <-time.After(50 * time.Millisecond):
	}
	if len(repository.snapshot.Messages) != 2 {
		t.Fatalf(
			"persisted snapshot messages = %+v, want received and sent",
			repository.snapshot.Messages,
		)
	}
}

func TestRefreshDoesNotDeleteDeviceMessagesWhenPersistenceFails(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.July, 29, 5, 45, 0, 0, time.UTC)
	base := connectedAgent(now)
	base.snapshot.Messages = []agentclient.Message{{
		ID:        "message_received",
		LineID:    "line-1",
		Number:    "+818012345678",
		Text:      "must survive",
		Direction: "incoming",
		State:     "received",
		StateCode: 3,
		Timestamp: now.Format(time.RFC3339),
	}}
	agent := &messageDeletingAgent{
		fakeAgent: base,
		deleted:   make(chan string, 1),
	}
	repository := &fakeRepository{snapshotError: errors.New("disk unavailable")}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	if _, err := service.Refresh(context.Background()); err == nil {
		t.Fatal("Refresh() error = nil, want persistence failure")
	}
	select {
	case messageID := <-agent.deleted:
		t.Fatalf("message %q was deleted before persistence succeeded", messageID)
	case <-time.After(50 * time.Millisecond):
	}
}

func TestRefreshReconcilesRemoteCallRemovalImmediately(t *testing.T) {
	now := time.Date(2026, time.July, 23, 14, 30, 0, 0, time.UTC)
	agent := connectedAgent(now)
	repository := &fakeRepository{activeCalls: []store.Call{{
		ID:     "call-remote",
		LineID: "line-1",
		Phase:  "active",
	}}}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	observer := &fakeCallLifecycleObserver{}
	if err := service.SetCallLifecycleObserver(observer); err != nil {
		t.Fatalf("SetCallLifecycleObserver() error = %v", err)
	}
	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("first Refresh() error = %v", err)
	}
	repository.activeCalls = nil
	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("removal Refresh() error = %v", err)
	}
	if len(observer.snapshots) != 2 {
		t.Fatalf("observer snapshots = %d, want 2", len(observer.snapshots))
	}
	if len(observer.snapshots[0]) != 1 || observer.snapshots[0][0].ID != "call-remote" {
		t.Fatalf("active snapshot = %+v", observer.snapshots[0])
	}
	if len(observer.snapshots[1]) != 0 {
		t.Fatalf("removal snapshot = %+v, want empty", observer.snapshots[1])
	}
}

// The snapshot a call command reads also covers every other call. A recording of
// one of them that cannot be saved must not end or fail this command.
func TestCallCommandsSurviveAnotherCallsFailure(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.December, 23, 9, 0, 0, 0, time.UTC)
	newService := func(t *testing.T, agent *fakeAgent, repository *fakeRepository) (*Service, *runtimeevents.Hub) {
		t.Helper()
		service, err := New(agent, repository, messageevents.NewBuffer(8))
		if err != nil {
			t.Fatal(err)
		}
		service.now = func() time.Time { return now }
		runtime := runtimeevents.NewHub()
		if err := service.SetRuntimeEventPublisher(runtime); err != nil {
			t.Fatal(err)
		}
		if _, err := service.Refresh(t.Context()); err != nil {
			t.Fatal(err)
		}
		if err := service.SetCallLifecycleObserver(&fakeCallLifecycleObserver{
			err: errors.New("recording of another call cannot be saved"),
		}); err != nil {
			t.Fatal(err)
		}
		return service, runtime
	}

	t.Run("dial", func(t *testing.T) {
		t.Parallel()
		agent := connectedAgent(now)
		agent.startResult = agentclient.CommandReceipt{RequestID: "request-dial", ResourceID: "call-endpoint-1"}
		started := agent.snapshot
		started.ObservedAt = now.Add(time.Second)
		started.Calls = []agentclient.Call{{
			ID: "call-endpoint-1", LineID: "line-1", Number: "+818012345678", Direction: "outgoing", State: "dialing",
		}}
		agent.snapshotAfterStart = &started
		repository := &fakeRepository{}
		service, runtime := newService(t, agent, repository)
		_, updates, cancel := runtime.Subscribe()
		defer cancel()
		repository.activeCalls = []store.Call{{ID: "call-app-1", LineID: "line-1", Phase: "dialing"}}

		call, err := service.StartCall(t.Context(), StartCallInput{
			RequestID: "request-dial", LineID: "line-1", Number: "+818012345678",
		})
		if err != nil || call.Phase != "dialing" {
			t.Fatalf("StartCall() = %+v, %v, want the dialed call", call, err)
		}
		if agent.actionName != "" {
			t.Fatalf("dialed call received %q", agent.actionName)
		}
		if command := repository.commands["request-dial"]; command.Status != store.HardwareCommandCompleted {
			t.Fatalf("command status = %q, want completed", command.Status)
		}
		select {
		case <-updates:
		default:
			t.Fatal("the dialed call was not published")
		}
	})

	t.Run("hang up", func(t *testing.T) {
		t.Parallel()
		agent := connectedAgent(now)
		agent.actionResult = agentclient.CommandReceipt{RequestID: "request-hangup", ResourceID: "call-endpoint-1"}
		repository := &fakeRepository{
			call:   store.Call{ID: "call-app-1", Phase: "ended"},
			target: store.CallControlTarget{AppID: "call-app-1", EndpointCallID: "call-endpoint-1", Phase: "active"},
		}
		service, _ := newService(t, agent, repository)
		if call, err := service.CallAction(t.Context(), CallActionInput{
			RequestID: "request-hangup", CallID: "call-app-1", Action: "hangup",
		}); err != nil || call.Phase != "ended" {
			t.Fatalf("CallAction() = %+v, %v, want the ended call", call, err)
		}
	})
}

func TestStartCallClosesTheCommandOfACallItCouldNotStore(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.December, 23, 9, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.startResult = agentclient.CommandReceipt{RequestID: "request-dial", ResourceID: "call-endpoint-1"}
	started := agent.snapshot
	started.ObservedAt = now.Add(time.Second)
	started.Calls = []agentclient.Call{{
		ID: "call-endpoint-1", LineID: "line-1", Number: "+818012345678", Direction: "outgoing", State: "dialing",
	}}
	agent.snapshotAfterStart = &started
	repository := &fakeRepository{callError: errors.New("disk I/O error")}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatal(err)
	}
	service.now = func() time.Time { return now }

	if _, err := service.StartCall(t.Context(), StartCallInput{
		RequestID: "request-dial", LineID: "line-1", Number: "+818012345678",
	}); err == nil {
		t.Fatal("StartCall() reported a call that was not stored")
	}
	if agent.actionName != "hangup" || agent.actionCallID != "call-endpoint-1" {
		t.Fatalf("action = %q on %q, want the unknown call hung up", agent.actionName, agent.actionCallID)
	}
	if command := repository.commands["request-dial"]; command.Status != store.HardwareCommandIndeterminate {
		t.Fatalf("command status = %q, want indeterminate", command.Status)
	}
}

func TestRefreshPublishesLiveStateAfterLifecycleReconciliation(t *testing.T) {
	now := time.Date(2026, time.August, 1, 16, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	repository := &fakeRepository{activeCalls: []store.Call{{
		ID:     "call-1",
		LineID: "line-1",
		Phase:  "active",
	}}}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatal(err)
	}
	runtime := runtimeevents.NewHub()
	if err := service.SetRuntimeEventPublisher(runtime); err != nil {
		t.Fatal(err)
	}
	_, updates, cancel := runtime.Subscribe()
	defer cancel()
	publishedBeforeReconcile := false
	observer := &fakeCallLifecycleObserver{onReconcile: func() {
		select {
		case <-updates:
			publishedBeforeReconcile = true
		default:
		}
	}}
	if err := service.SetCallLifecycleObserver(observer); err != nil {
		t.Fatal(err)
	}

	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("Refresh() error = %v", err)
	}
	if publishedBeforeReconcile {
		t.Fatal("live state was published before lifecycle reconciliation")
	}
	select {
	case <-updates:
	case <-time.After(time.Second):
		t.Fatal("live state was not published after reconciliation")
	}
}

func TestRefreshPreservesSixDiscoveredLines(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.July, 23, 15, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.snapshot.Lines = make([]agentclient.Line, 0, 6)
	for index := 0; index < 6; index++ {
		agent.snapshot.Lines = append(agent.snapshot.Lines, agentclient.Line{
			ID:                  fmt.Sprintf("line-%d", index),
			Model:               fmt.Sprintf("Fixture-%d", index),
			EquipmentIdentifier: fmt.Sprintf("99%013d", index),
			SIMIdentifier:       fmt.Sprintf("89%017d", index),
			IMSI:                fmt.Sprintf("44%013d", index),
			Capabilities: agentclient.LineCapabilities{
				Dial:       true,
				RejectCall: true,
			},
		})
	}
	repository := &fakeRepository{}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	status, err := service.Refresh(context.Background())
	if err != nil {
		t.Fatalf("Refresh() error = %v", err)
	}
	if len(status.Lines) != 6 || len(repository.snapshot.Lines) != 6 {
		t.Fatalf(
			"line counts: status=%d persisted snapshot=%d, want 6",
			len(status.Lines),
			len(repository.snapshot.Lines),
		)
	}
}

func TestProjectLinePreservesDetectedInterfaces(t *testing.T) {
	t.Parallel()
	snr := 8.75
	channel := uint32(100)
	projected := projectLine(agentclient.Line{
		ID:                      "line-voice",
		Model:                   "QDC507",
		HardwareRevision:        "fixture-hw-1",
		PrimaryPort:             "cdc-wdm0",
		AccessTechnologies:      1 << 14,
		AccessTechnologiesKnown: true,
		ServingRadio: &agentclient.ServingRadio{
			AccessTechnology: "lte",
			DuplexMode:       "fdd",
			Band:             "B1",
			Channel:          &channel,
			ChannelType:      "earfcn",
			Source:           "quectel-qnwinfo",
		},
		SignalQualityKnown:       true,
		SignalQualityRecent:      true,
		SignalQuality:            73,
		RadioDesiredEnabled:      true,
		RadioDesiredEnabledKnown: true,
		SignalMetricsRecent:      true,
		SignalSNR:                &snr,
		Ports: []agentclient.ModemPort{{
			Name:     "cdc-wdm0",
			Type:     "qmi",
			TypeCode: 6,
		}},
		Capabilities: agentclient.LineCapabilities{
			ModemInterface:     true,
			SIMInterface:       true,
			VoiceInterface:     true,
			MessagingInterface: true,
			Dial:               true,
			AnswerCall:         true,
			HangupCall:         true,
			RejectCall:         true,
			SendDTMF:           true,
			SendMessage:        true,
			Media:              true,
		},
	})
	if !projected.Capabilities.Modem ||
		!projected.Capabilities.SIM ||
		!projected.Capabilities.Voice ||
		!projected.Capabilities.Messaging ||
		!projected.Capabilities.Dial ||
		!projected.Capabilities.AnswerCall ||
		!projected.Capabilities.HangupCall ||
		!projected.Capabilities.RejectCall ||
		!projected.Capabilities.SendDTMF ||
		!projected.Capabilities.SendMessage ||
		!projected.Capabilities.Media {
		t.Fatalf("projected capabilities = %+v", projected.Capabilities)
	}
	if projected.DeviceName != "" || projected.Model != "QDC507" {
		t.Fatalf(
			"projected identity = name %q, model %q; want empty name and detected model",
			projected.DeviceName,
			projected.Model,
		)
	}
	if !projected.RadioDesiredEnabledKnown || !projected.RadioDesiredEnabled {
		t.Fatalf("projected radio intent = %+v", projected)
	}
	if projected.HardwareRevision != "fixture-hw-1" ||
		projected.PrimaryPort != "cdc-wdm0" ||
		projected.AccessTechnologies == nil ||
		*projected.AccessTechnologies != 1<<14 ||
		projected.ServingRadio == nil ||
		projected.ServingRadio.AccessTechnology != "lte" ||
		projected.ServingRadio.DuplexMode != "fdd" ||
		projected.ServingRadio.Band != "B1" ||
		projected.ServingRadio.Channel == nil ||
		*projected.ServingRadio.Channel != 100 ||
		projected.SignalSNR == nil ||
		*projected.SignalSNR != snr ||
		len(projected.Ports) != 1 ||
		projected.Ports[0].Type != "qmi" {
		t.Fatalf("projected hardware details = %+v", projected)
	}
}

func TestProjectSnapshotDropsStaleSignalTelemetry(t *testing.T) {
	t.Parallel()

	dbm := -68.5
	rsrp := -94.0
	rsrq := -11.0
	snr := 7.25
	hardware, lines := projectSnapshot(agentclient.Snapshot{
		ObservedAt: time.Date(2026, time.July, 24, 14, 0, 0, 0, time.UTC),
		Lines: []agentclient.Line{{
			ID:                  "line-stale-signal",
			EquipmentIdentifier: "990000000000001",
			SignalQualityKnown:  true,
			SignalQuality:       76,
			SignalQualityRecent: false,
			SignalDBM:           &dbm,
			SignalRSRP:          &rsrp,
			SignalRSRQ:          &rsrq,
			SignalSNR:           &snr,
		}},
	}, "boot-stale-signal")

	if len(lines) != 1 || lines[0].Signal != nil || lines[0].SignalSNR != nil {
		t.Fatalf("stale live signal was projected: %+v", lines)
	}
	if len(hardware.Lines) != 1 {
		t.Fatalf("hardware lines = %d, want 1", len(hardware.Lines))
	}
	line := hardware.Lines[0]
	if line.SignalKnown || line.SignalDBM != nil || line.SignalRSRP != nil ||
		line.SignalRSRQ != nil || line.SignalSNR != nil {
		t.Fatalf("stale persisted signal was projected: %+v", line)
	}
}

func TestProjectSnapshotUsesFreshExtendedSignalWhenGenericQualityIsStale(t *testing.T) {
	t.Parallel()

	dbm := -76.0
	rsrp := -106.0
	rsrq := -8.0
	snr := 8.0
	hardware, lines := projectSnapshot(agentclient.Snapshot{
		ObservedAt: time.Date(2026, time.July, 26, 10, 0, 0, 0, time.UTC),
		Lines: []agentclient.Line{{
			ID:                  "line-fresh-extended-signal",
			EquipmentIdentifier: "990000000000002",
			SignalQualityKnown:  true,
			SignalQuality:       57,
			SignalQualityRecent: false,
			SignalMetricsRecent: true,
			SignalDBM:           &dbm,
			SignalRSRP:          &rsrp,
			SignalRSRQ:          &rsrq,
			SignalSNR:           &snr,
		}},
	}, "boot-fresh-extended-signal")

	if len(lines) != 1 || lines[0].Signal == nil || *lines[0].Signal != 57 ||
		lines[0].SignalSNR == nil || *lines[0].SignalSNR != snr {
		t.Fatalf("fresh extended live signal was not projected: %+v", lines)
	}
	if len(hardware.Lines) != 1 {
		t.Fatalf("hardware lines = %d, want 1", len(hardware.Lines))
	}
	line := hardware.Lines[0]
	if !line.SignalKnown || line.SignalQuality != 57 ||
		line.SignalDBM == nil || *line.SignalDBM != -76 ||
		line.SignalRSRP == nil || *line.SignalRSRP != -106 ||
		line.SignalRSRQ == nil || *line.SignalRSRQ != -8 ||
		line.SignalSNR == nil || *line.SignalSNR != snr {
		t.Fatalf("fresh extended persisted signal was not projected: %+v", line)
	}
}

func TestProjectLineSeparatesHomeAndServingOperators(t *testing.T) {
	t.Parallel()

	projected := projectLine(agentclient.Line{
		ID:                     "line-roaming",
		SIMIdentifier:          "89840400000000000099",
		IMSI:                   "452040000000001",
		HomeOperatorCode:       "45204",
		HomeOperatorName:       "Viettel Mobile",
		ServingOperatorCode:    "44010",
		ServingOperatorName:    "NTT DOCOMO",
		RegistrationStateKnown: true,
		RegistrationStateCode:  5,
		RegistrationState:      "roaming",
		Roaming:                true,
		EmergencyOnly:          true,
	})
	if projected.Operator != "Viettel Mobile" ||
		projected.HomeOperatorCode != "45204" ||
		projected.HomeOperatorName != "Viettel Mobile" ||
		projected.ServingOperatorCode != "44010" ||
		projected.ServingOperatorName != "NTT DOCOMO" ||
		!projected.RegistrationStateKnown ||
		projected.RegistrationStateCode != 5 ||
		projected.RegistrationState != "roaming" ||
		!projected.Roaming ||
		!projected.EmergencyOnly {
		t.Fatalf("projected roaming line = %+v", projected)
	}

	legacy := projectLine(agentclient.Line{
		OperatorIdentifier: "46001",
		OperatorName:       "China Unicom",
	})
	if legacy.Operator != "China Unicom" ||
		legacy.HomeOperatorCode != "46001" ||
		legacy.HomeOperatorName != "China Unicom" {
		t.Fatalf("legacy home operator projection = %+v", legacy)
	}
}

func TestProjectLinePreservesModemFailureReason(t *testing.T) {
	t.Parallel()

	projected := projectLine(agentclient.Line{
		ID:                "line-failed",
		State:             "failed",
		FailureReason:     "unknown-capabilities",
		FailureReasonCode: 4,
	})
	if projected.State != "failed" ||
		projected.FailureReason != "unknown-capabilities" ||
		projected.FailureReasonCode != 4 {
		t.Fatalf("projected failed line = %+v", projected)
	}
}

func TestDNDRejectsNewRingingIncomingCallOnceAndRecordsOutcome(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.July, 23, 16, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.snapshot.Calls = []agentclient.Call{{
		ID:        "endpoint-dnd-1",
		LineID:    "line-1",
		Number:    "+818000000001",
		Direction: "incoming",
		State:     "ringing",
	}}
	agent.actionResult = agentclient.CommandReceipt{
		RequestID:  "dnd-request-1",
		ResourceID: "endpoint-dnd-1",
	}
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
		incomingCallActions: []store.IncomingCallAction{{
			CallID:          "app-call-dnd-1",
			LineID:          "line-stable",
			EndpointLineID:  "line-1",
			EndpointCallID:  "endpoint-dnd-1",
			EffectivePolicy: store.EffectiveCallPolicyDND,
			RequestID:       "dnd-request-1",
			Status:          store.IncomingCallActionSending,
		}},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("first Refresh() error = %v", err)
	}
	if len(agent.actionRequests) != 1 ||
		agent.actionName != "reject" ||
		agent.actionCallID != "endpoint-dnd-1" {
		t.Fatalf(
			"reject calls = %d, action=%q, endpoint=%q",
			len(agent.actionRequests),
			agent.actionName,
			agent.actionCallID,
		)
	}
	if len(repository.finishedIncomingCallActions) != 1 ||
		repository.finishedIncomingCallActions[0].Status != store.IncomingCallActionSucceeded {
		t.Fatalf("finished actions = %+v", repository.finishedIncomingCallActions)
	}
	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("second Refresh() error = %v", err)
	}
	if len(agent.actionRequests) != 1 {
		t.Fatalf("reject submissions = %d, want exactly one", len(agent.actionRequests))
	}
}

func TestDNDRecordsFailureAndIndeterminateWithoutRetry(t *testing.T) {
	t.Parallel()
	tests := []struct {
		name          string
		actionError   error
		wantStatus    string
		wantErrorCode string
	}{
		{
			name: "typed agent failure",
			actionError: &agentclient.OperationError{
				Status:  http.StatusNotImplemented,
				Code:    "not_supported",
				Message: "reject unavailable",
			},
			wantStatus:    store.IncomingCallActionFailed,
			wantErrorCode: "agent_not_supported",
		},
		{
			name:          "transport outcome unknown",
			actionError:   errors.New("socket closed"),
			wantStatus:    store.IncomingCallActionIndeterminate,
			wantErrorCode: "transport_indeterminate",
		},
	}
	for _, test := range tests {
		test := test
		t.Run(test.name, func(t *testing.T) {
			now := time.Date(2026, time.July, 23, 17, 0, 0, 0, time.UTC)
			agent := connectedAgent(now)
			agent.snapshot.Calls = []agentclient.Call{{
				ID:        "endpoint-dnd-failure",
				LineID:    "line-1",
				Direction: "incoming",
				State:     "ringing",
			}}
			agent.actionError = test.actionError
			repository := &fakeRepository{
				snapshotResult: store.HardwareSnapshotResult{
					LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
				},
				incomingCallActions: []store.IncomingCallAction{{
					CallID:          "app-call-dnd-failure",
					LineID:          "line-stable",
					EndpointLineID:  "line-1",
					EndpointCallID:  "endpoint-dnd-failure",
					EffectivePolicy: store.EffectiveCallPolicyDND,
					RequestID:       "dnd-request-failure",
				}},
			}
			service, err := New(agent, repository, messageevents.NewBuffer(8))
			if err != nil {
				t.Fatalf("New() error = %v", err)
			}
			if _, err := service.Refresh(context.Background()); err != nil {
				t.Fatalf("Refresh() error = %v", err)
			}
			if len(repository.finishedIncomingCallActions) != 1 {
				t.Fatalf("finished actions = %+v", repository.finishedIncomingCallActions)
			}
			finished := repository.finishedIncomingCallActions[0]
			if finished.Status != test.wantStatus || finished.ErrorCode != test.wantErrorCode {
				t.Fatalf("finished action = %+v", finished)
			}
			if _, err := service.Refresh(context.Background()); err != nil {
				t.Fatalf("second Refresh() error = %v", err)
			}
			if len(agent.actionRequests) != 1 {
				t.Fatalf("reject submissions = %d, want one", len(agent.actionRequests))
			}
		})
	}
}

func TestDeviceConfigurationUsesExplicitLineAndOpaqueRevision(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.July, 23, 18, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.deviceConfiguration = agentclient.DeviceConfiguration{
		LineID:          "line-1",
		Revision:        "sha256:updated",
		ObservedAt:      now,
		DataConnections: []agentclient.DataConnection{},
	}
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	enabled := false
	configuration, err := service.ApplyDeviceConfiguration(
		context.Background(),
		"line-stable",
		agentclient.ApplyDeviceConfigurationRequest{
			RequestID:        "device-config-1",
			ExpectedRevision: "sha256:current",
			Operation:        agentclient.DeviceConfigurationSetRadioEnabled,
			RadioEnabled:     &enabled,
		},
	)
	if err != nil {
		t.Fatalf("ApplyDeviceConfiguration() error = %v", err)
	}
	if configuration.LineID != "line-stable" ||
		configuration.Revision != "sha256:updated" ||
		len(agent.applyDeviceConfigurationRequests) != 1 ||
		len(agent.deviceConfigurationLineIDs) != 1 ||
		agent.deviceConfigurationLineIDs[0] != "line-1" {
		t.Fatalf(
			"configuration = %+v, requests = %+v",
			configuration,
			agent.applyDeviceConfigurationRequests,
		)
	}
	applied := agent.applyDeviceConfigurationRequests[0]
	if applied.RequestID != "device-config-1" ||
		applied.ExpectedRevision != "sha256:current" ||
		applied.RadioEnabled == nil ||
		*applied.RadioEnabled {
		t.Fatalf("applied request = %+v", applied)
	}
	command := repository.commands["device-config-1"]
	if command.Status != store.HardwareCommandCompleted ||
		command.ResourceID != "sha256:updated" {
		t.Fatalf("hardware command = %+v", command)
	}
}

func TestHardwareMutationSeparatesRejectedFromUnknownOutcome(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name          string
		requestID     string
		startError    error
		wantStatus    string
		wantErrorCode string
		wantError     error
	}{
		{
			name:          "modem manager rejected before applying",
			requestID:     "request-rejected",
			startError:    &agentclient.OperationError{Code: "failed_precondition", Message: "modem is not ready"},
			wantStatus:    store.HardwareCommandFailed,
			wantErrorCode: "failed_precondition",
			wantError:     ErrFailedPrecondition,
		},
		{
			name:          "transport closed after submission",
			requestID:     "request-unknown",
			startError:    errors.New("socket closed without response"),
			wantStatus:    store.HardwareCommandIndeterminate,
			wantErrorCode: "transport",
			wantError:     ErrUnavailable,
		},
	}
	for _, test := range tests {
		test := test
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			agent := connectedAgent(time.Date(2026, time.July, 23, 18, 30, 0, 0, time.UTC))
			agent.startError = test.startError
			repository := &fakeRepository{}
			service, err := New(agent, repository, messageevents.NewBuffer(8))
			if err != nil {
				t.Fatal(err)
			}
			_, err = service.StartCall(context.Background(), StartCallInput{
				RequestID: test.requestID,
				LineID:    "line-1",
				Number:    "+818000000001",
			})
			if !errors.Is(err, test.wantError) {
				t.Fatalf("StartCall() error = %v, want %v", err, test.wantError)
			}
			command := repository.commands[test.requestID]
			if command.Status != test.wantStatus ||
				command.ErrorCode != test.wantErrorCode {
				t.Fatalf("hardware command = %+v", command)
			}
		})
	}
}

func TestProjectCallExposesMediaOnlyWhenDetectedConfiguredAndSupported(t *testing.T) {
	valid := agentclient.Call{
		ID:              "endpoint-call-1",
		LineID:          "line-1",
		State:           "active",
		AudioPort:       "hw:2,0",
		MediaAvailable:  true,
		MediaConfigured: true,
		AudioFormat: &agentclient.CallAudioFormat{
			Encoding:   "pcm",
			Resolution: "s16le",
			Rate:       8000,
		},
	}
	tests := []struct {
		name   string
		mutate func(*agentclient.Call)
		want   bool
	}{
		{name: "all gates pass", want: true},
		{
			name: "raw media unavailable",
			mutate: func(call *agentclient.Call) {
				call.MediaAvailable = false
			},
		},
		{
			name: "backend not configured",
			mutate: func(call *agentclient.Call) {
				call.MediaConfigured = false
			},
		},
		{
			name: "call not active",
			mutate: func(call *agentclient.Call) {
				call.State = "ringing_out"
			},
		},
		{
			name: "audio port missing",
			mutate: func(call *agentclient.Call) {
				call.AudioPort = ""
			},
		},
		{
			name: "format missing",
			mutate: func(call *agentclient.Call) {
				call.AudioFormat = nil
			},
		},
		{
			name: "encoding unsupported",
			mutate: func(call *agentclient.Call) {
				call.AudioFormat.Encoding = "flac"
			},
		},
		{
			name: "resolution unsupported",
			mutate: func(call *agentclient.Call) {
				call.AudioFormat.Resolution = "s24le"
			},
		},
		{
			name: "rate unsupported",
			mutate: func(call *agentclient.Call) {
				call.AudioFormat.Rate = 48000
			},
		},
		{
			name: "16khz supported",
			mutate: func(call *agentclient.Call) {
				call.AudioFormat.Rate = 16000
			},
			want: true,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			call := valid
			format := *valid.AudioFormat
			call.AudioFormat = &format
			if test.mutate != nil {
				test.mutate(&call)
			}
			projected := projectCall(call, store.LineSummary{}, "", time.Time{}, 0)
			if projected.MediaAvailable != test.want {
				t.Fatalf(
					"MediaAvailable = %t, want %t for %+v",
					projected.MediaAvailable,
					test.want,
					call,
				)
			}
		})
	}
}

func connectedAgent(observedAt time.Time) *fakeAgent {
	return &fakeAgent{
		health: agentclient.Health{
			Status:       "ok",
			APIVersion:   agentclient.APIVersion,
			AgentVersion: "test",
			Provider: agentclient.ProviderHealth{
				Name:           "org.freedesktop.ModemManager1",
				Available:      true,
				BootEpoch:      "boot-1",
				RuntimeVersion: "1.24.0",
			},
		},
		snapshot: agentclient.Snapshot{
			Revision:   "snapshot-3",
			ObservedAt: observedAt,
			Lines: []agentclient.Line{{
				ID:                  "line-1",
				Model:               "Fixture modem",
				EquipmentIdentifier: "990000000000001",
				SIMIdentifier:       "8901000000000000001",
				IMSI:                "440500000000001",
				HomeCountryISO:      "JP",
				OwnNumbers:          []string{"+819012345678"},
				Capabilities: agentclient.LineCapabilities{
					Dial:        true,
					AnswerCall:  true,
					HangupCall:  true,
					RejectCall:  true,
					SendDTMF:    true,
					SendMessage: true,
				},
			}},
		},
	}
}

type zeroReader struct{}

func (zeroReader) Read(buffer []byte) (int, error) {
	clear(buffer)
	return len(buffer), nil
}

func TestEndCallSendsTheHangupAgainAfterAFailedAttempt(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.November, 12, 9, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.actionError = &agentclient.OperationError{
		Status:  http.StatusServiceUnavailable,
		Code:    "unavailable",
		Message: "modem did not hang up",
	}
	repository := &fakeRepository{
		call: store.Call{ID: "call-app-1", Phase: "active"},
		target: store.CallControlTarget{
			AppID:          "call-app-1",
			EndpointCallID: "call-endpoint-1",
			Phase:          "active",
		},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	for attempt := 1; attempt <= 2; attempt++ {
		if err := service.EndCall(context.Background(), "call-app-1"); !errors.Is(err, ErrUnavailable) {
			t.Fatalf("attempt %d: EndCall() error = %v, want ErrUnavailable", attempt, err)
		}
		if len(agent.actionRequests) != attempt {
			t.Fatalf("attempt %d: hangups sent = %d, want %d", attempt, len(agent.actionRequests), attempt)
		}
	}
	if agent.actionRequests[0].RequestID == agent.actionRequests[1].RequestID {
		t.Fatalf("both attempts used request id %q", agent.actionRequests[0].RequestID)
	}
}

func TestRefreshRefusesASnapshotWhoseCallNamesAnUnknownLine(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.November, 12, 10, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.snapshot.Calls = []agentclient.Call{{
		ID:        "call-endpoint-1",
		LineID:    "line-gone",
		Number:    "+818012345678",
		Direction: "incoming",
		State:     "active",
	}}
	repository := &fakeRepository{}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	_, err = service.Refresh(context.Background())
	if !errors.Is(err, ErrUnavailable) || !errors.Is(err, agentclient.ErrProtocol) {
		t.Fatalf("Refresh() error = %v, want an unavailable protocol error", err)
	}
	if repository.snapshot.Revision != "" || len(repository.snapshot.Calls) != 0 {
		t.Fatalf("stored snapshot = %+v; an inconsistent snapshot must not be stored", repository.snapshot)
	}
}

func TestUnreadableModemTimestampIsReportedOnce(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, time.November, 12, 11, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.snapshot.Messages = []agentclient.Message{
		{ID: "message-bad", LineID: "line-1", Number: "+818012345678", Text: "a", Direction: "incoming", State: "received", Timestamp: "yesterday"},
		{ID: "message-good", LineID: "line-1", Number: "+818012345678", Text: "b", Direction: "incoming", State: "received", Timestamp: "2026-11-12T10:00:00+09"},
		{ID: "message-unstamped", LineID: "line-1", Number: "+818012345678", Text: "c", Direction: "incoming", State: "received"},
	}
	service, err := New(agent, &fakeRepository{}, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	var output bytes.Buffer
	service.SetLogger(slog.New(slog.NewTextHandler(&output, nil)))

	for range 2 {
		service.logUnreadableModemTimestamps(agent.snapshot)
	}
	if got := strings.Count(output.String(), "modem timestamp could not be read"); got != 1 {
		t.Fatalf("reports = %d, want 1; log = %s", got, output.String())
	}
	if !strings.Contains(output.String(), "message-bad") {
		t.Fatalf("the report does not name the message: %s", output.String())
	}
}

func TestDuplicateSIMQuarantineIsReportedWhenItChanges(t *testing.T) {
	t.Parallel()

	service, err := New(connectedAgent(time.Now()), &fakeRepository{}, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	var output bytes.Buffer
	service.SetLogger(slog.New(slog.NewTextHandler(&output, nil)))

	service.reportDuplicateSubscriptionQuarantine(nil)
	if output.Len() != 0 {
		t.Fatalf("nothing is hidden, but it was reported: %s", output.String())
	}
	for range 3 {
		service.reportDuplicateSubscriptionQuarantine([]string{"line-b"})
	}
	if got := strings.Count(output.String(), "are hidden"); got != 1 || !strings.Contains(output.String(), "line-b") {
		t.Fatalf("reports = %d, want one naming line-b; log = %s", got, output.String())
	}
	service.reportDuplicateSubscriptionQuarantine(nil)
	if !strings.Contains(output.String(), "no modem line is hidden") {
		t.Fatalf("the end of the quarantine was not reported: %s", output.String())
	}
}

func TestRepeatedSendMessageRequestReachesTheModemOnce(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.November, 12, 12, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.messageResult = agentclient.CommandReceipt{
		RequestID:  "request-message-replay",
		ResourceID: "message-endpoint-replay",
	}
	repository := &fakeRepository{
		message: store.Message{ID: 7, Content: "once"},
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }
	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("Refresh() error = %v", err)
	}
	input := SendMessageInput{
		RequestID: "request-message-replay",
		LineID:    "line-stable",
		Number:    "+818012345678",
		Text:      "once",
	}

	for attempt := 1; attempt <= 3; attempt++ {
		if _, err := service.SendMessage(context.Background(), input); err != nil {
			t.Fatalf("attempt %d: SendMessage() error = %v", attempt, err)
		}
		if len(agent.messageRequests) != 1 {
			t.Fatalf("attempt %d: messages sent to the modem = %d, want 1", attempt, len(agent.messageRequests))
		}
	}

	changed := input
	changed.Text = "a different text under the same request id"
	if _, err := service.SendMessage(context.Background(), changed); !errors.Is(err, ErrConflict) {
		t.Fatalf("SendMessage() with changed text error = %v, want ErrConflict", err)
	}
	if len(agent.messageRequests) != 1 {
		t.Fatalf("the conflicting request reached the modem: %d sends", len(agent.messageRequests))
	}
}

// departingClientAgent is asked to send while the page that asked for it goes away.
type departingClientAgent struct {
	*fakeAgent
	clientLeaves context.CancelFunc
}

func (agent *departingClientAgent) SendMessage(
	ctx context.Context,
	request agentclient.SendMessageRequest,
) (agentclient.CommandReceipt, error) {
	agent.clientLeaves()
	if err := ctx.Err(); err != nil {
		return agentclient.CommandReceipt{}, err
	}
	return agent.fakeAgent.SendMessage(ctx, request)
}

func (agent *departingClientAgent) Health(ctx context.Context) (agentclient.Health, error) {
	if err := ctx.Err(); err != nil {
		return agentclient.Health{}, err
	}
	return agent.fakeAgent.Health(ctx)
}

func TestMessageIsSentToItsEndWhenThePageGoesAway(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.November, 12, 12, 0, 0, 0, time.UTC)
	request, clientLeaves := context.WithCancel(context.Background())
	agent := &departingClientAgent{fakeAgent: connectedAgent(now), clientLeaves: clientLeaves}
	agent.messageResult = agentclient.CommandReceipt{
		RequestID:  "request-page-gone",
		ResourceID: "message-endpoint-page-gone",
	}
	repository := &fakeRepository{
		snapshotResult: store.HardwareSnapshotResult{
			LineIDsByEndpoint: map[string]string{"line-1": "line-stable"},
		},
	}
	service, err := New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }
	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("Refresh() error = %v", err)
	}
	input := SendMessageInput{
		RequestID: "request-page-gone",
		LineID:    "line-stable",
		Number:    "+818012345678",
		Text:      "on my way",
	}

	if _, err := service.SendMessage(request, input); err != nil {
		t.Fatalf("SendMessage() error = %v, want the message sent although nobody waits for it", err)
	}
	if got := repository.messageInput.RequestID; got != input.RequestID {
		t.Fatalf("stored request ID = %q, want %q, by which the page finds its message again", got, input.RequestID)
	}
	if !service.CurrentStatus().Connected {
		t.Fatal("the modems count as disconnected for everybody because one page went away")
	}
	if _, err := service.SendMessage(context.Background(), input); err != nil {
		t.Fatalf("SendMessage() after the page was loaded again: %v", err)
	}
	if len(agent.messageRequests) != 1 {
		t.Fatalf("messages sent to the modem = %d, want 1", len(agent.messageRequests))
	}
}

func TestCommandReplayErrorsAreSpecificToSendingMessages(t *testing.T) {
	ctx := context.Background()
	const requestID = "request-command-replay"
	for _, operation := range []string{
		"send_message", "start_call", "call_hangup", "device_configuration_apply",
		"sim_enable", "save_connection_profile", "delete_connection_profile", "ussd_cancel",
	} {
		for _, test := range []struct {
			status, journalError string
			messageError         error
		}{
			{store.HardwareCommandPending, "", ErrRequestPending},
			{store.HardwareCommandIndeterminate, "transport", ErrRequestIndeterminate},
			{store.HardwareCommandFailed, "unavailable", ErrRequestIndeterminate},
		} {
			t.Run(operation+"/"+test.status, func(t *testing.T) {
				digest := commandDigest(operation, "example")
				repository := &fakeRepository{commands: map[string]store.HardwareCommand{
					requestID: {
						RequestID: requestID, Operation: operation, PayloadDigest: digest,
						Status: test.status, ErrorCode: test.journalError,
					},
				}}
				service := &Service{repository: repository}
				want := error(ErrConflict)
				if operation == "send_message" {
					want = test.messageError
				}
				if _, replay, err := service.beginCommand(ctx, requestID, operation, digest); replay || !errors.Is(err, want) {
					t.Fatalf("command replay = %v, error = %v, want %v", replay, err, want)
				}
			})
		}
	}
}

func TestIncompatibleAgentReceivesNoDialOrMessage(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.November, 12, 12, 30, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.health.APIVersion = "v0-incompatible"
	service, err := New(agent, &fakeRepository{}, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }
	_, _ = service.Refresh(context.Background())

	if _, err := service.SendMessage(context.Background(), SendMessageInput{
		RequestID: "request-incompatible-message",
		LineID:    "line-1",
		Number:    "+818012345678",
		Text:      "must not be sent",
	}); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("SendMessage() error = %v, want ErrUnavailable", err)
	}
	if _, err := service.StartCall(context.Background(), StartCallInput{
		RequestID: "request-incompatible-call",
		LineID:    "line-1",
		Number:    "+818012345678",
	}); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("StartCall() error = %v, want ErrUnavailable", err)
	}
	if len(agent.messageRequests) != 0 || len(agent.startRequests) != 0 {
		t.Fatalf(
			"an incompatible Agent received commands: messages = %+v, calls = %+v",
			agent.messageRequests,
			agent.startRequests,
		)
	}
}

func TestDialAndMessageNameTheSIMTheLineCarried(t *testing.T) {
	t.Parallel()
	now := time.Date(2026, time.November, 12, 13, 0, 0, 0, time.UTC)
	agent := connectedAgent(now)
	agent.messageResult = agentclient.CommandReceipt{
		RequestID:  "request-message-sim",
		ResourceID: "message-endpoint-sim",
	}
	agent.startError = &agentclient.OperationError{
		Status:  http.StatusConflict,
		Code:    "conflict",
		Message: "the SIM in this line is not the one the request was made for",
	}
	service, err := New(agent, &fakeRepository{}, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	service.now = func() time.Time { return now }
	if _, err := service.Refresh(context.Background()); err != nil {
		t.Fatalf("Refresh() error = %v", err)
	}
	const simInSnapshot = "8901000000000000001"

	if _, err := service.SendMessage(context.Background(), SendMessageInput{
		RequestID: "request-message-sim",
		LineID:    "line-1",
		Number:    "+818012345678",
		Text:      "hello",
	}); err != nil {
		t.Fatalf("SendMessage() error = %v", err)
	}
	if len(agent.messageRequests) != 1 || agent.messageRequests[0].ExpectedSIMIdentifier != simInSnapshot {
		t.Fatalf("message requests = %+v, want the snapshot's SIM", agent.messageRequests)
	}

	// The Agent refuses a dial whose SIM changed; the caller sees a conflict.
	_, err = service.StartCall(context.Background(), StartCallInput{
		RequestID: "request-call-sim",
		LineID:    "line-1",
		Number:    "+818012345678",
	})
	if !errors.Is(err, ErrConflict) {
		t.Fatalf("StartCall() error = %v, want ErrConflict", err)
	}
	if len(agent.startRequests) != 1 || agent.startRequests[0].ExpectedSIMIdentifier != simInSnapshot {
		t.Fatalf("start requests = %+v, want the snapshot's SIM", agent.startRequests)
	}
}
