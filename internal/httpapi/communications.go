package httpapi

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/calllease"
	"github.com/human-agent65535/modemdeck/internal/communication"
	"github.com/human-agent65535/modemdeck/internal/store"
)

const (
	callControlRollbackTimeout      = 5 * time.Second
	reservedInternalRequestIDPrefix = "internal_"
)

type sendMessageRequest struct {
	RequestID string `json:"request_id"`
	LineID    string `json:"line_id"`
	To        string `json:"to"`
	Content   string `json:"content"`
}

type markMessageReadRequest struct {
	LineID           string `json:"line_id"`
	Peer             string `json:"peer"`
	ThroughMessageID int64  `json:"through_message_id,omitempty"`
}

type markAllMessagesReadRequest struct {
	LineID string `json:"line_id,omitempty"`
}

type MessageBadgeSyncService interface {
	SyncMessageBadge(context.Context, string) error
}

type messageThreadStateRequest struct {
	Action  string                   `json:"action"`
	Threads []markMessageReadRequest `json:"threads"`
}

type startCallRequest struct {
	RequestID        string `json:"request_id"`
	LineID           string `json:"line_id"`
	Number           string `json:"number"`
	RecordingEnabled *bool  `json:"recording_enabled,omitempty"`
}

type callActionRequest struct {
	RequestID        string `json:"request_id"`
	Digits           string `json:"digits"`
	RecordingEnabled *bool  `json:"recording_enabled,omitempty"`
}

type callsBatchRequest struct {
	Action string   `json:"action"`
	IDs    []string `json:"ids"`
}

type callRecordPath struct {
	ID     string
	Action string
}

func (api *API) messagesCollection(response http.ResponseWriter, request *http.Request) {
	switch request.Method {
	case http.MethodGet:
		api.messages(response, request)
	case http.MethodPost:
		api.sendMessage(response, request)
	default:
		response.Header().Set("Allow", http.MethodGet+", "+http.MethodPost)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only GET and POST are supported", "")
	}
}

func (api *API) sendMessage(response http.ResponseWriter, request *http.Request) {
	if api.communications == nil {
		writeError(response, http.StatusServiceUnavailable, "communications_unavailable", "Live communications are unavailable", "")
		return
	}
	var input sendMessageRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	requestID, ok := commandRequestID(response, request, input.RequestID)
	if !ok {
		return
	}
	lineID := strings.TrimSpace(input.LineID)
	if lineID == "" {
		writeError(response, http.StatusBadRequest, "invalid_argument", "line_id is required", "line_id")
		return
	}
	if !api.requireLineAccess(response, request, lineID) {
		return
	}
	message, err := api.communications.SendMessage(request.Context(), communication.SendMessageInput{
		RequestID: requestID,
		LineID:    lineID,
		Number:    input.To,
		Text:      input.Content,
	})
	if err != nil {
		outcome := messageNotSent
		if errors.Is(err, communication.ErrMessageUnconfirmed) {
			outcome = messageOutcomeUnknown
		}
		api.writeCommandError(response, request, "send message", err, outcome)
		return
	}
	api.logger.Info(
		"message submitted",
		"line_id",
		message.LineID,
		"request_id",
		requestID,
		"state",
		message.State,
	)
	api.publishDurableChange()
	writeJSON(response, http.StatusCreated, messageResponse{
		Message: messageResponseItemFromStore(message),
	})
}

func (api *API) messageRead(response http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodPatch {
		response.Header().Set("Allow", http.MethodPatch)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PATCH is supported", "")
		return
	}
	var input markMessageReadRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	identity := store.MessageThreadIdentity{
		LineID:           strings.TrimSpace(input.LineID),
		Peer:             strings.TrimSpace(input.Peer),
		ThroughMessageID: input.ThroughMessageID,
	}
	if identity.LineID == "" || identity.Peer == "" {
		writeError(
			response,
			http.StatusBadRequest,
			"invalid_argument",
			"line_id and peer are required",
			"line_id",
		)
		return
	}
	if !api.requireLineAccess(response, request, identity.LineID) {
		return
	}
	if err := api.repository.MarkMessageThreadRead(request.Context(), identity); err != nil {
		switch {
		case errors.Is(err, store.ErrMessageThreadNotFound):
			writeError(response, http.StatusNotFound, "message_thread_not_found", "Message thread no longer exists", "")
		default:
			api.writeInternalError(response, request, "mark message thread read", err)
		}
		return
	}
	api.publishDurableChange()
	api.syncMessageBadgeForRequest(request)
	api.writeMessageUnreadSummary(response, request)
}

