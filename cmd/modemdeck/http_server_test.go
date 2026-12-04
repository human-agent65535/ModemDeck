package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"sync"
	"testing"
	"time"
)

// shutdownTestHandler serves /stream until CloseStreams and /slow until the
// test releases it, recording whether the slow request context ended early.
type shutdownTestHandler struct {
	streamsClosed chan struct{}
	closeOnce     sync.Once
	streamStarted chan struct{}
	streamEnded   chan struct{}
	slowStarted   chan struct{}
	releaseSlow   chan struct{}
	slowErr       chan error
}

func newShutdownTestHandler() *shutdownTestHandler {
	return &shutdownTestHandler{
		streamsClosed: make(chan struct{}),
		streamStarted: make(chan struct{}),
		streamEnded:   make(chan struct{}),
		slowStarted:   make(chan struct{}),
		releaseSlow:   make(chan struct{}),
		slowErr:       make(chan error, 1),
	}
}

func (handler *shutdownTestHandler) CloseStreams() {
	handler.closeOnce.Do(func() { close(handler.streamsClosed) })
}

func (handler *shutdownTestHandler) ServeHTTP(writer http.ResponseWriter, request *http.Request) {
	switch request.URL.Path {
	case "/stream":
		defer close(handler.streamEnded)
		writer.Header().Set("Content-Type", "text/event-stream")
		writer.WriteHeader(http.StatusOK)
		writer.(http.Flusher).Flush()
		close(handler.streamStarted)
		select {
		case <-request.Context().Done():
		case <-handler.streamsClosed:
		}
	case "/slow":
		close(handler.slowStarted)
		<-handler.releaseSlow
		handler.slowErr <- request.Context().Err()
		_, _ = io.WriteString(writer, "done")
	}
}

func serveShutdownTest(t *testing.T, handler *shutdownTestHandler) (*http.Server, string, chan error) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	server := newHTTPServer(listener.Addr().String(), handler)
	serveErrors := make(chan error, 1)
	go func() {
		serveErrors <- server.Serve(listener)
	}()
	return server, "http://" + listener.Addr().String(), serveErrors
}

func waitForShutdownTestSignal(t *testing.T, signal <-chan struct{}, what string) {
	t.Helper()
	select {
	case <-signal:
	case <-time.After(5 * time.Second):
		t.Fatalf("%s did not happen", what)
	}
}

func TestHTTPServerShutdownEndsActiveEventStreams(t *testing.T) {
	handler := newShutdownTestHandler()
	server, base, serveErrors := serveShutdownTest(t, handler)

	response, err := http.Get(base + "/stream")
	if err != nil {
		t.Fatalf("open event stream: %v", err)
	}
	defer response.Body.Close()
	waitForShutdownTestSignal(t, handler.streamStarted, "event stream start")

	shutdownContext, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := server.Shutdown(shutdownContext); err != nil {
		t.Fatalf("Shutdown with an active event stream: %v", err)
	}
	select {
	case <-handler.streamEnded:
	default:
		t.Fatal("event stream handler still running after Shutdown returned")
	}
	if err := <-serveErrors; !errors.Is(err, http.ErrServerClosed) {
		t.Fatalf("Serve returned %v, want %v", err, http.ErrServerClosed)
	}
}

func TestHTTPServerShutdownLetsOrdinaryRequestsFinish(t *testing.T) {
	handler := newShutdownTestHandler()
	server, base, serveErrors := serveShutdownTest(t, handler)

	type result struct {
		body string
		err  error
	}
	responses := make(chan result, 1)
	go func() {
		response, err := http.Get(base + "/slow")
		if err != nil {
			responses <- result{err: err}
			return
		}
		defer response.Body.Close()
		body, err := io.ReadAll(response.Body)
		responses <- result{body: string(body), err: err}
	}()
	waitForShutdownTestSignal(t, handler.slowStarted, "slow request start")

	shutdownContext, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	shutdownErrors := make(chan error, 1)
	go func() {
		shutdownErrors <- server.Shutdown(shutdownContext)
	}()
	waitForShutdownTestSignal(t, handler.streamsClosed, "CloseStreams on Shutdown")
	select {
	case err := <-shutdownErrors:
		t.Fatalf("Shutdown returned %v before the in-flight request finished", err)
	default:
	}
	close(handler.releaseSlow)

	if err := <-handler.slowErr; err != nil {
		t.Fatalf("in-flight request context ended during Shutdown: %v", err)
	}
	if got := <-responses; got.err != nil || got.body != "done" {
		t.Fatalf("in-flight response = %q, %v; want %q", got.body, got.err, "done")
	}
	if err := <-shutdownErrors; err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	if err := <-serveErrors; !errors.Is(err, http.ErrServerClosed) {
		t.Fatalf("Serve returned %v, want %v", err, http.ErrServerClosed)
	}
}
