package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"testing"
	"time"
)

func TestHTTPServerShutdownEndsActiveEventStreams(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	streamStarted := make(chan struct{})
	streamEnded := make(chan struct{})
	server := newHTTPServer(listener.Addr().String(), http.HandlerFunc(
		func(writer http.ResponseWriter, request *http.Request) {
			defer close(streamEnded)
			writer.Header().Set("Content-Type", "text/event-stream")
			writer.WriteHeader(http.StatusOK)
			writer.(http.Flusher).Flush()
			close(streamStarted)
			<-request.Context().Done()
		},
	))
	serveErrors := make(chan error, 1)
	go func() {
		serveErrors <- server.Serve(listener)
	}()

	response, err := http.Get("http://" + listener.Addr().String() + "/events")
	if err != nil {
		t.Fatalf("open event stream: %v", err)
	}
	defer response.Body.Close()
	select {
	case <-streamStarted:
	case <-time.After(5 * time.Second):
		t.Fatal("event stream handler did not start")
	}

	shutdownContext, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := server.Shutdown(shutdownContext); err != nil {
		t.Fatalf("Shutdown with an active event stream: %v", err)
	}
	select {
	case <-streamEnded:
	default:
		t.Fatal("event stream handler still running after Shutdown returned")
	}
	if err := <-serveErrors; !errors.Is(err, http.ErrServerClosed) {
		t.Fatalf("Serve returned %v, want %v", err, http.ErrServerClosed)
	}
}