func (api *API) messageReadAll(response http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodPatch {
		response.Header().Set("Allow", http.MethodPatch)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PATCH is supported", "")
		return
	}
	var input markAllMessagesReadRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	lineID := strings.TrimSpace(input.LineID)
	if lineID != "" && !api.requireLineAccess(response, request, lineID) {
		return
	}
	if err := api.repository.MarkAllMessageThreadsRead(request.Context(), lineID); err != nil {
		api.writeInternalError(response, request, "mark all message threads read", err)
		return
	}
	api.publishDurableChange()
	api.syncMessageBadgeForRequest(request)
	api.writeMessageUnreadSummary(response, request)
}

func (api *API) messageUnreadSummary(response http.ResponseWriter, request *http.Request) {
	api.writeMessageUnreadSummary(response, request)
}

func (api *API) writeMessageUnreadSummary(response http.ResponseWriter, request *http.Request) {
	summary, err := api.repository.MessageUnreadSummary(request.Context())
	if err != nil {
		api.writeInternalError(response, request, "read message unread summary", err)
		return
	}
	response.Header().Set("Cache-Control", "no-store")
	writeJSON(response, http.StatusOK, summary)
}

type unreadSummaryResponse struct {
	Messages    int64 `json:"messages"`
	MissedCalls int64 `json:"missed_calls"`
}

func (api *API) unreadSummary(response http.ResponseWriter, request *http.Request) {
	messages, err := api.repository.MessageUnreadSummary(request.Context())
	if err != nil {
		api.writeInternalError(response, request, "read message unread summary", err)
		return
	}
	missedCalls, err := api.repository.UnreadMissedCallCount(request.Context())
	if err != nil {
		api.writeInternalError(response, request, "count unread missed calls", err)
		return
	}
	response.Header().Set("Cache-Control", "no-store")
	writeJSON(response, http.StatusOK, unreadSummaryResponse{Messages: messages.BadgeCount, MissedCalls: missedCalls})
}

func (api *API) syncMessageBadgeForRequest(request *http.Request) {
	if api.messageBadgeSync == nil {
		return
	}
	principal, ok := auth.PrincipalFromContext(request.Context())
	if !ok || strings.TrimSpace(principal.UserID) == "" {
		return
	}
	if err := api.messageBadgeSync.SyncMessageBadge(request.Context(), principal.UserID); err != nil {
		api.logger.Warn("queue message badge synchronization", "user_id", principal.UserID, "error", err)
	}
}

func (api *API) messageThreadState(response http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodPatch {
		response.Header().Set("Allow", http.MethodPatch)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PATCH is supported", "")
		return
	}
	var input messageThreadStateRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	action := store.MessageThreadAction(strings.TrimSpace(input.Action))
	switch action {
	case store.MessageThreadMarkRead,
		store.MessageThreadMarkUnread,
		store.MessageThreadFavorite,
		store.MessageThreadUnfavorite,
		store.MessageThreadDelete:
	default:
		writeError(response, http.StatusBadRequest, "invalid_argument", "action is invalid", "action")
		return
	}
	if len(input.Threads) == 0 || len(input.Threads) > 100 {
		writeError(response, http.StatusBadRequest, "invalid_argument", "threads must contain between 1 and 100 items", "threads")
		return
	}
	identities := make([]store.MessageThreadIdentity, 0, len(input.Threads))
	for _, thread := range input.Threads {
		identity := store.MessageThreadIdentity{
			LineID:           strings.TrimSpace(thread.LineID),
			Peer:             strings.TrimSpace(thread.Peer),
			ThroughMessageID: thread.ThroughMessageID,
		}
		if identity.LineID == "" || identity.Peer == "" {
			writeError(response, http.StatusBadRequest, "invalid_argument", "line_id and peer are required", "threads")
			return
		}
		if !api.requireLineAccess(response, request, identity.LineID) {
			return
		}
		identities = append(identities, identity)
	}
	if err := api.repository.UpdateMessageThreads(
		request.Context(),
		identities,
		action,
	); err != nil {
		switch {
		case errors.Is(err, store.ErrMessageThreadNotFound):
			writeError(response, http.StatusNotFound, "message_thread_not_found", "A message thread no longer exists", "")
		default:
			api.writeInternalError(response, request, "update message threads", err)
		}
		return
	}
	api.publishDurableChange()
	if action == store.MessageThreadMarkRead ||
		action == store.MessageThreadMarkUnread ||
		action == store.MessageThreadDelete {
		api.syncMessageBadgeForRequest(request)
	}
	api.writeMessageUnreadSummary(response, request)
}

