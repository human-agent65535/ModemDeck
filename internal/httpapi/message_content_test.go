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
	Code    string         `json:"code"`
	Links   []smstext.Link `json:"links"`
}

// offers lists what a person can copy or open.
func (message messageActions) offers() []string {
	offers := []string{}
	if message.Code != "" {
		offers = append(offers, message.Code)
	}
	for _, link := range message.Links {
		offers = append(offers, link.Host)
	}
	return offers
}

func TestMessagesTellWhatCanBeDoneWithTheirText(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	home.receive(t, home.shared, bank,
		"【某某银行】请查看验证码 482913，详情 t.cn/A6x",
		">我看到了，验证码是 739104，也可以看 https://example.com/bill 和 www.example.org",
		"请查看")
	want := map[string][]string{
		"【某某银行】请查看验证码 482913，详情 t.cn/A6x":                                  {"482913", "t.cn"},
		"我看到了，验证码是 739104，也可以看 https://example.com/bill 和 www.example.org": {"example.com", "www.example.org"},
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
			if got := message.offers(); !slices.Equal(got, want[message.Content]) {
				t.Errorf("GET %s: %q offers %q, want %q", path, message.Content, got, want[message.Content])
			}
		}
	}
}

func TestSentAndArrivingMessagesTellWhatCanBeDoneWithTheirText(t *testing.T) {
	t.Parallel()
	const text = "Your code is 482913, enter it at https://example.com/t/12"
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
	if got, want := answer.Message.offers(), []string{"example.com"}; !slices.Equal(got, want) {
		t.Fatalf("the sent message offers %q, want %q: %s", got, want, sent.Body)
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
	if got, want := arrived.offers(), []string{"482913", "example.com"}; !slices.Equal(got, want) {
		t.Fatalf("the arriving message offers %q, want %q: %s", got, want, data)
	}
}
