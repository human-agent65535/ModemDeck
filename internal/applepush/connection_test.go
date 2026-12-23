package applepush

import (
	"context"
	"crypto/tls"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/human-agent65535/modemdeck/internal/callevents"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestIncomingCallPushGetsPastSilentlyDeadConnection(t *testing.T) {
	_, keyPath := testPrivateKey(t)
	issuer := httptest.NewTLSServer(http.NotFoundHandler())
	serverTLS := &tls.Config{Certificates: issuer.TLS.Certificates, NextProtos: []string{"h2"}}
	clientTLS := issuer.Client().Transport.(*http.Transport).TLSClientConfig
	issuer.Close()

	for _, test := range []struct {
		name          string
		deadFor       time.Duration
		reachesWithin time.Duration
	}{
		{name: "connection died a minute before the call", deadFor: time.Minute, reachesWithin: time.Second},
		{name: "connection died as the call arrived", reachesWithin: 30 * time.Second},
	} {
		t.Run(test.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				apns := newFakeAPNs(serverTLS)
				defer apns.close()
				client, err := NewClient(Config{
					TeamID:         "ABCDEFGHIJ",
					KeyID:          "KLMNOPQRST",
					BundleID:       "com.example.modemdeck",
					PrivateKeyFile: keyPath,
				}, ClientOptions{
					DevelopmentEndpoint: "https://example.com",
					ProductionEndpoint:  "https://example.com",
				})
				if err != nil {
					t.Fatal(err)
				}
				transport := client.httpClient.Transport.(*http.Transport)
				transport.DialContext = apns.dial
				transport.TLSClientConfig = clientTLS.Clone()
				defer transport.CloseIdleConnections()

				repository := newFakePushRepository()
				message := exampleDelivery(time.Now(), store.NotificationIncomingSMS, store.IOSPushTokenAPNS)
				repository.add(message, store.NotificationPending, time.Now())
				calls := callevents.NewBuffer(4)
				runtime, err := NewRuntime(repository, client, messageevents.NewBuffer(4), calls, Options{
					Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
				})
				if err != nil {
					t.Fatal(err)
				}
				ctx, cancel := context.WithCancel(context.Background())
				done := make(chan struct{})
				go func() {
					defer close(done)
					runtime.Run(ctx)
				}()
				defer func() {
					cancel()
					<-done
				}()
				if pushType := <-apns.received; pushType != string(PushTypeAlert) {
					t.Fatalf("first push = %q", pushType)
				}
				synctest.Wait()

				apns.loseOpenConnections()
				time.Sleep(test.deadFor)
				call := exampleDelivery(time.Now(), store.NotificationIncomingCall, store.IOSPushTokenVoIP)
				call.EventKey = "incoming-call:call-example"
				call.ResourceID = "call-example"
				call.ExpiresAt = time.Now().Add(45 * time.Second)
				repository.add(call, store.NotificationPending, time.Now())
				calls.Publish(callevents.Event{Kind: callevents.KindIncoming, CallID: "call-example"})
				select {
				case pushType := <-apns.received:
					if pushType != string(PushTypeVoIP) {
						t.Fatalf("push after the connection died = %q", pushType)
					}
				case <-time.After(test.reachesWithin):
					t.Fatalf("incoming-call push did not reach APNs within %s", test.reachesWithin)
				}
			})
		})
	}
}

// fakeAPNs serves HTTP/2 over in-memory connections.
type fakeAPNs struct {
	server      *http.Server
	received    chan string
	connections chan net.Conn
	stopped     chan struct{}
	stopOnce    sync.Once

	mu   sync.Mutex
	open []*losableConn
}

func newFakeAPNs(config *tls.Config) *fakeAPNs {
	apns := &fakeAPNs{
		received:    make(chan string, 8),
		connections: make(chan net.Conn),
		stopped:     make(chan struct{}),
	}
	apns.server = &http.Server{
		TLSConfig: config,
		ErrorLog:  slog.NewLogLogger(slog.NewTextHandler(io.Discard, nil), slog.LevelError),
		Handler: http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
			_, _ = io.Copy(io.Discard, request.Body)
			apns.received <- request.Header.Get("apns-push-type")
			response.WriteHeader(http.StatusOK)
		}),
	}
	go func() { _ = apns.server.ServeTLS(apns, "", "") }()
	return apns
}

func (apns *fakeAPNs) close() { _ = apns.server.Close() }

func (apns *fakeAPNs) dial(ctx context.Context, _, _ string) (net.Conn, error) {
	client, server := net.Pipe()
	connection := &losableConn{Conn: client}
	select {
	case apns.connections <- server:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	apns.mu.Lock()
	defer apns.mu.Unlock()
	apns.open = append(apns.open, connection)
	return connection, nil
}

func (apns *fakeAPNs) loseOpenConnections() {
	apns.mu.Lock()
	defer apns.mu.Unlock()
	for _, connection := range apns.open {
		connection.lost.Store(true)
	}
}

func (apns *fakeAPNs) Accept() (net.Conn, error) {
	select {
	case connection := <-apns.connections:
		return connection, nil
	case <-apns.stopped:
		return nil, errors.New("fake APNs is closed")
	}
}

func (apns *fakeAPNs) Close() error {
	apns.stopOnce.Do(func() { close(apns.stopped) })
	return nil
}

func (apns *fakeAPNs) Addr() net.Addr { return &net.TCPAddr{} }

// losableConn, once lost, accepts writes that never arrive, like a TCP
// connection whose route or NAT entry disappeared.
type losableConn struct {
	net.Conn
	lost atomic.Bool
}

func (connection *losableConn) Write(contents []byte) (int, error) {
	if connection.lost.Load() {
		return len(contents), nil
	}
	return connection.Conn.Write(contents)
}