func (api *API) messageThreadsCollection(
	response http.ResponseWriter,
	request *http.Request,
) {
	switch request.Method {
	case http.MethodGet:
		api.messageThreads(response, request)
	case http.MethodDelete:
		api.deleteMessageThread(response, request)
	default:
		response.Header().Set("Allow", http.MethodGet+", "+http.MethodDelete)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only GET and DELETE are supported", "")
	}
}

func (api *API) deleteMessageThread(response http.ResponseWriter, request *http.Request) {
	var input markMessageReadRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	identity := store.MessageThreadIdentity{
		LineID: strings.TrimSpace(input.LineID),
		Peer:   strings.TrimSpace(input.Peer),
	}
	if identity.LineID == "" || identity.Peer == "" {
		writeError(
			response,
			http.StatusBadRequest,
			"invalid_argument",
			"line_id and peer are required",
			"line_id",
		)
		return
	}
	if !api.requireLineAccess(response, request, identity.LineID) {
		return
	}
	if err := api.repository.DeleteMessageThread(request.Context(), identity); err != nil {
		switch {
		case errors.Is(err, store.ErrMessageThreadNotFound):
			writeError(response, http.StatusNotFound, "message_thread_not_found", "Message thread no longer exists", "")
		default:
			api.writeInternalError(response, request, "delete message thread", err)
		}
		return
	}
	api.publishDurableChange()
	api.syncMessageBadgeForRequest(request)
	api.writeMessageUnreadSummary(response, request)
}

func (api *API) callsCollection(response http.ResponseWriter, request *http.Request) {
	switch request.Method {
	case http.MethodGet:
		api.calls(response, request)
	case http.MethodPost:
		api.startCall(response, request)
	default:
		response.Header().Set("Allow", http.MethodGet+", "+http.MethodPost)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only GET and POST are supported", "")
	}
}

func (api *API) missedCallsRead(response http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodPatch {
		response.Header().Set("Allow", http.MethodPatch)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PATCH is supported", "")
		return
	}
	if err := api.repository.MarkMissedCallsRead(request.Context()); err != nil {
		api.writeInternalError(response, request, "mark missed calls read", err)
		return
	}
	api.publishDurableChange()
	response.Header().Set("Cache-Control", "no-store")
	response.WriteHeader(http.StatusNoContent)
}

func (api *API) callsBatch(response http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodPatch {
		response.Header().Set("Allow", http.MethodPatch)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PATCH is supported", "")
		return
	}
	var input callsBatchRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	action := strings.TrimSpace(input.Action)
	if action != "read" &&
		action != "unread" &&
		action != "favorite" &&
		action != "unfavorite" &&
		action != "delete" {
		writeError(response, http.StatusBadRequest, "invalid_argument", "action is invalid", "action")
		return
	}
	if len(input.IDs) == 0 || len(input.IDs) > 100 {
		writeError(response, http.StatusBadRequest, "invalid_argument", "ids must contain between 1 and 100 items", "ids")
		return
	}
	ids := make([]string, 0, len(input.IDs))
	seen := make(map[string]struct{}, len(input.IDs))
	for _, value := range input.IDs {
		id := strings.TrimSpace(value)
		if !validRecordingPathID(id) {
			writeError(response, http.StatusBadRequest, "invalid_argument", "ids contains an invalid call ID", "ids")
			return
		}
		if _, duplicate := seen[id]; duplicate {
			continue
		}
		seen[id] = struct{}{}
		ids = append(ids, id)
	}
	for _, id := range ids {
		if !api.requireCallAccess(response, request, id) {
			return
		}
	}
	switch action {
	case "read":
		if err := api.repository.MarkMissedCallsReadByIDs(request.Context(), ids); err != nil {
			api.writeInternalError(response, request, "mark missed calls read", err)
			return
		}
		api.publishDurableChange()
	case "unread":
		if err := api.repository.MarkMissedCallsUnreadByIDs(request.Context(), ids); err != nil {
			api.writeInternalError(response, request, "mark missed calls unread", err)
			return
		}
		api.publishDurableChange()
	case "favorite", "unfavorite":
		if err := api.repository.SetCallFavoritesByIDs(
			request.Context(),
			ids,
			action == "favorite",
		); err != nil {
			if errors.Is(err, store.ErrCallNotFound) {
				writeError(response, http.StatusNotFound, "call_not_found", "A call no longer exists", "")
				return
			}
			api.writeInternalError(response, request, "update call favorite state", err)
			return
		}
		api.publishDurableChange()
	case "delete":
		if api.recordings == nil {
			writeError(response, http.StatusServiceUnavailable, "recording_unavailable", "Call history deletion is unavailable", "")
			return
		}
		for _, id := range ids {
			if err := api.recordings.DeleteCall(request.Context(), id); err != nil {
				api.writeRecordingError(response, request, "delete call history", err, nil)
				return
			}
		}
		api.publishDurableChange()
	}
	response.Header().Set("Cache-Control", "no-store")
	response.WriteHeader(http.StatusNoContent)
}

