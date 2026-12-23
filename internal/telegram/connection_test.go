package telegram

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"path"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

func TestMessageInAnUnnoticedOutageIsReportedUnsent(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		server := httptest.NewTestServer(t, http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
			if path.Base(request.URL.Path) == "getUpdates" {
				<-request.Context().Done()
				return
			}
			writeJSON(response, `{"ok":true,"result":{"message_id":1,"chat":{"id":10}}}`)
		}))
		server.EnableHTTP2 = true
		network := server.Client().Transport.(*http.Transport)

		client, err := NewClient(testBotToken, ClientOptions{})
		if err != nil {
			t.Fatal(err)
		}
		transport := client.httpClient.Transport.(*http.Transport)
		var offline atomic.Bool
		transport.DialTLSContext = func(ctx context.Context, protocol, address string) (net.Conn, error) {
			if offline.Load() {
				<-ctx.Done()
				return nil, ctx.Err()
			}
			connection, err := network.DialTLSContext(ctx, protocol, address)
			if err != nil {
				return nil, err
			}
			config := network.TLSClientConfig.Clone()
			config.NextProtos = []string{"h2"}
			return tls.Client(&losableConn{Conn: connection.(*tls.Conn).NetConn(), lost: &offline}, config), nil
		}
		defer transport.CloseIdleConnections()

		polling, stopPolling := context.WithCancel(t.Context())
		defer stopPolling()
		go client.GetUpdates(polling, GetUpdatesRequest{Limit: 1, Timeout: 30 * time.Second})
		time.Sleep(time.Second)
		offline.Store(true)

		message := SendMessageRequest{ChatID: 10, Text: "fixture"}
		_, err = client.SendMessage(t.Context(), message)
		var failure *TransportError
		if !errors.As(err, &failure) || !failure.Unsent {
			t.Fatalf("message sent in the outage: error = %#v, want one that says it was not sent", err)
		}
		offline.Store(false)
		if _, err := client.SendMessage(t.Context(), message); err != nil {
			t.Fatalf("message sent once the network was back: %v", err)
		}
	})
}

// losableConn accepts writes that never arrive while lost is set, like a TCP
// connection whose route or NAT entry disappeared.
type losableConn struct {
	net.Conn
	lost *atomic.Bool
}

func (connection *losableConn) Write(contents []byte) (int, error) {
	if connection.lost.Load() {
		return len(contents), nil
	}
	return connection.Conn.Write(contents)
}
