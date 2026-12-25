package httpapi

import (
	"net/http"
	"time"

	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/smstext"
)

const messageHeartbeatInterval = 15 * time.Second

func (api *API) messageEventStream(response http.ResponseWriter, request *http.Request) {
	if api.messageEvents == nil {
		writeError(response, http.StatusServiceUnavailable, "message_events_unavailable", "Message events are unavailable", "")
		return
	}
	flusher, ok := response.(http.Flusher)
	if !ok {
		writeError(response, http.StatusInternalServerError, "stream_unavailable", "Streaming is unavailable", "")
		return
	}
	principal, authorized := api.authorizeEventStream(response, request, false)
	if !authorized {
		return
	}
	release, ok := api.acquireEventStream(response, request)
	if !ok {
		return
	}
	defer release()

	updates, cancel := api.messageEvents.Subscribe()
	defer cancel()

	response.Header().Set("Content-Type", "text/event-stream")
	response.Header().Set("Cache-Control", "no-store")
	response.Header().Set("Connection", "keep-alive")
	response.Header().Set("X-Accel-Buffering", "no")
	response.WriteHeader(http.StatusOK)
	controller := http.NewResponseController(response)
	_ = controller.SetWriteDeadline(time.Time{})
	if !startSSE(response) {
		return
	}
	flusher.Flush()
	lastWrite := time.Now()

	heartbeat := time.NewTicker(messageHeartbeatInterval)
	defer heartbeat.Stop()
	authentication := time.NewTicker(api.streamAuthInterval)
	defer authentication.Stop()
	for {
		select {
		case <-request.Context().Done():
			return
		case <-authentication.C:
			refreshedPrincipal, err := api.currentStreamAccess(request, false)
			if err != nil {
				return
			}
			principal = refreshedPrincipal
		case event, open := <-updates:
			if !open {
				return
			}
			if !principal.CanAccessLine(event.LineID) {
				continue
			}
			if !writeSSE(response, flusher, "sms", incomingMessageEvent(event)) {
				return
			}
			lastWrite = time.Now()
		case observedAt := <-heartbeat.C:
			if time.Since(lastWrite) < messageHeartbeatInterval {
				continue
			}
			if !writeEventHeartbeat(response, flusher, observedAt) {
				return
			}
			lastWrite = time.Now()
		}
	}
}

func incomingMessageEvent(event messageevents.IncomingSMS) incomingMessageEventResponse {
	return incomingMessageEventResponse{
		MessageID:  event.MessageID,
		ThreadKey:  event.ThreadKey,
		LineID:     event.LineID,
		Peer:       event.Peer,
		Content:    event.Content,
		Code:       smstext.Code(event.Content),
		Links:      smstext.Links(event.Content),
		Timestamp:  event.Timestamp,
		ObservedAt: event.ObservedAt,
	}
}