func (api *API) callRecordResource(
	response http.ResponseWriter,
	request *http.Request,
	resource callRecordPath,
) {
	if !api.requireCallAccess(response, request, resource.ID) {
		return
	}
	switch resource.Action {
	case "":
		if request.Method != http.MethodDelete {
			response.Header().Set("Allow", http.MethodDelete)
			writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only DELETE is supported", "")
			return
		}
		if api.recordings == nil {
			writeError(response, http.StatusServiceUnavailable, "recording_unavailable", "Call history deletion is unavailable", "")
			return
		}
		if err := api.recordings.DeleteCall(request.Context(), resource.ID); err != nil {
			api.writeRecordingError(response, request, "delete call history", err, nil)
			return
		}
		api.publishDurableChange()
	case "read":
		if request.Method != http.MethodPatch {
			response.Header().Set("Allow", http.MethodPatch)
			writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PATCH is supported", "")
			return
		}
		if err := api.repository.MarkMissedCallsReadByIDs(
			request.Context(),
			[]string{resource.ID},
		); err != nil {
			api.writeInternalError(response, request, "mark missed call read", err)
			return
		}
		api.publishDurableChange()
	case "unread":
		if request.Method != http.MethodPatch {
			response.Header().Set("Allow", http.MethodPatch)
			writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PATCH is supported", "")
			return
		}
		if err := api.repository.MarkMissedCallsUnreadByIDs(
			request.Context(),
			[]string{resource.ID},
		); err != nil {
			api.writeInternalError(response, request, "mark missed call unread", err)
			return
		}
		api.publishDurableChange()
	default:
		writeError(response, http.StatusNotFound, "not_found", "API endpoint was not found", "")
		return
	}
	response.Header().Set("Cache-Control", "no-store")
	response.WriteHeader(http.StatusNoContent)
}

func callRecordResource(path string) (callRecordPath, bool) {
	const prefix = "/api/v1/calls/"
	if !strings.HasPrefix(path, prefix) {
		return callRecordPath{}, false
	}
	parts := strings.Split(strings.TrimPrefix(path, prefix), "/")
	if !validRecordingPathID(parts[0]) {
		return callRecordPath{}, false
	}
	switch {
	case len(parts) == 1:
		return callRecordPath{ID: parts[0]}, true
	case len(parts) == 2 && (parts[1] == "read" || parts[1] == "unread"):
		return callRecordPath{ID: parts[0], Action: parts[1]}, true
	default:
		return callRecordPath{}, false
	}
}

func (api *API) startCall(response http.ResponseWriter, request *http.Request) {
	writeError(response, http.StatusConflict, "outgoing_media_required", "Prepare outgoing media before committing the call", "")
}

