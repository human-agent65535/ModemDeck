package httpapi

import (
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/human-agent65535/modemdeck/internal/recording"
	"github.com/human-agent65535/modemdeck/internal/store"
	"github.com/human-agent65535/modemdeck/internal/timeutil"
)

type recordingSettingsRequest struct {
	DefaultEnabled *bool `json:"default_enabled"`
	Revision       int64 `json:"revision"`
}

type recordingToggleRequest struct {
	Enabled *bool `json:"enabled"`
}

type recordingsBatchRequest struct {
	Action     string `json:"action"`
	Recordings []struct {
		CallID string `json:"call_id"`
		ID     string `json:"id"`
	} `json:"recordings"`
}

type recordingSettingsResponse struct {
	Settings store.RecordingSettings `json:"settings"`
}

type recordingStateResponse struct {
	State store.CallRecordingState `json:"state"`
}

type recordingListResponse struct {
	State    store.CallRecordingState `json:"state"`
	Segments []store.RecordingSegment `json:"segments"`
}

type recordingEntriesResponse struct {
	Recordings []recordingEntryResponse `json:"recordings"`
	Meta       responseMeta             `json:"meta"`
}

// recordingMutationErrorResponse is an error answer like every other one; the
// recording state of the call is an extra field.
type recordingMutationErrorResponse struct {
	errorResponse
	State store.CallRecordingState `json:"state"`
}

type recordingResourceKind uint8

const (
	recordingResourceToggle recordingResourceKind = iota + 1
	recordingResourceList
	recordingResourceDelete
	recordingResourceDownload
)

type recordingResourcePath struct {
	Kind      recordingResourceKind
	CallID    string
	SegmentID string
}

func (api *API) recordingSettings(response http.ResponseWriter, request *http.Request) {
	if api.recordings == nil {
		writeError(response, http.StatusServiceUnavailable, "recording_unavailable", "Call recording is unavailable", "")
		return
	}
	switch request.Method {
	case http.MethodGet:
		settings, err := api.recordings.Settings(request.Context())
		if err != nil {
			api.writeRecordingError(response, request, "load recording settings", err, nil)
			return
		}
		writeJSON(response, http.StatusOK, recordingSettingsResponse{Settings: settings})
	case http.MethodPut:
		var input recordingSettingsRequest
		if !decodeJSONBody(response, request, &input) {
			return
		}
		if input.DefaultEnabled == nil || input.Revision <= 0 {
			writeError(response, http.StatusBadRequest, "invalid_argument", "default_enabled and a positive revision are required", "")
			return
		}
		settings, err := api.recordings.UpdateSettings(
			request.Context(),
			*input.DefaultEnabled,
			input.Revision,
		)
		if err != nil {
			api.writeRecordingError(response, request, "update recording settings", err, nil)
			return
		}
		api.publishDurableChange()
		api.logger.Info("recording defaults updated", "enabled", settings.DefaultEnabled)
		writeJSON(response, http.StatusOK, recordingSettingsResponse{Settings: settings})
	default:
		response.Header().Set("Allow", http.MethodGet+", "+http.MethodPut)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only GET and PUT are supported", "")
	}
}

func (api *API) recordingEntries(response http.ResponseWriter, request *http.Request) {
	limit, ok := requestLimit(response, request)
	if !ok {
		return
	}
	search, ok := requestSearch(response, request)
	if !ok {
		return
	}
	var after store.RecordingCursor
	hasCursor, ok := decodePageCursor(
		response,
		request,
		"recordings",
		search,
		&after,
	)
	if !ok {
		return
	}
	if hasCursor &&
		(strings.TrimSpace(after.RecordedAt) == "" ||
			strings.TrimSpace(after.CallID) == "" ||
			after.SegmentIndex <= 0 ||
			strings.TrimSpace(after.ID) == "") {
		writeInvalidPageCursor(response)
		return
	}
	query := store.RecordingQuery{
		Search:    search,
		Limit:     limit,
		Lookahead: true,
	}
	if hasCursor {
		query.After = &after
	}
	if _, notModified := api.prepareConditionalCollectionRead(response, request); notModified {
		return
	}
	entries, err := api.repository.RecordingEntries(
		request.Context(),
		query,
	)
	if err != nil {
		api.writeInternalError(response, request, "list recordings", err)
		return
	}
	entries, hasMore := pageItems(entries, limit)
	meta := responseMeta{Limit: limit, HasMore: hasMore}
	if hasMore {
		last := entries[len(entries)-1]
		meta.NextCursor, err = encodePageCursor(
			"recordings",
			search,
			store.RecordingCursor{
				RecordedAt:   last.Segment.SortRecordedAt,
				CallID:       last.Segment.CallID,
				SegmentIndex: last.Segment.SegmentIndex,
				ID:           last.Segment.ID,
			},
		)
		if err != nil {
			api.writeInternalError(response, request, "encode recordings cursor", err)
			return
		}
	}
	writeJSON(response, http.StatusOK, recordingEntriesResponse{
		Recordings: recordingEntryResponses(entries),
		Meta:       meta,
	})
}

