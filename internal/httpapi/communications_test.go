package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"maps"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/calllease"
	"github.com/human-agent65535/modemdeck/internal/communication"
	"github.com/human-agent65535/modemdeck/internal/networkruntime"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/store"
)

type fakeCommunications struct {
	status             communication.Status
	statusError        error
	statusCalls        int
	currentStatusCalls int
	message            store.Message
	messageInput       communication.SendMessageInput
	messageError       error
	call               store.Call
	replayStartInput   communication.StartCallInput
	startInput         communication.StartCallInput
	startReplay        bool
	replayError        error
	startError         error
	startCalls         int
	onStart            func()
	actionInput        communication.CallActionInput
	replayActionInput  communication.CallActionInput
	actionReplay       bool
	actionError        error
	actionCalls        int
	onAction           func()
	active             []store.Call
	activeError        error
	endCallID          string
	endCallError       error
}

func (service *fakeCommunications) ReplayStartCall(
	_ context.Context,
	input communication.StartCallInput,
) (store.Call, bool, error) {
	service.replayStartInput = input
	return service.call, service.startReplay, service.replayError
}

func (service *fakeCommunications) Status(context.Context) (communication.Status, error) {
	service.statusCalls++
	return service.status, service.statusError
}

func (service *fakeCommunications) CurrentStatus() communication.Status {
	service.currentStatusCalls++
	return service.status
}

func (service *fakeCommunications) SendMessage(
	_ context.Context,
	input communication.SendMessageInput,
) (store.Message, error) {
	service.messageInput = input
	return service.message, service.messageError
}

func (service *fakeCommunications) StartCall(
	_ context.Context,
	input communication.StartCallInput,
) (store.Call, error) {
	service.startCalls++
	service.startInput = input
	if service.onStart != nil {
		service.onStart()
	}
	return service.call, service.startError
}

func (service *fakeCommunications) ReplayCallAction(
	_ context.Context,
	input communication.CallActionInput,
) (store.Call, bool, error) {
	service.replayActionInput = input
	return service.call, service.actionReplay, service.replayError
}

func (service *fakeCommunications) CallAction(
	_ context.Context,
	input communication.CallActionInput,
) (store.Call, error) {
	service.actionCalls++
	service.actionInput = input
	if service.onAction != nil {
		service.onAction()
	}
	return service.call, service.actionError
}

func (service *fakeCommunications) ActiveCalls(context.Context) ([]store.Call, error) {
	return service.active, service.activeError
}

func (service *fakeCommunications) EndCall(_ context.Context, callID string) error {
	service.endCallID = callID
	return service.endCallError
}