// commitPreparedCall is the typed dispatch path for a validated media preparation.
func (api *API) commitPreparedCall(response http.ResponseWriter, request *http.Request, preparation *outgoingPreparation) {
	input := preparation.input
	holderID := preparation.owner.HolderID
	requestID := input.RequestID
	if api.recordings != nil && (preparation.recordingChoice != nil || *input.RecordingEnabled) {
		preparedRequestID, err := api.recordings.PrepareOutgoing(request.Context(), requestID, *input.RecordingEnabled)
		if err != nil {
			api.writeRecordingError(response, request, "prepare outgoing call recording", err, nil)
			return
		}
		requestID = preparedRequestID
	}
	startInput := communication.StartCallInput{
		RequestID:    requestID,
		RequestScope: holderID,
		LineID:       input.LineID,
		Number:       input.Number,
		ReadyToDial: func() bool {
			leases, ok := api.preparationLease()
			return ok && preparation.session != nil && preparation.session.TransportReady() && !preparation.cancelRequested.Load() && leases.RequireOutgoing(preparation.id, holderID) == nil
		},
	}
	_, replayed, err := api.communications.ReplayStartCall(
		request.Context(),
		startInput,
	)
	if err != nil {
		api.writeCommunicationError(response, request, "replay start call", err)
		return
	}
	if replayed {
		// A different preparation cannot inherit an already dispatched request.
		// Retries for this preparation are handled before entering this path.
		api.callLeases.ReleaseOutgoing(preparation.id, holderID)
		writeError(response, http.StatusConflict, "call_request_conflict", "Call request was already dispatched; use its original preparation", "request_id")
		return
	}

	reservationActive := true
	releaseReservation := func() {
		if !reservationActive {
			return
		}
		reservationActive = false
		released, releaseErr := api.callLeases.ReleaseOutgoing(
			preparation.id,
			holderID,
		)
		if releaseErr != nil {
			api.logger.Warn(
				"outgoing call reservation could not be released",
				"component", "calls",
				"request_id", requestID,
				"line_id", strings.TrimSpace(input.LineID),
				"error", releaseErr,
			)
		}
		if released {
			api.publishLiveState()
		}
	}
	defer releaseReservation()
	api.publishLiveState()

	call, err := api.communications.StartCall(request.Context(), startInput)
	if err != nil {
		api.logger.Warn("outgoing call dispatch failed", "component", "calls", "preparation_id", preparation.id, "request_id", requestID, "failure_code", communicationErrorClass(err), "elapsed_ms", time.Since(preparation.created).Milliseconds())
		if errors.Is(err, communication.ErrCallOutcomeIndeterminate) {
			if resolutionErr := api.callLeases.AwaitOutgoingResolution(
				preparation.id,
				holderID,
			); resolutionErr == nil {
				reservationActive = false
				api.publishLiveState()
			} else {
				api.logger.Warn(
					"indeterminate outgoing call ownership could not be retained",
					"component", "calls",
					"request_id", requestID,
					"line_id", strings.TrimSpace(input.LineID),
					"error", resolutionErr,
				)
			}
		}
		releaseReservation()
		api.writeCommunicationError(response, request, "start call", err)
		return
	}
	if _, err := api.callLeases.ActivateOutgoing(
		request.Context(),
		preparation.id,
		call.ID,
		holderID,
	); err != nil {
		rollbackContext, cancel := context.WithTimeout(
			context.WithoutCancel(request.Context()),
			callControlRollbackTimeout,
		)
		releaseErr := api.communications.EndCall(
			rollbackContext,
			call.ID,
		)
		cancel()
		if releaseErr != nil {
			api.logger.Error(
				"outgoing call ownership failed and the created call could not be released",
				"component", "calls",
				"call_id", call.ID,
				"error", errors.Join(err, releaseErr),
			)
		}
		releaseReservation()
		api.writeCallLeaseError(response, request, "claim outgoing call owner", err)
		return
	}
	reservationActive = false
	preparation.call = call
	api.logger.Info("outgoing media call binding", "component", "calls", "preparation_id", preparation.id, "request_id", requestID, "call_id", call.ID, "elapsed_ms", time.Since(preparation.created).Milliseconds())
	if err := api.bindOutgoingMedia(request.Context(), preparation); err != nil {
		api.closeOutgoingMedia(preparation, err)
	}
	preparation.setStateLocked(preparationCommitted)

	if err := api.repository.MarkMissedCallsReadByIDs(
		context.WithoutCancel(request.Context()),
		[]string{call.ID},
	); err != nil {
		api.logger.Warn("missed calls from the dialled number stay unread", "component", "calls", "call_id", call.ID, "error", err)
	}
	api.publishDurableChange()
	api.publishLiveState()
	writeJSON(response, http.StatusCreated, callSessionEnvelope{Call: callSession(call, calllease.ControlOwned)})
}