func (api *API) recordingsBatch(response http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodPatch {
		response.Header().Set("Allow", http.MethodPatch)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PATCH is supported", "")
		return
	}
	var input recordingsBatchRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	action := strings.TrimSpace(input.Action)
	if action != "favorite" && action != "unfavorite" && action != "delete" {
		writeError(response, http.StatusBadRequest, "invalid_argument", "action is invalid", "action")
		return
	}
	if len(input.Recordings) == 0 || len(input.Recordings) > 100 {
		writeError(response, http.StatusBadRequest, "invalid_argument", "recordings must contain between 1 and 100 items", "recordings")
		return
	}
	seen := make(map[string]struct{}, len(input.Recordings))
	recordings := make([]store.RecordingIdentity, 0, len(input.Recordings))
	for _, item := range input.Recordings {
		callID := strings.TrimSpace(item.CallID)
		id := strings.TrimSpace(item.ID)
		if !validRecordingPathID(callID) || !validRecordingPathID(id) {
			writeError(response, http.StatusBadRequest, "invalid_argument", "recordings contains an invalid ID", "recordings")
			return
		}
		key := callID + "\x00" + id
		if _, duplicate := seen[key]; duplicate {
			continue
		}
		seen[key] = struct{}{}
		recordings = append(recordings, store.RecordingIdentity{CallID: callID, ID: id})
	}
	for _, recording := range recordings {
		if !api.requireCallAccess(response, request, recording.CallID) {
			return
		}
	}
	switch action {
	case "favorite", "unfavorite":
		if err := api.repository.SetRecordingFavorites(
			request.Context(),
			recordings,
			action == "favorite",
		); err != nil {
			switch {
			case errors.Is(err, store.ErrRecordingNotFound):
				writeError(response, http.StatusNotFound, "recording_not_found", "A recording no longer exists", "")
			case errors.Is(err, store.ErrRecordingValidation):
				writeError(response, http.StatusBadRequest, "invalid_argument", "recordings is invalid", "recordings")
			default:
				api.writeInternalError(response, request, "update recording favorite state", err)
			}
			return
		}
	case "delete":
		if api.recordings == nil {
			writeError(response, http.StatusServiceUnavailable, "recording_unavailable", "Call recording is unavailable", "")
			return
		}
		for _, recording := range recordings {
			if err := api.recordings.DeleteRecording(
				request.Context(),
				recording.CallID,
				recording.ID,
			); err != nil {
				api.writeRecordingError(response, request, "delete call recording", err, nil)
				return
			}
		}
	}
	api.publishDurableChange()
	response.Header().Set("Cache-Control", "no-store")
	response.WriteHeader(http.StatusNoContent)
}

func (api *API) recordingResource(
	response http.ResponseWriter,
	request *http.Request,
	resource recordingResourcePath,
) {
	if api.recordings == nil {
		writeError(response, http.StatusServiceUnavailable, "recording_unavailable", "Call recording is unavailable", "")
		return
	}
	if !api.requireCallAccess(response, request, resource.CallID) {
		return
	}
	switch resource.Kind {
	case recordingResourceToggle:
		api.toggleRecording(response, request, resource.CallID)
	case recordingResourceList:
		api.callRecordings(response, request, resource.CallID)
	case recordingResourceDelete:
		api.deleteRecording(response, request, resource.CallID, resource.SegmentID)
	case recordingResourceDownload:
		api.downloadRecording(response, request, resource.CallID, resource.SegmentID)
	default:
		writeError(response, http.StatusNotFound, "not_found", "API endpoint was not found", "")
	}
}

