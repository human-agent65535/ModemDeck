package telegram

import (
	"context"
	"crypto/tls"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

func TestClientGetsPastSilentlyDeadConnection(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		server := httptest.NewTestServer(t, http.HandlerFunc(func(response http.ResponseWriter, _ *http.Request) {
			writeJSON(response, `{"ok":true,"result":{"message_id":1,"chat":{"id":10}}}`)
		}))
		server.EnableHTTP2 = true
		network := server.Client().Transport.(*http.Transport)

		client, err := NewClient(testBotToken, ClientOptions{})
		if err != nil {
			t.Fatal(err)
		}
		transport := client.httpClient.Transport.(*http.Transport)
		var open []*losableConn
		transport.DialTLSContext = func(ctx context.Context, protocol, address string) (net.Conn, error) {
			connection, err := network.DialTLSContext(ctx, protocol, address)
			if err != nil {
				return nil, err
			}
			wire := &losableConn{Conn: connection.(*tls.Conn).NetConn()}
			open = append(open, wire)
			config := network.TLSClientConfig.Clone()
			config.NextProtos = []string{"h2"}
			return tls.Client(wire, config), nil
		}
		defer transport.CloseIdleConnections()

		message := SendMessageRequest{ChatID: 10, Text: "fixture"}
		if _, err := client.SendMessage(t.Context(), message); err != nil {
			t.Fatal(err)
		}
		for _, connection := range open {
			connection.lost.Store(true)
		}
		time.Sleep(time.Minute)
		if _, err := client.SendMessage(t.Context(), message); err != nil {
			t.Fatalf("message a minute after the connection died: %v", err)
		}
	})
}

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