func (api *API) activeCalls(response http.ResponseWriter, request *http.Request) {
	if api.communications == nil {
		writeError(response, http.StatusServiceUnavailable, "communications_unavailable", "Live communications are unavailable", "")
		return
	}
	if api.callLeases == nil {
		writeError(response, http.StatusServiceUnavailable, "call_lease_unavailable", "Browser call ownership is unavailable", "")
		return
	}
	snapshot, err := api.currentActiveCallSnapshot(request)
	if err != nil {
		var snapshotErr *activeCallSnapshotError
		if errors.As(err, &snapshotErr) && snapshotErr.communication {
			api.writeCommunicationError(response, request, snapshotErr.operation, snapshotErr.err)
		} else if errors.As(err, &snapshotErr) {
			api.writeCallLeaseError(response, request, snapshotErr.operation, snapshotErr.err)
		} else {
			api.writeInternalError(response, request, "project active calls", err)
		}
		return
	}
	writeJSON(response, http.StatusOK, snapshot)
}

type activeCallSnapshotError struct {
	operation     string
	communication bool
	err           error
}

func (e *activeCallSnapshotError) Error() string { return e.operation + ": " + e.err.Error() }
func (e *activeCallSnapshotError) Unwrap() error { return e.err }

func (api *API) currentActiveCallSnapshot(
	request *http.Request,
) (activeCallsResponse, error) {
	calls, err := api.communications.ActiveCalls(request.Context())
	if err != nil {
		return activeCallsResponse{}, &activeCallSnapshotError{
			operation:     "list active calls",
			communication: true,
			err:           err,
		}
	}
	return api.projectActiveCallSnapshot(request, calls)
}

func (api *API) projectActiveCallSnapshot(
	request *http.Request,
	calls []store.Call,
) (activeCallsResponse, error) {
	owner, err := api.callLeaseOwner(request.Context())
	if err != nil {
		return activeCallsResponse{}, &activeCallSnapshotError{
			operation: "validate browser call owner",
			err:       err,
		}
	}
	projection, err := api.callLeases.ProjectActive(offeredCalls(calls), owner.HolderID)
	if err != nil {
		return activeCallsResponse{}, &activeCallSnapshotError{
			operation: "project active browser calls",
			err:       err,
		}
	}
	sessions := make([]callSessionResponse, 0, len(projection.Calls))
	for _, projected := range projection.Calls {
		if !canAccessLine(request.Context(), projected.Call.LineID) {
			continue
		}
		sessions = append(
			sessions,
			callSession(projected.Call, projected.ControlState),
		)
	}
	reservationResponses := make(
		[]outgoingCallReservationResponse,
		0,
		len(projection.Reservations),
	)
	for _, reservation := range projection.Reservations {
		if !canAccessLine(request.Context(), reservation.LineID) {
			continue
		}
		reservationResponses = append(
			reservationResponses,
			outgoingCallReservationResponse{
				RequestID:    reservation.ID,
				LineID:       reservation.LineID,
				ControlState: string(reservation.ControlState),
				CreatedAt:    reservation.CreatedAt.UTC().Format(time.RFC3339Nano),
			},
		)
	}
	return activeCallsResponse{
		Calls:        sessions,
		Reservations: reservationResponses,
	}, nil
}