func (api *API) toggleRecording(response http.ResponseWriter, request *http.Request, callID string) {
	if request.Method != http.MethodPut {
		response.Header().Set("Allow", http.MethodPut)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PUT is supported", "")
		return
	}
	var input recordingToggleRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	if input.Enabled == nil {
		writeError(response, http.StatusBadRequest, "invalid_argument", "enabled is required", "enabled")
		return
	}
	if api.callLeases == nil {
		writeError(response, http.StatusServiceUnavailable, "call_lease_unavailable", "Browser call ownership is unavailable", "")
		return
	}
	holderID, err := api.callLeaseHolder(request.Context())
	if err != nil {
		api.writeCallLeaseError(response, request, "validate browser call owner", err)
		return
	}
	if err := api.callLeases.Require(
		request.Context(),
		callID,
		holderID,
	); err != nil {
		api.writeCallLeaseError(response, request, "authorize call recording", err)
		return
	}
	state, err := api.recordings.SetEnabled(request.Context(), callID, *input.Enabled)
	if err != nil {
		api.writeRecordingError(response, request, "toggle call recording", err, &state)
		return
	}
	api.publishDurableChange()
	api.logger.Info(
		"call recording updated",
		"call_id",
		callID,
		"enabled",
		state.Enabled,
		"status",
		state.Status,
	)
	writeJSON(response, http.StatusOK, recordingStateResponse{State: state})
}

func (api *API) callRecordings(response http.ResponseWriter, request *http.Request, callID string) {
	if request.Method != http.MethodGet {
		response.Header().Set("Allow", http.MethodGet)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only GET is supported", "")
		return
	}
	result, err := api.recordings.CallRecordings(request.Context(), callID)
	if err != nil {
		api.writeRecordingError(response, request, "list call recordings", err, nil)
		return
	}
	writeJSON(response, http.StatusOK, recordingListResponse{
		State:    result.State,
		Segments: result.Segments,
	})
}

func (api *API) deleteRecording(
	response http.ResponseWriter,
	request *http.Request,
	callID, segmentID string,
) {
	if request.Method != http.MethodDelete {
		response.Header().Set("Allow", http.MethodDelete)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only DELETE is supported", "")
		return
	}
	if err := api.recordings.DeleteRecording(
		request.Context(),
		callID,
		segmentID,
	); err != nil {
		api.writeRecordingError(response, request, "delete call recording", err, nil)
		return
	}
	api.publishDurableChange()
	response.Header().Set("Cache-Control", "no-store")
	response.WriteHeader(http.StatusNoContent)
}

func (api *API) downloadRecording(
	response http.ResponseWriter,
	request *http.Request,
	callID, segmentID string,
) {
	if request.Method != http.MethodGet {
		response.Header().Set("Allow", http.MethodGet)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only GET is supported", "")
		return
	}
	download, err := api.recordings.Download(request.Context(), callID, segmentID)
	if err != nil {
		api.writeRecordingError(response, request, "download call recording", err, nil)
		return
	}
	defer download.File.Close()
	// ServeContent sends no Last-Modified for the zero time.
	modified := time.Time{}
	if download.Segment.EndedAt != nil {
		if parsed, ok := timeutil.ParseDatabaseTime(*download.Segment.EndedAt); ok {
			modified = parsed
		} else {
			api.logger.Warn(
				"recording end time could not be read; Last-Modified is omitted",
				"component", "recording",
				"segment_id", download.Segment.ID,
				"value", *download.Segment.EndedAt,
			)
		}
	}
	response.Header().Set("Content-Type", "audio/ogg")
	response.Header().Set("Content-Disposition", `attachment; filename="`+download.Segment.ID+`.ogg"`)
	response.Header().Set("Cache-Control", "private, no-store")
	// A long recording takes longer over a slow network than an ordinary response may.
	_ = http.NewResponseController(response).SetWriteDeadline(time.Time{})
	http.ServeContent(response, request, download.Segment.ID+".ogg", modified, download.File)
}

