package httpapi

import (
	"context"
	"net/http"
)

// CloseStreams ends every long-lived event stream so server shutdown is not
// held open by connected clients. Ordinary requests keep their contexts and
// finish within the server's graceful shutdown.
func (api *API) CloseStreams() {
	api.closeStreams()
}

// untilStreamsClose runs a streaming handler with a request context that also
// ends when CloseStreams runs.
func (api *API) untilStreamsClose(handler http.HandlerFunc) http.HandlerFunc {
	return func(response http.ResponseWriter, request *http.Request) {
		ctx, cancel := context.WithCancel(request.Context())
		defer cancel()
		stop := context.AfterFunc(api.streamsClosed, cancel)
		defer stop()
		handler(response, request.WithContext(ctx))
	}
}
