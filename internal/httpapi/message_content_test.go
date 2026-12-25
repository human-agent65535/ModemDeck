package httpapi

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"

	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/smstext"
	"github.com/human-agent65535/modemdeck/internal/store"
)

type messageActions struct {
	Content string         `json:"content"`
	Links   []smstext.Link `json:"links"`
}

func (message messageActions) hosts() []string {
	hosts := []string{}
	for _, link := range message.Links {
		hosts = append(hosts, link.Host)
	}
	return hosts
}

func TestMessagesTellWhatCanBeDoneWithTheirText(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	home.receive(t, home.shared, bank,
		"账单已出，点击 t.cn/A6x 查看",
		">我看 https://example.com/bill 和 www.example.org 就行",
		"请查看")
	want := map[string][]string{
		"账单已出，点击 t.cn/A6x 查看":                              {"t.cn"},
		"我看 https://example.com/bill 和 www.example.org 就行": {"example.com", "www.example.org"},
		"请查看": {},
	}
	for _, path := range []string{
		"/api/v1/messages?line_id=" + home.sharedID + "&peer=" + url.QueryEscape(bank),
		"/api/v1/messages/search?q=" + url.QueryEscape("看"),
	} {
		var page struct {
			Messages []messageActions `json:"messages"`
		}
		home.get(t, path, &page)
		if len(page.Messages) != len(want) {
			t.Fatalf("GET %s returned %d messages, want %d", path, len(page.Messages), len(want))
		}
		for _, message := range page.Messages {
			if got := message.hosts(); !slices.Equal(got, want[message.Content]) {
				t.Errorf("GET %s: links of %q = %q, want %q", path, message.Content, got, want[message.Content])
			}
		}
	}
}

func TestSentAndArrivingMessagesTellWhatCanBeDoneWithTheirText(t *testing.T) {
	t.Parallel()
	const text = "Track it at https://example.com/t/12"
	events := messageevents.NewBuffer(8)
	api, err := New(&fakeRepository{}, Options{
		MessageEvents: events,
		Communications: &fakeCommunications{message: store.Message{
			ID: 1, LineID: "line-main", Peer: neighbour, Direction: "outgoing", Type: 2, Content: text,
		}},
		testPrincipal: testAdmin,
	})
	if err != nil {
		t.Fatal(err)
	}

	request := httptest.NewRequest(http.MethodPost, "/api/v1/messages",
		strings.NewReader(`{"line_id":"line-main","to":"`+neighbour+`","content":"`+text+`"}`))
	request.Header.Set("Content-Type", "application/json")
	sent := httptest.NewRecorder()
	api.ServeHTTP(sent, request)
	var answer struct {
		Message messageActions `json:"message"`
	}
	if err := json.Unmarshal(sent.Body.Bytes(), &answer); err != nil {
		t.Fatal(err)
	}
	if got, want := answer.Message.hosts(), []string{"example.com"}; !slices.Equal(got, want) {
		t.Fatalf("links of the sent message = %q, want %q: %s", got, want, sent.Body)
	}

	ctx, cancel := context.WithCancel(t.Context())
	stream := newEventStreamTestResponse()
	done := make(chan struct{})
	go func() {
		api.ServeHTTP(stream, httptest.NewRequestWithContext(ctx, http.MethodGet, "/api/v1/messages/events", nil))
		close(done)
	}()
	waitForEventStreamFlush(t, stream.flushed)
	events.Publish(messageevents.IncomingSMS{MessageID: "2", LineID: "line-main", Peer: neighbour, Content: text})
	waitForMessageEvent(t, stream, `"message_id":"2"`)
	cancel()
	waitForEventStreamClose(t, done, nil)
	_, data, _ := strings.Cut(stream.bodyString(), "data: ")
	data, _, _ = strings.Cut(data, "\n")
	var arrived messageActions
	if err := json.Unmarshal([]byte(data), &arrived); err != nil {
		t.Fatal(err)
	}
	if got, want := arrived.hosts(), []string{"example.com"}; !slices.Equal(got, want) {
		t.Fatalf("links of the arriving message = %q, want %q: %s", got, want, data)
	}
}