func parseRecordingResource(path string) (recordingResourcePath, bool) {
	const prefix = "/api/v1/calls/"
	if !strings.HasPrefix(path, prefix) {
		return recordingResourcePath{}, false
	}
	parts := strings.Split(strings.TrimPrefix(path, prefix), "/")
	switch {
	case len(parts) == 2 && validRecordingPathID(parts[0]) && parts[1] == "recording":
		return recordingResourcePath{Kind: recordingResourceToggle, CallID: parts[0]}, true
	case len(parts) == 2 && validRecordingPathID(parts[0]) && parts[1] == "recordings":
		return recordingResourcePath{Kind: recordingResourceList, CallID: parts[0]}, true
	case len(parts) == 3 &&
		validRecordingPathID(parts[0]) &&
		parts[1] == "recordings" &&
		validRecordingPathID(parts[2]):
		return recordingResourcePath{
			Kind:      recordingResourceDelete,
			CallID:    parts[0],
			SegmentID: parts[2],
		}, true
	case len(parts) == 4 &&
		validRecordingPathID(parts[0]) &&
		parts[1] == "recordings" &&
		validRecordingPathID(parts[2]) &&
		parts[3] == "download":
		return recordingResourcePath{
			Kind:      recordingResourceDownload,
			CallID:    parts[0],
			SegmentID: parts[2],
		}, true
	default:
		return recordingResourcePath{}, false
	}
}

func validRecordingPathID(value string) bool {
	if value == "" || len(value) > maxIdentifierLength {
		return false
	}
	for _, r := range value {
		if (r >= 'a' && r <= 'z') ||
			(r >= 'A' && r <= 'Z') ||
			(r >= '0' && r <= '9') ||
			r == '_' || r == '-' {
			continue
		}
		return false
	}
	return true
}

func (api *API) writeRecordingError(
	response http.ResponseWriter,
	request *http.Request,
	operation string,
	err error,
	state *store.CallRecordingState,
) {
	status := http.StatusInternalServerError
	code := "recording_failed"
	message := "Call recording request could not be completed"
	switch {
	case errors.Is(err, recording.ErrInvalidArgument):
		status = http.StatusBadRequest
		code = "invalid_argument"
		message = "Recording request is invalid"
	case errors.Is(err, recording.ErrNotFound):
		status = http.StatusNotFound
		code = "not_found"
		message = "Recording resource was not found"
	case errors.Is(err, recording.ErrRevisionConflict):
		status = http.StatusConflict
		code = "revision_conflict"
		message = "Recording settings changed since they were loaded"
	case errors.Is(err, recording.ErrRequestConflict):
		status = http.StatusConflict
		code = "request_conflict"
		message = "The recording override conflicts with this request id"
	case errors.Is(err, recording.ErrNotReady):
		status = http.StatusConflict
		code = "recording_not_ready"
		message = "The recording is not ready for download"
	case errors.Is(err, recording.ErrConflict):
		status = http.StatusConflict
		code = "recording_conflict"
		message = "Recording state conflicts with another request"
	case errors.Is(err, recording.ErrCallNotActive):
		status = http.StatusConflict
		code = "call_not_active"
		message = "Recording can only be changed during an active call"
	case errors.Is(err, recording.ErrMediaUnavailable):
		status = http.StatusServiceUnavailable
		code = "media_unavailable"
		message = "The modem media endpoint is unavailable"
	case errors.Is(err, recording.ErrBackpressure):
		status = http.StatusServiceUnavailable
		code = "recording_backpressure"
		message = "The recording pipeline could not keep up with live audio"
	case errors.Is(err, recording.ErrCodec):
		status = http.StatusServiceUnavailable
		code = "recording_codec_unavailable"
		message = "The recording codec is unavailable"
	default:
		api.logger.Error(operation, "method", request.Method, "path", request.URL.Path, "error", err)
	}
	if status < http.StatusInternalServerError {
		api.logger.Warn(
			operation,
			"method",
			request.Method,
			"path",
			request.URL.Path,
			"error_class",
			code,
			"error",
			err,
		)
	}
	payload := errorResponse{Code: code, Message: message}
	if state != nil && state.CallID != "" {
		writeJSON(response, status, recordingMutationErrorResponse{errorResponse: payload, State: *state})
		return
	}
	writeJSON(response, status, payload)
}