func TestMessageCommandForwardsExplicitLineAndIdempotencyKey(t *testing.T) {
	t.Parallel()

	communications := &fakeCommunications{message: store.Message{
		ID:        7,
		LineID:    "line-1",
		Peer:      "+818012345678",
		Content:   "hello",
		Direction: "outgoing",
		State:     "sending",
	}}
	api, err := New(&fakeRepository{}, Options{
		Communications:        communications,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPost,
		"/api/v1/messages",
		bytes.NewBufferString(`{"line_id":"line-1","to":"+818012345678","content":"hello"}`),
	)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Idempotency-Key", "request-message-1")
	response := httptest.NewRecorder()
	api.ServeHTTP(response, request)

	if response.Code != http.StatusCreated {
		t.Fatalf("status = %d; body = %s", response.Code, response.Body.String())
	}
	if communications.messageInput.RequestID != "request-message-1" ||
		communications.messageInput.LineID != "line-1" ||
		communications.messageInput.Number != "+818012345678" ||
		communications.messageInput.Text != "hello" {
		t.Fatalf("message input = %+v", communications.messageInput)
	}
	var body messageResponse
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil || body.Message.ID != 7 {
		t.Fatalf("message response = %+v, error = %v", body, err)
	}
}

func TestHTTPCommandRequestIDCannotUseInternalNamespace(t *testing.T) {
	t.Parallel()
	communications := &fakeCommunications{}
	api, err := New(&fakeRepository{}, Options{
		Communications:        communications,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPost,
		"/api/v1/messages",
		bytes.NewBufferString(`{
			"request_id":"internal_end-call_123",
			"line_id":"line-1",
			"to":"+818012345678",
			"content":"hello"
		}`),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()
	api.ServeHTTP(response, request)

	assertAPIError(t, response, http.StatusUnprocessableEntity, "invalid_argument")
	if communications.messageInput.RequestID != "" {
		t.Fatalf("reserved request reached communication service: %+v", communications.messageInput)
	}
}

func TestMessageReadUsesExactLineAndPeer(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{messageUnreadSummary: store.MessageUnreadSummary{
		BadgeCount:         4,
		UnreadMessageCount: 4,
		UnreadThreadCount:  2,
	}}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPatch,
		"/api/v1/messages/read",
		bytes.NewBufferString(`{"line_id":"  line-main  ","peer":"  +818012345678  ","through_message_id":42}`),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200; body = %s", response.Code, response.Body.String())
	}
	if repository.messageReadIdentity.LineID != "line-main" ||
		repository.messageReadIdentity.Peer != "+818012345678" ||
		repository.messageReadIdentity.ThroughMessageID != 42 {
		t.Fatalf(
			"message read identity = %q %q",
			repository.messageReadIdentity.LineID,
			repository.messageReadIdentity.Peer,
		)
	}
}

func TestMessageThreadDeleteUsesExactIdentityAndPublishesDurableRevision(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	events := runtimeevents.NewHub()
	api, err := New(repository, Options{
		RuntimeEvents:         events,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodDelete,
		"/api/v1/messages/threads",
		bytes.NewBufferString(`{"line_id":"  line-main  ","peer":"  +818012345678  "}`),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200; body = %s", response.Code, response.Body.String())
	}
	if repository.messageDeleteIdentity.LineID != "line-main" ||
		repository.messageDeleteIdentity.Peer != "+818012345678" {
		t.Fatalf("message deletion identity = %+v", repository.messageDeleteIdentity)
	}
	signal, _, cancel := events.Subscribe()
	cancel()
	if signal.Revision != 1 || signal.DataRevision != 1 {
		t.Fatalf("runtime signal = %+v", signal)
	}
}

func TestMessageThreadStateUpdatesMultipleExactIdentities(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	events := runtimeevents.NewHub()
	api, err := New(repository, Options{
		RuntimeEvents:         events,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPatch,
		"/api/v1/messages/threads/state",
		bytes.NewBufferString(
			`{"action":"favorite","threads":[{"line_id":" line-main ","peer":" +818012345678 "},{"line_id":"line-travel","peer":"+84900000000"}]}`,
		),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200; body = %s", response.Code, response.Body.String())
	}
	if repository.messageUpdateAction != store.MessageThreadFavorite {
		t.Fatalf("action = %q, want favorite", repository.messageUpdateAction)
	}
	want := []store.MessageThreadIdentity{
		{LineID: "line-main", Peer: "+818012345678"},
		{LineID: "line-travel", Peer: "+84900000000"},
	}
	if len(repository.messageUpdateThreads) != len(want) {
		t.Fatalf("threads = %+v, want %+v", repository.messageUpdateThreads, want)
	}
	for index := range want {
		if repository.messageUpdateThreads[index] != want[index] {
			t.Fatalf("thread %d = %+v, want %+v", index, repository.messageUpdateThreads[index], want[index])
		}
	}
	signal, _, cancel := events.Subscribe()
	cancel()
	if signal.Revision != 1 || signal.DataRevision != 1 {
		t.Fatalf("runtime signal = %+v", signal)
	}
}

func TestMissedCallsReadPersistsThroughRepository(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(http.MethodPatch, "/api/v1/calls/missed/read", nil)
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusNoContent {
		t.Fatalf("status = %d, want 204; body = %s", response.Code, response.Body.String())
	}
	if repository.missedReadCalls != 1 {
		t.Fatalf("MarkMissedCallsRead() calls = %d, want 1", repository.missedReadCalls)
	}
}

func TestMissedCallsReadRejectsOtherMethods(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	response := httptest.NewRecorder()

	api.ServeHTTP(
		response,
		httptest.NewRequest(http.MethodGet, "/api/v1/calls/missed/read", nil),
	)

	if response.Code != http.StatusMethodNotAllowed {
		t.Fatalf("status = %d, want 405; body = %s", response.Code, response.Body.String())
	}
	if repository.missedReadCalls != 0 {
		t.Fatalf("MarkMissedCallsRead() calls = %d, want 0", repository.missedReadCalls)
	}
}

func TestSingleMissedCallReadAndCallDeletionUseExactCallID(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	recordings := &fakeRecordingService{}
	api, err := New(repository, Options{
		Recording:             recordings,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	readResponse := httptest.NewRecorder()
	api.ServeHTTP(
		readResponse,
		httptest.NewRequest(http.MethodPatch, "/api/v1/calls/call-history/read", nil),
	)
	if readResponse.Code != http.StatusNoContent {
		t.Fatalf("read status = %d; body = %s", readResponse.Code, readResponse.Body.String())
	}
	if len(repository.missedReadIDs) != 1 ||
		repository.missedReadIDs[0] != "call-history" {
		t.Fatalf("missed read IDs = %+v", repository.missedReadIDs)
	}

	deleteResponse := httptest.NewRecorder()
	api.ServeHTTP(
		deleteResponse,
		httptest.NewRequest(http.MethodDelete, "/api/v1/calls/call-history", nil),
	)
	if deleteResponse.Code != http.StatusNoContent {
		t.Fatalf(
			"delete status = %d; body = %s",
			deleteResponse.Code,
			deleteResponse.Body.String(),
		)
	}
	if recordings.deleteCallID != "call-history" {
		t.Fatalf("deleted call ID = %q", recordings.deleteCallID)
	}
}

func TestCallsBatchMarksUnreadAndDeduplicatesIDs(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPatch,
		"/api/v1/calls/batch",
		bytes.NewBufferString(
			`{"action":"unread","ids":[" call-one ","call-one","call-two"]}`,
		),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusNoContent {
		t.Fatalf("status = %d, want 204; body = %s", response.Code, response.Body.String())
	}
	if len(repository.missedUnreadIDs) != 2 ||
		repository.missedUnreadIDs[0] != "call-one" ||
		repository.missedUnreadIDs[1] != "call-two" {
		t.Fatalf("missed unread IDs = %+v", repository.missedUnreadIDs)
	}
}

func TestCallsBatchFavoritesDeduplicateIDsAndPersistTheRequestedState(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPatch,
		"/api/v1/calls/batch",
		bytes.NewBufferString(
			`{"action":"favorite","ids":[" call-one ","call-one","call-two"]}`,
		),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusNoContent {
		t.Fatalf("status = %d, want 204; body = %s", response.Code, response.Body.String())
	}
	if !repository.callFavorite ||
		len(repository.callFavoriteIDs) != 2 ||
		repository.callFavoriteIDs[0] != "call-one" ||
		repository.callFavoriteIDs[1] != "call-two" {
		t.Fatalf(
			"call favorite update = favorite %v IDs %+v",
			repository.callFavorite,
			repository.callFavoriteIDs,
		)
	}
}

func TestCallsBatchDeleteCascadesThroughRecordingService(t *testing.T) {
	t.Parallel()

	recordings := &fakeRecordingService{}
	api, err := New(&fakeRepository{}, Options{
		Recording:             recordings,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPatch,
		"/api/v1/calls/batch",
		bytes.NewBufferString(
			`{"action":"delete","ids":["call-one","call-two"]}`,
		),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusNoContent {
		t.Fatalf("status = %d, want 204; body = %s", response.Code, response.Body.String())
	}
	if len(recordings.deleteCallIDs) != 2 ||
		recordings.deleteCallIDs[0] != "call-one" ||
		recordings.deleteCallIDs[1] != "call-two" {
		t.Fatalf("deleted call IDs = %+v", recordings.deleteCallIDs)
	}
}

func TestMessagesUseStableLineIdentity(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodGet,
		"/api/v1/messages?line_id=line-main&peer=%2B818012345678",
		nil,
	)
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200; body = %s", response.Code, response.Body.String())
	}
	if repository.messageQuery.LineID != "line-main" ||
		repository.messageQuery.Peer != "+818012345678" ||
		!repository.messageQuery.Chronological {
		t.Fatalf("message query = %+v", repository.messageQuery)
	}
}

func TestMessageReadRejectsLegacyHardwareIdentity(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPatch,
		"/api/v1/messages/read",
		bytes.NewBufferString(
			`{"local_phone":"  +81 90 1234 5678  ","iccid":"stale-iccid","peer":"  +818012345678  "}`,
		),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400; body = %s", response.Code, response.Body.String())
	}
	if repository.messageReadIdentity != (store.MessageThreadIdentity{}) {
		t.Fatalf("repository was called with legacy identity: %+v", repository.messageReadIdentity)
	}
}

func TestMessageReadReportsIdentityFailures(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name       string
		storeError error
		wantStatus int
		wantCode   string
	}{{
		name:       "missing exact thread",
		storeError: store.ErrMessageThreadNotFound,
		wantStatus: http.StatusNotFound,
		wantCode:   "message_thread_not_found",
	}}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			repository := &fakeRepository{messageReadError: test.storeError}
			api, err := New(repository, Options{disableAuthentication: true})
			if err != nil {
				t.Fatalf("New() error = %v", err)
			}
			request := httptest.NewRequest(
				http.MethodPatch,
				"/api/v1/messages/read",
				bytes.NewBufferString(`{"line_id":"line-main","peer":"+818012345678"}`),
			)
			request.Header.Set("Content-Type", "application/json")
			response := httptest.NewRecorder()

			api.ServeHTTP(response, request)

			assertAPIError(t, response, test.wantStatus, test.wantCode)
		})
	}
}

func TestCommandRejectsConflictingRequestIdentities(t *testing.T) {
	t.Parallel()

	communications := &fakeCommunications{}
	api, err := New(&fakeRepository{}, Options{
		Communications:        communications,
		CallLeases:            &fakeCallLeases{},
		CallMedia:             &httpSocketMedia{},
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPost,
		"/api/v1/calls/prepare",
		bytes.NewBufferString(`{"request_id":"body-id","line_id":"line-1","number":"+818012345678"}`),
	)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Idempotency-Key", "header-id")
	response := httptest.NewRecorder()
	api.ServeHTTP(response, request)

	assertAPIError(t, response, http.StatusBadRequest, "invalid_argument")
	if communications.startInput.LineID != "" {
		t.Fatalf("communication service was invoked with %+v", communications.startInput)
	}
}

func TestCallControlAndActiveCallRoutes(t *testing.T) {
	t.Parallel()

	call := store.Call{
		ID:             "call-app-1",
		LineID:         "line-stable",
		EndpointLineID: "endpoint-1",
		Direction:      "incoming",
		RemoteNumber:   "+818012345678",
		Phase:          "active",
		CreatedAt:      "2026-07-23T12:00:00Z",
		Bearer:         "volte",
	}
	communications := &fakeCommunications{call: call, active: []store.Call{call}}
	leases := &fakeCallLeases{control: calllease.ControlOwned}
	api, err := New(&fakeRepository{}, Options{
		Communications:        communications,
		CallLeases:            leases,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}

	activeResponse := httptest.NewRecorder()
	api.ServeHTTP(
		activeResponse,
		httptest.NewRequest(
			http.MethodGet,
			"/api/v1/calls/active",
			nil,
		),
	)
	if activeResponse.Code != http.StatusOK {
		t.Fatalf("active status = %d; body = %s", activeResponse.Code, activeResponse.Body.String())
	}
	if cacheControl := activeResponse.Header().Get("Cache-Control"); cacheControl != "no-store" {
		t.Fatalf("active Cache-Control = %q, want no-store", cacheControl)
	}
	var active activeCallsResponse
	if err := json.Unmarshal(activeResponse.Body.Bytes(), &active); err != nil ||
		len(active.Calls) != 1 || active.Calls[0].Bearer != "volte" ||
		active.Calls[0].LineID != "line-stable" ||
		active.Calls[0].ControlState != string(calllease.ControlOwned) {
		t.Fatalf("active response = %+v, error = %v", active, err)
	}
	if leases.projects != 1 ||
		len(leases.projected) != 1 ||
		leases.projected[0].ID != "call-app-1" ||
		leases.holderID != developmentCallLeaseHolderID {
		t.Fatalf("ownership projection = %+v", leases)
	}
	if leases.reads != 0 || leases.reservationReads != 0 {
		t.Fatalf(
			"active calls used split ownership reads: states=%d reservations=%d",
			leases.reads,
			leases.reservationReads,
		)
	}

	actionRequest := httptest.NewRequest(
		http.MethodPost,
		"/api/v1/calls/call-app-1/dtmf",
		bytes.NewBufferString(`{"request_id":"request-dtmf-1","digits":"12#"}`),
	)
	actionRequest.Header.Set("Content-Type", "application/json")
	actionResponse := httptest.NewRecorder()
	api.ServeHTTP(actionResponse, actionRequest)
	if actionResponse.Code != http.StatusAccepted {
		t.Fatalf("action status = %d; body = %s", actionResponse.Code, actionResponse.Body.String())
	}
	var accepted map[string]string
	if err := json.Unmarshal(actionResponse.Body.Bytes(), &accepted); err != nil ||
		accepted["request_id"] != "request-dtmf-1" ||
		accepted["call_id"] != "call-app-1" {
		t.Fatalf("accepted action = %+v, error = %v", accepted, err)
	}
	if communications.actionInput.CallID != "call-app-1" ||
		communications.actionInput.Action != "dtmf" ||
		communications.actionInput.Digits != "12#" ||
		communications.actionInput.RequestID != "request-dtmf-1" ||
		communications.actionInput.RequestScope != developmentCallLeaseHolderID {
		t.Fatalf("action input = %+v", communications.actionInput)
	}
}

func TestActiveCallReportsOccupiedToAnotherBrowser(t *testing.T) {
	t.Parallel()

	call := store.Call{
		ID:           "call-app-1",
		LineID:       "line-stable",
		Direction:    "incoming",
		RemoteNumber: "+818012345678",
		Phase:        "active",
	}
	leases := &fakeCallLeases{control: calllease.ControlOccupied}
	api, err := New(&fakeRepository{}, Options{
		Communications:        &fakeCommunications{active: []store.Call{call}},
		CallLeases:            leases,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	response := httptest.NewRecorder()
	api.ServeHTTP(
		response,
		httptest.NewRequest(
			http.MethodGet,
			"/api/v1/calls/active",
			nil,
		),
	)

	if response.Code != http.StatusOK {
		t.Fatalf("status = %d; body = %s", response.Code, response.Body.String())
	}
	var body activeCallsResponse
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if len(body.Calls) != 1 ||
		body.Calls[0].ControlState != string(calllease.ControlOccupied) {
		t.Fatalf("active calls = %+v", body.Calls)
	}
	if leases.holderID != developmentCallLeaseHolderID {
		t.Fatalf("ownership checked for holder %q", leases.holderID)
	}
}

func TestActiveCallsOmitRingingCallHeldByDoNotDisturb(t *testing.T) {
	t.Parallel()

	screened := store.Call{
		ID:           "call-screened",
		LineID:       "line-stable",
		Direction:    "incoming",
		RemoteNumber: "+818012345678",
		Phase:        "ringing",
		DoNotDisturb: true,
	}
	offered := screened
	offered.ID = "call-offered"
	offered.DoNotDisturb = false
	api, err := New(&fakeRepository{}, Options{
		Communications:        &fakeCommunications{active: []store.Call{screened, offered}},
		CallLeases:            &fakeCallLeases{control: calllease.ControlAvailable},
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	response := httptest.NewRecorder()
	api.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/api/v1/calls/active", nil))

	if response.Code != http.StatusOK {
		t.Fatalf("status = %d; body = %s", response.Code, response.Body.String())
	}
	var body activeCallsResponse
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if len(body.Calls) != 1 || body.Calls[0].ID != offered.ID {
		t.Fatalf("active calls = %+v; want only %q", body.Calls, offered.ID)
	}
}

func TestActiveCallsIncludeOutgoingLineReservations(t *testing.T) {
	t.Parallel()

	createdAt := time.Date(2026, time.July, 29, 12, 0, 0, 0, time.UTC)
	leases := &fakeCallLeases{reservations: []calllease.OutgoingReservation{{
		ID:           "request-call-1",
		LineID:       "line-stable",
		HolderID:     "browser-1",
		CreatedAt:    createdAt,
		ControlState: calllease.ControlOccupied,
	}}}
	api, err := New(&fakeRepository{}, Options{
		Communications:        &fakeCommunications{},
		CallLeases:            leases,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	response := httptest.NewRecorder()
	api.ServeHTTP(
		response,
		httptest.NewRequest(
			http.MethodGet,
			"/api/v1/calls/active",
			nil,
		),
	)

	if response.Code != http.StatusOK {
		t.Fatalf("status = %d; body = %s", response.Code, response.Body.String())
	}
	var body activeCallsResponse
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if len(body.Reservations) != 1 {
		t.Fatalf("reservations = %+v", body.Reservations)
	}
	reservation := body.Reservations[0]
	if reservation.RequestID != "request-call-1" ||
		reservation.LineID != "line-stable" ||
		reservation.ControlState != string(calllease.ControlOccupied) ||
		reservation.CreatedAt != createdAt.Format(time.RFC3339Nano) {
		t.Fatalf("reservation = %+v", reservation)
	}
	if leases.projects != 1 ||
		leases.reads != 0 ||
		leases.reservationReads != 0 {
		t.Fatalf("ownership projection calls = %+v", leases)
	}
}

func TestSecondBrowserCannotAnswerClaimedIncomingCall(t *testing.T) {
	t.Parallel()

	communications := &fakeCommunications{}
	leases := &fakeCallLeases{err: calllease.ErrCallOwned}
	api, err := New(&fakeRepository{}, Options{
		Communications:        communications,
		CallLeases:            leases,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(
		http.MethodPost,
		"/api/v1/calls/call-1/answer",
		bytes.NewBufferString(
			`{"request_id":"request-answer-2"}`,
		),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	assertAPIError(t, response, http.StatusConflict, "line_in_use")
	if leases.claims != 1 {
		t.Fatalf("claim calls = %d, want 1", leases.claims)
	}
	if communications.actionInput.CallID != "" {
		t.Fatalf("second answer reached modem control: %+v", communications.actionInput)
	}
}

func TestLegacyDirectOutgoingCallRequiresPreparedMedia(t *testing.T) {
	for _, scenario := range []string{"fresh", "durable replay", "concurrent retry", "dial failure", "ownership failure", "holder busy"} {
		t.Run(scenario, func(t *testing.T) {
			communications := &fakeCommunications{startReplay: scenario == "durable replay"}
			leases := &fakeCallLeases{}
			switch scenario {
			case "concurrent retry":
				leases.reserveReplay = true
			case "dial failure":
				communications.startError = communication.ErrUnavailable
			case "ownership failure":
				leases.activateErr = calllease.ErrCallNotActive
			case "holder busy":
				leases.reserveErr = calllease.ErrHolderBusy
			}
			api, err := New(&fakeRepository{}, Options{Communications: communications, CallLeases: leases, disableAuthentication: true})
			if err != nil {
				t.Fatal(err)
			}
			request := httptest.NewRequest(http.MethodPost, "/api/v1/calls", strings.NewReader(`{"request_id":"legacy","line_id":"line","number":"+81000000001"}`))
			request.Header.Set("Content-Type", "application/json")
			response := httptest.NewRecorder()
			api.ServeHTTP(response, request)
			assertAPIError(t, response, http.StatusConflict, "outgoing_media_required")
			if communications.startCalls != 0 || leases.reserves != 0 || leases.activations != 0 {
				t.Fatal("legacy path bypassed media", communications.startCalls)
			}
		})
	}
}

type leaseTestCalls map[string]store.Call

func (calls leaseTestCalls) CallByID(_ context.Context, id string) (store.Call, error) {
	call, found := calls[id]
	if !found {
		return store.Call{}, store.ErrCallNotFound
	}
	return call, nil
}

func (calls leaseTestCalls) ActiveCalls(context.Context) ([]store.Call, error) {
	return slices.Collect(maps.Values(calls)), nil
}

// callControlHTTP serves the call routes over a real ownership manager that
// knows the given calls.
func callControlHTTP(t *testing.T, calls leaseTestCalls) (*fakeCommunications, *calllease.Manager, func(method, path, body string) *httptest.ResponseRecorder) {
	t.Helper()
	communications := &fakeCommunications{}
	leases, err := calllease.New(calls, communications, calllease.Options{})
	if err != nil {
		t.Fatal(err)
	}
	if err := leases.ReconcileAuthoritativeCalls(t.Context(), nil); err != nil {
		t.Fatal(err)
	}
	if err := leases.ReconcileAuthoritativeCalls(t.Context(), slices.Collect(maps.Values(calls))); err != nil {
		t.Fatal(err)
	}
	api, err := New(&fakeRepository{}, Options{Communications: communications, CallLeases: leases, disableAuthentication: true})
	if err != nil {
		t.Fatal(err)
	}
	return communications, leases, func(method, path, body string) *httptest.ResponseRecorder {
		request := httptest.NewRequest(method, path, strings.NewReader(body))
		request.Header.Set("Content-Type", "application/json")
		response := httptest.NewRecorder()
		api.ServeHTTP(response, request)
		return response
	}
}

// Someone on the phone turns away a second call, whether it waits on the same
// line or rings on another one, and stays on the first.
func TestAnotherCallCanBeDeclinedDuringACall(t *testing.T) {
	t.Parallel()
	for name, line := range map[string]string{"call waiting": "line-1", "another line": "line-2"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			calls := leaseTestCalls{
				"call-1": {ID: "call-1", LineID: "line-1", Direction: "incoming", Phase: "ringing"},
			}
			communications, leases, request := callControlHTTP(t, calls)
			if response := request(http.MethodPost, "/api/v1/calls/call-1/answer", `{"request_id":"answer-1"}`); response.Code != http.StatusAccepted {
				t.Fatalf("answer = %d %s", response.Code, response.Body)
			}
			calls["call-1"] = store.Call{ID: "call-1", LineID: "line-1", Direction: "incoming", Phase: "active"}
			calls["call-2"] = store.Call{ID: "call-2", LineID: line, Direction: "incoming", Phase: "ringing"}
			if err := leases.ReconcileAuthoritativeCalls(t.Context(), slices.Collect(maps.Values(calls))); err != nil {
				t.Fatal(err)
			}
			communications.active = []store.Call{calls["call-1"], calls["call-2"]}
			controls := func() map[string]string {
				var body activeCallsResponse
				if err := json.Unmarshal(request(http.MethodGet, "/api/v1/calls/active", "").Body.Bytes(), &body); err != nil {
					t.Fatal(err)
				}
				states := make(map[string]string)
				for _, call := range body.Calls {
					states[call.ID] = call.ControlState
				}
				return states
			}
			if got, want := controls(), map[string]string{"call-1": "owned", "call-2": "available"}; !maps.Equal(got, want) {
				t.Fatalf("while both are up: %v, want %v", got, want)
			}

			if response := request(http.MethodPost, "/api/v1/calls/call-2/reject", `{"request_id":"reject-2"}`); response.Code != http.StatusAccepted {
				t.Fatalf("reject = %d %s", response.Code, response.Body)
			}
			if input := communications.actionInput; input.CallID != "call-2" || input.Action != "reject" {
				t.Fatalf("command sent = %+v", input)
			}
			// It stops ringing everywhere before the modem has hung it up.
			if got, want := controls(), map[string]string{"call-1": "owned", "call-2": "occupied"}; !maps.Equal(got, want) {
				t.Fatalf("after declining: %v, want %v", got, want)
			}
		})
	}
}

func TestIncomingAnswerIsFirstClaimWins(t *testing.T) {
	t.Parallel()

	communications := &fakeCommunications{}
	leases := &fakeCallLeases{err: calllease.ErrCallOwned}
	api, err := New(&fakeRepository{}, Options{
		Communications:        communications,
		CallLeases:            leases,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(
		http.MethodPost,
		"/api/v1/calls/call-app-1/answer",
		bytes.NewBufferString(
			`{"request_id":"request-answer-1"}`,
		),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	assertAPIError(t, response, http.StatusConflict, "line_in_use")
	if leases.claims != 1 {
		t.Fatalf("claim calls = %d, want 1", leases.claims)
	}
	if communications.actionCalls != 0 {
		t.Fatalf("modem answer calls = %d, want 0", communications.actionCalls)
	}
}

// An answer that failed while the call still rings leaves it to whoever answers
// next. A call that connected, or may have, stays with the device that answered.
func TestFailedAnswerLeavesARingingCallToOtherDevices(t *testing.T) {
	t.Parallel()
	for name, test := range map[string]struct {
		recording string
		failure   error
		connected bool
		want      error
	}{
		"refused by the modem":  {failure: communication.ErrUnavailable},
		"never sent to a modem": {recording: `,"recording_enabled":true`},
		"connected after all":   {failure: communication.ErrUnavailable, connected: true, want: calllease.ErrCallOwned},
		"outcome unknown":       {failure: communication.ErrCallOutcomeIndeterminate, want: calllease.ErrCallOwned},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			calls := leaseTestCalls{
				"call-1": {ID: "call-1", LineID: "line-1", Direction: "incoming", Phase: "ringing"},
			}
			communications, leases, request := callControlHTTP(t, calls)
			communications.actionError = test.failure
			communications.onAction = func() {
				if test.connected {
					calls["call-1"] = store.Call{ID: "call-1", LineID: "line-1", Direction: "incoming", Phase: "active"}
				}
			}
			response := request(http.MethodPost, "/api/v1/calls/call-1/answer", `{"request_id":"answer-1"`+test.recording+`}`)
			if response.Code < http.StatusInternalServerError {
				t.Fatalf("answer = %d %s", response.Code, response.Body)
			}
			if _, err := leases.Claim(t.Context(), "call-1", "another-device"); !errors.Is(err, test.want) {
				t.Fatalf("answering on another device = %v, want %v", err, test.want)
			}
		})
	}
}

// A modem can leave a call out of one list, and an answer can connect after it
// was reported as failed. The conversation goes on, so whoever is on it must be
// able to end it.
func TestPersonOnACallCanStillEndIt(t *testing.T) {
	t.Parallel()
	const first, second = "call-1", "call-2"
	for name, test := range map[string]struct {
		answerError error
		listed      []string // the active call in each snapshot after the answer
	}{
		"missing from one list":                       {listed: []string{first, "", first}},
		"missing from one list, then with another ID": {listed: []string{first, "", second}},
		"listed with another ID":                      {listed: []string{first, second}},
		"answer reported as failed":                   {answerError: communication.ErrUnavailable, listed: []string{first}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			call := func(id, phase string) store.Call {
				return store.Call{ID: id, LineID: "line-1", Direction: "incoming", RemoteNumber: "+818000000001", Phase: phase}
			}
			calls := leaseTestCalls{first: call(first, "ringing")}
			communications, leases, request := callControlHTTP(t, calls)
			communications.actionError = test.answerError
			request(http.MethodPost, "/api/v1/calls/"+first+"/answer", `{"request_id":"answer"}`)
			communications.actionError = nil

			var current string
			for _, current = range test.listed {
				for id := range calls {
					calls[id] = call(id, "ended")
				}
				communications.active = nil
				if current != "" {
					calls[current] = call(current, "active")
					communications.active = []store.Call{calls[current]}
				}
				if err := leases.ReconcileAuthoritativeCalls(t.Context(), communications.active); err != nil {
					t.Fatal(err)
				}
			}

			if state, err := leases.ControlState(t.Context(), current, "another-device"); err != nil || state != calllease.ControlOccupied {
				t.Errorf("the call on another device = %q, %v", state, err)
			}
			if response := request(http.MethodPost, "/api/v1/calls/"+current+"/hangup", `{"request_id":"hangup"}`); response.Code != http.StatusAccepted {
				t.Fatalf("hangup = %d %s", response.Code, response.Body)
			}
			if input := communications.actionInput; input.CallID != current || input.Action != "hangup" {
				t.Fatalf("command sent = %+v", input)
			}
		})
	}
}

func TestNonOwnerCannotControlActiveCall(t *testing.T) {
	t.Parallel()

	communications := &fakeCommunications{}
	leases := &fakeCallLeases{err: calllease.ErrNotOwner}
	api, err := New(&fakeRepository{}, Options{
		Communications:        communications,
		CallLeases:            leases,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(
		http.MethodPost,
		"/api/v1/calls/call-app-1/hangup",
		bytes.NewBufferString(
			`{"request_id":"request-hangup-1"}`,
		),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	assertAPIError(t, response, http.StatusConflict, "call_not_owned")
	if leases.requires != 1 {
		t.Fatalf("ownership checks = %d, want 1", leases.requires)
	}
	if communications.actionCalls != 0 {
		t.Fatalf("modem hangup calls = %d, want 0", communications.actionCalls)
	}
}

func TestCompletedCallActionReplayBypassesEphemeralOwnership(t *testing.T) {
	t.Parallel()

	communications := &fakeCommunications{
		call: store.Call{
			ID:        "call-app-1",
			LineID:    "line-stable",
			Direction: "outgoing",
			Phase:     "ended",
		},
		actionReplay: true,
	}
	leases := &fakeCallLeases{err: calllease.ErrNotOwner}
	api, err := New(&fakeRepository{}, Options{
		Communications:        communications,
		CallLeases:            leases,
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(
		http.MethodPost,
		"/api/v1/calls/call-app-1/hangup",
		bytes.NewBufferString(`{"request_id":"request-hangup-replayed"}`),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusAccepted {
		t.Fatalf("status = %d; body = %s", response.Code, response.Body.String())
	}
	if communications.actionCalls != 0 || leases.requires != 0 || leases.claims != 0 {
		t.Fatalf("durable replay reached ownership or modem path: communications=%+v leases=%+v", communications, leases)
	}
	if communications.replayActionInput.RequestScope != developmentCallLeaseHolderID ||
		communications.replayActionInput.CallID != "call-app-1" ||
		communications.replayActionInput.Action != "hangup" {
		t.Fatalf("replay input = %+v", communications.replayActionInput)
	}
}

func TestCommunicationErrorsHaveStableHTTPMapping(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name       string
		err        error
		wantStatus int
		wantCode   string
	}{
		{
			name:       "SMS still pending",
			err:        &communication.Error{Code: communication.CodeRequestPending, Message: "SMS pending"},
			wantStatus: http.StatusConflict,
			wantCode:   "request_pending",
		},
		{
			name:       "unsupported",
			err:        &communication.Error{Code: communication.CodeNotSupported, Message: "unsupported"},
			wantStatus: http.StatusNotImplemented,
			wantCode:   "not_supported",
		},
		{
			name:       "unavailable",
			err:        &communication.Error{Code: communication.CodeUnavailable, Message: "unavailable"},
			wantStatus: http.StatusServiceUnavailable,
			wantCode:   "communications_unavailable",
		},
		{
			name:       "failed precondition",
			err:        &communication.Error{Code: communication.CodeFailedPrecondition, Message: "call is not active"},
			wantStatus: http.StatusPreconditionFailed,
			wantCode:   "failed_precondition",
		},
		{
			name:       "network rejected",
			err:        &communication.Error{Code: communication.CodeNetworkRejected, Message: "network rejected"},
			wantStatus: http.StatusUnprocessableEntity,
			wantCode:   "network_rejected",
		},
		{
			name:       "permission denied",
			err:        &communication.Error{Code: communication.CodePermissionDenied, Message: "permission denied"},
			wantStatus: http.StatusForbidden,
			wantCode:   "permission_denied",
		},
		{
			name:       "unknown internal",
			err:        errors.New("secret dependency failure"),
			wantStatus: http.StatusInternalServerError,
			wantCode:   "internal_error",
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			communications := &fakeCommunications{startError: test.err}
			api, err := New(&fakeRepository{}, Options{
				Communications:        communications,
				CallLeases:            &fakeCallLeases{},
				disableAuthentication: true,
			})
			if err != nil {
				t.Fatalf("New() error = %v", err)
			}
			request := httptest.NewRequest(
				http.MethodPost,
				"/api/v1/calls",
				bytes.NewBufferString(`{"line_id":"line-1","number":"+818012345678"}`),
			)
			request.Header.Set("Content-Type", "application/json")
			response := httptest.NewRecorder()
			api.writeCommunicationError(response, request, "start call", test.err)
			assertAPIError(t, response, test.wantStatus, test.wantCode)
			if test.wantCode == "internal_error" &&
				bytes.Contains(response.Body.Bytes(), []byte("secret dependency failure")) {
				t.Fatalf("internal dependency error leaked: %s", response.Body.String())
			}
		})
	}
}

func TestNetworkErrorsFromTheAgentKeepTheirHTTPStatus(t *testing.T) {
	api, err := New(&fakeRepository{}, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	for code, want := range map[networkruntime.ErrorCode]struct {
		status int
		code   string
	}{
		networkruntime.CodePermissionDenied:  {http.StatusForbidden, "permission_denied"},
		networkruntime.CodeVerification:      {http.StatusBadGateway, "verification_failed"},
		networkruntime.CodeOperationConflict: {http.StatusConflict, "operation_conflict"},
	} {
		response := httptest.NewRecorder()
		request := httptest.NewRequest(http.MethodPost, "/api/v1/network/selection", nil)
		api.writeNetworkError(response, request, "select network", &networkruntime.Error{Code: code, Message: "agent answer"})
		assertAPIError(t, response, want.status, want.code)
	}
}

func TestCommandRequestIDIsValidatedAtTheHTTPEntry(t *testing.T) {
	for _, test := range []struct {
		name, value string
		accepted    bool
	}{
		{"uuid", "ios-3f2b8c1e-0d4a-4b7e-9c11-5a6d7e8f9a0b", true},
		{"absent", "", true},
		{"space", "request 1", false},
		{"slash", "request/1", false},
		{"unicode", "请求-1", false},
		{"too long", strings.Repeat("a", 129), false},
	} {
		response := httptest.NewRecorder()
		request := httptest.NewRequest(http.MethodPost, "/api/v1/messages", nil)
		_, ok := commandRequestID(response, request, test.value)
		if ok != test.accepted {
			t.Fatalf("%s: accepted = %t, want %t", test.name, ok, test.accepted)
		}
		if !test.accepted {
			assertAPIError(t, response, http.StatusBadRequest, "invalid_argument")
		}
	}
}
