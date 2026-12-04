package httpapi

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/diagnostics"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/store"
)

type slowUnreadSummaryRepository struct {
	*fakeRepository
	started chan struct{}
	release chan struct{}
	ctxErr  chan error
}

func (repository *slowUnreadSummaryRepository) MessageUnreadSummary(
	ctx context.Context,
) (store.MessageUnreadSummary, error) {
	close(repository.started)
	<-repository.release
	repository.ctxErr <- ctx.Err()
	return store.MessageUnreadSummary{}, ctx.Err()
}

func serveStreamShutdownTest(t *testing.T, repository Repository) (*API, *http.Server, string, chan error) {
	t.Helper()
	api, err := New(repository, Options{
		MessageEvents:         messageevents.NewBuffer(8),
		RuntimeEvents:         runtimeevents.NewHub(),
		DiagnosticLogs:        diagnostics.NewLogBuffer(8),
		disableAuthentication: true,
	})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	server := &http.Server{Handler: api}
	server.RegisterOnShutdown(api.CloseStreams)
	serveErrors := make(chan error, 1)
	go func() {
		serveErrors <- server.Serve(listener)
	}()
	return api, server, "http://" + listener.Addr().String(), serveErrors
}

func TestServerShutdownEndsEveryEventStream(t *testing.T) {
	_, server, base, serveErrors := serveStreamShutdownTest(t, &fakeRepository{})

	paths := []string{
		"/api/v1/messages/events",
		"/api/v1/runtime/events",
		"/api/v1/diagnostics/logs/stream",
	}
	streamEnded := make(chan string, len(paths))
	for _, path := range paths {
		response, err := http.Get(base + path)
		if err != nil {
			t.Fatalf("open %s: %v", path, err)
		}
		if response.StatusCode != http.StatusOK {
			t.Fatalf("%s status = %d, want 200", path, response.StatusCode)
		}
		reader := bufio.NewReader(response.Body)
		line, err := reader.ReadString('\n')
		if err != nil || !strings.HasPrefix(line, "retry:") {
			t.Fatalf("%s first line = %q, %v", path, line, err)
		}
		go func(path string, body io.ReadCloser) {
			defer body.Close()
			_, _ = io.Copy(io.Discard, reader)
			streamEnded <- path
		}(path, response.Body)
	}

	shutdownContext, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := server.Shutdown(shutdownContext); err != nil {
		t.Fatalf("Shutdown with active event streams: %v", err)
	}
	for range paths {
		select {
		case <-streamEnded:
		case <-time.After(5 * time.Second):
			t.Fatal("event stream response did not end after Shutdown")
		}
	}
	if err := <-serveErrors; !errors.Is(err, http.ErrServerClosed) {
		t.Fatalf("Serve returned %v, want %v", err, http.ErrServerClosed)
	}
}

func TestServerShutdownLetsOrdinaryRequestsFinish(t *testing.T) {
	repository := &slowUnreadSummaryRepository{
		fakeRepository: &fakeRepository{},
		started:        make(chan struct{}),
		release:        make(chan struct{}),
		ctxErr:         make(chan error, 1),
	}
	api, server, base, serveErrors := serveStreamShutdownTest(t, repository)

	statuses := make(chan int, 1)
	go func() {
		response, err := http.Get(base + "/api/v1/messages/unread-summary")
		if err != nil {
			statuses <- 0
			return
		}
		defer response.Body.Close()
		_, _ = io.Copy(io.Discard, response.Body)
		statuses <- response.StatusCode
	}()
	select {
	case <-repository.started:
	case <-time.After(5 * time.Second):
		t.Fatal("ordinary request did not start")
	}

	shutdownContext, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	shutdownErrors := make(chan error, 1)
	go func() {
		shutdownErrors <- server.Shutdown(shutdownContext)
	}()
	select {
	case <-api.streamsClosed.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("Shutdown did not close event streams")
	}
	close(repository.release)

	if err := <-repository.ctxErr; err != nil {
		t.Fatalf("in-flight request context ended during Shutdown: %v", err)
	}
	if status := <-statuses; status != http.StatusOK {
		t.Fatalf("in-flight request status = %d, want 200", status)
	}
	if err := <-shutdownErrors; err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	if err := <-serveErrors; !errors.Is(err, http.ErrServerClosed) {
		t.Fatalf("Serve returned %v, want %v", err, http.ErrServerClosed)
	}
}