func (api *API) callAction(response http.ResponseWriter, request *http.Request, callID, action string) {
	if request.Method != http.MethodPost {
		response.Header().Set("Allow", http.MethodPost)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only POST is supported", "")
		return
	}
	if api.communications == nil {
		writeError(response, http.StatusServiceUnavailable, "communications_unavailable", "Live communications are unavailable", "")
		return
	}
	if api.callLeases == nil {
		writeError(response, http.StatusServiceUnavailable, "call_lease_unavailable", "Browser call ownership is unavailable", "")
		return
	}
	if !api.requireCallAccess(response, request, callID) {
		return
	}
	api.phoneFollowsCall(request, callID)
	var input callActionRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	owner, err := api.callLeaseOwner(request.Context())
	if err != nil {
		api.writeCallLeaseError(response, request, "validate browser call owner", err)
		return
	}
	holderID := owner.HolderID
	requestID, ok := commandRequestID(response, request, input.RequestID)
	if !ok {
		return
	}
	actionInput := communication.CallActionInput{
		RequestID:    requestID,
		RequestScope: holderID,
		CallID:       callID,
		Action:       action,
		Digits:       input.Digits,
	}
	_, replayed, err := api.communications.ReplayCallAction(
		request.Context(),
		actionInput,
	)
	if err != nil {
		api.writeCommunicationError(response, request, "replay call control", err)
		return
	}
	if replayed {
		response.Header().Set("Cache-Control", "no-store")
		writeJSON(response, http.StatusAccepted, map[string]string{
			"request_id": requestID,
			"call_id":    callID,
		})
		return
	}
	var leaseErr error
	switch action {
	case "answer":
		_, leaseErr = api.callLeases.ClaimFor(request.Context(), callID, owner)
	case "reject":
		leaseErr = api.callLeases.Reject(request.Context(), callID, holderID)
	default:
		leaseErr = api.callLeases.Require(request.Context(), callID, holderID)
	}
	if leaseErr != nil {
		api.writeCallLeaseError(response, request, "authorize call control", leaseErr)
		return
	}
	if action == "answer" || action == "reject" {
		// Every other client stops ringing now, before the modem has acted.
		api.publishLiveState()
	}
	releaseClaim := func() {
		if action != "answer" {
			return
		}
		released, releaseErr := api.callLeases.ReleaseClaim(context.WithoutCancel(request.Context()), callID, holderID)
		if releaseErr != nil {
			api.logger.Warn("release claim after failed answer", "component", "calls", "call_id", callID, "error", releaseErr)
		}
		if released {
			api.publishLiveState()
		}
	}
	if action == "answer" && api.recordings != nil {
		recordingEnabled := false
		if input.RecordingEnabled != nil {
			recordingEnabled = *input.RecordingEnabled
		} else {
			settings, settingsErr := api.recordings.Settings(request.Context())
			if settingsErr != nil {
				releaseClaim()
				api.writeRecordingError(response, request, "load incoming call recording default", settingsErr, nil)
				return
			}
			recordingEnabled = settings.DefaultEnabled
		}
		state, recordingErr := api.recordings.SetEnabled(
			request.Context(),
			callID,
			recordingEnabled,
		)
		if recordingErr != nil {
			releaseClaim()
			api.writeRecordingError(response, request, "prepare incoming call recording", recordingErr, &state)
			return
		}
		api.publishDurableChange()
	} else if action == "answer" && input.RecordingEnabled != nil {
		releaseClaim()
		writeError(response, http.StatusServiceUnavailable, "recording_unavailable", "Call recording is unavailable", "")
		return
	}
	_, err = api.communications.CallAction(request.Context(), actionInput)
	if err != nil {
		if !errors.Is(err, communication.ErrCallOutcomeIndeterminate) {
			releaseClaim()
		}
		api.writeCommunicationError(response, request, "control call", err)
		return
	}
	api.logger.Info(
		"call control accepted",
		"call_id",
		callID,
		"action",
		action,
		"request_id",
		requestID,
	)
	writeJSON(response, http.StatusAccepted, map[string]string{
		"request_id": requestID,
		"call_id":    callID,
	})
}

func callActionResource(path string) (id string, action string, ok bool) {
	const prefix = "/api/v1/calls/"
	if !strings.HasPrefix(path, prefix) {
		return "", "", false
	}
	parts := strings.Split(strings.TrimPrefix(path, prefix), "/")
	if len(parts) != 2 || strings.TrimSpace(parts[0]) == "" || len(parts[0]) > maxIdentifierLength {
		return "", "", false
	}
	switch parts[1] {
	case "answer", "reject", "hangup", "dtmf":
		return parts[0], parts[1], true
	default:
		return "", "", false
	}
}

func commandRequestID(response http.ResponseWriter, request *http.Request, bodyValue string) (string, bool) {
	headerValue := strings.TrimSpace(request.Header.Get("Idempotency-Key"))
	bodyValue = strings.TrimSpace(bodyValue)
	if headerValue != "" && bodyValue != "" && headerValue != bodyValue {
		writeError(response, http.StatusBadRequest, "invalid_argument", "request_id and Idempotency-Key must match", "request_id")
		return "", false
	}
	value := bodyValue
	if headerValue != "" {
		value = headerValue
	}
	if value != "" {
		if err := communication.ValidateRequestID(value); err != nil {
			writeError(
				response,
				http.StatusBadRequest,
				"invalid_argument",
				"request_id must be 1 to 128 letters, digits, hyphens or underscores",
				"request_id",
			)
			return "", false
		}
	}
	if strings.HasPrefix(value, reservedInternalRequestIDPrefix) {
		writeError(
			response,
			http.StatusUnprocessableEntity,
			"invalid_argument",
			"request_id uses a reserved namespace",
			"request_id",
		)
		return "", false
	}
	return value, true
}

// offeredCalls drops the incoming calls do-not-disturb is holding back, so no
// client rings, shows, or can answer one. They reach clients only as history.
func offeredCalls(calls []store.Call) []store.Call {
	offered := make([]store.Call, 0, len(calls))
	for _, call := range calls {
		if !call.ScreenedWhileRinging() {
			offered = append(offered, call)
		}
	}
	return offered
}

func callSession(
	call store.Call,
	controlState calllease.ControlState,
) callSessionResponse {
	failure := call.FailureCode
	if failure == "" && call.Phase == "failed" {
		failure = call.EndReason
	}
	return callSessionResponse{
		ID:             call.ID,
		LineID:         call.LineID,
		Direction:      call.Direction,
		RemoteNumber:   call.RemoteNumber,
		DisplayName:    call.ContactName,
		Phase:          call.Phase,
		CreatedAt:      call.CreatedAt,
		ActiveAt:       call.ActiveAt,
		EndedAt:        call.EndedAt,
		FailureReason:  failure,
		Bearer:         call.Bearer,
		MediaAvailable: call.MediaAvailable,
		ControlState:   string(controlState),
	}
}

// communicationErrorResponses is the one mapping from a communication error to
// its HTTP status and public error code. The code is also the logged class.
var communicationErrorResponses = []struct {
	err    error
	status int
	code   string
}{
	{communication.ErrInvalidArgument, http.StatusBadRequest, "invalid_argument"},
	{communication.ErrNotFound, http.StatusNotFound, "not_found"},
	{communication.ErrConflict, http.StatusConflict, "conflict"},
	{communication.ErrRequestPending, http.StatusConflict, string(communication.CodeRequestPending)},
	{communication.ErrRequestIndeterminate, http.StatusConflict, string(communication.CodeRequestIndeterminate)},
	{communication.ErrRequestFailed, http.StatusConflict, string(communication.CodeRequestFailed)},
	{communication.ErrNotSupported, http.StatusNotImplemented, "not_supported"},
	{communication.ErrFailedPrecondition, http.StatusPreconditionFailed, "failed_precondition"},
	{communication.ErrPermissionDenied, http.StatusForbidden, "permission_denied"},
	{communication.ErrNetworkRejected, http.StatusUnprocessableEntity, "network_rejected"},
	{communication.ErrUnavailable, http.StatusServiceUnavailable, "communications_unavailable"},
	{communication.ErrVerification, http.StatusBadGateway, "verification_failed"},
}

func (api *API) writeCommunicationError(
	response http.ResponseWriter,
	request *http.Request,
	operation string,
	err error,
) {
	api.writeCommandError(response, request, operation, err, "")
}

func (api *API) writeCommandError(
	response http.ResponseWriter,
	request *http.Request,
	operation string,
	err error,
	outcome messageOutcome,
) {
	api.logger.Warn(
		operation,
		"method",
		request.Method,
		"path",
		request.URL.Path,
		"error_class",
		communicationErrorClass(err),
		"error",
		err,
	)
	for _, known := range communicationErrorResponses {
		if errors.Is(err, known.err) {
			writeJSON(response, known.status, errorResponse{Code: known.code, Message: err.Error(), Outcome: outcome})
			return
		}
	}
	api.writeInternalCommandError(response, request, operation, err, outcome)
}

// communicationErrorClass is the public error code the client receives for err.
func communicationErrorClass(err error) string {
	for _, known := range communicationErrorResponses {
		if errors.Is(err, known.err) {
			return known.code
		}
	}
	return "internal_error"
}
