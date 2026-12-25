package httpapi

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/store"
)

const (
	neighbour = "+12025550110"
	bank      = "+12025550120"
)

type messagePage struct {
	Messages []struct {
		ID          int64  `json:"id"`
		Content     string `json:"content"`
		Direction   string `json:"direction"`
		ThreadKey   string `json:"thread_key"`
		ContactID   string `json:"contact_id"`
		ContactName string `json:"contact_name"`
		Match       struct {
			Before string `json:"before"`
			Text   string `json:"text"`
			After  string `json:"after"`
		} `json:"match"`
	} `json:"messages"`
	Meta struct {
		NextCursor string `json:"next_cursor"`
		HasMore    bool   `json:"has_more"`
	} `json:"meta"`
}

func (page messagePage) contents() []string {
	contents := make([]string, 0, len(page.Messages))
	for _, message := range page.Messages {
		contents = append(contents, message.Content)
	}
	return contents
}

// highlights are the results as a list shows them, with what was found in brackets.
func (page messagePage) highlights() []string {
	rows := make([]string, 0, len(page.Messages))
	for _, message := range page.Messages {
		rows = append(rows, message.Match.Before+"["+message.Match.Text+"]"+message.Match.After)
	}
	return rows
}

// receive stores messages with one peer, a minute apart and ending an hour ago. A text that
// starts with ">" was sent.
func (home *household) receive(t *testing.T, line store.HardwareLine, peer string, texts ...string) {
	t.Helper()
	at := time.Now().UTC().Add(-time.Hour - time.Duration(len(texts))*time.Minute)
	messages := make([]store.HardwareMessage, 0, len(texts))
	for index, text := range texts {
		message := store.HardwareMessage{
			LineID: line.ID, EndpointMessageID: fmt.Sprintf("%s-%s-%d-%d", line.ID, peer, home.revision, index),
			Number: peer, Text: text, Direction: "incoming", State: "received",
			Timestamp: at.Add(time.Duration(index) * time.Minute), ObservedAt: at,
		}
		if text[0] == '>' {
			message.Text, message.Direction, message.State = text[1:], "outgoing", "sent"
		}
		messages = append(messages, message)
	}
	home.sync(t, store.HardwareSnapshot{Messages: messages})
}

func (home *household) search(t *testing.T, query string, more ...string) messagePage {
	t.Helper()
	path := "/api/v1/messages/search?q=" + url.QueryEscape(query)
	for _, parameter := range more {
		path += "&" + parameter
	}
	var page messagePage
	home.get(t, path, &page)
	return page
}

func (home *household) refusal(t *testing.T, path string) string {
	t.Helper()
	response := httptest.NewRecorder()
	home.api.ServeHTTP(response, httptest.NewRequest(http.MethodGet, path, nil))
	var body errorResponse
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatalf("GET %s: %v", path, err)
	}
	return fmt.Sprintf("%d %s %s", response.Code, body.Code, body.Field)
}

func TestSearchFindsMessagesInsideConversations(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	home.send(t, http.MethodPost, "/api/v1/contacts",
		`{"display_name":"林晓雯","phones":[{"label":"mobile","number":"`+neighbour+`","primary":true}]}`)
	home.receive(t, home.shared, neighbour,
		"明天停水，记得接一桶",
		">几点停水？",
		"上午 9 点到 12 点",
		"好的，谢谢")
	home.receive(t, home.shared, bank, "本月水费已扣 32.00 元", "【供水公司】各位住户：\n因管道检修，本周六上午 9 点到 12 点停水，请提前储水。")

	page := home.search(t, "停水")
	want := []string{
		"…六上午 9 点到 12 点[停水]，请提前储水。",
		"几点[停水]？",
		"明天[停水]，记得接一桶",
	}
	if got := page.highlights(); !slices.Equal(got, want) {
		t.Fatalf("results = %q, want %q", got, want)
	}
	if page.Meta.HasMore {
		t.Fatal("the list goes on, want everything on one page")
	}
	sent := page.Messages[1]
	if sent.Direction != "outgoing" || sent.ContactName != "林晓雯" || sent.ContactID == "" ||
		sent.ThreadKey != home.sharedID+"|"+neighbour {
		t.Fatalf("result = %+v, want the sent message in the conversation with the contact", sent)
	}
	if unsaved := page.Messages[0]; unsaved.ContactName != "" || unsaved.ThreadKey != home.sharedID+"|"+bank {
		t.Fatalf("result = %+v, want the conversation without a contact", unsaved)
	}
}

func TestSearchIgnoresCaseAndAccents(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	home.receive(t, home.shared, bank,
		"Tai khoan vua nhan 500.000 ĐỒNG",
		"DONG GIA 9K hom nay",
		"Ihre ÜBERWEISUNG wurde ausgeführt",
		"100% Baumwolle",
		"1000 Punkte",
		"file_name",
		"file-name")
	for query, want := range map[string][]string{
		"đồng":        {"[DONG] GIA 9K hom nay", "…vua nhan 500.000 [ĐỒNG]"},
		"dong":        {"[DONG] GIA 9K hom nay", "…vua nhan 500.000 [ĐỒNG]"},
		"ĐỒNG":        {"[DONG] GIA 9K hom nay", "…vua nhan 500.000 [ĐỒNG]"},
		"überweisung": {"Ihre [ÜBERWEISUNG] wurde ausgeführt"},
		"uberw":       {"Ihre [ÜBERW]EISUNG wurde ausgeführt"},
		" 100% ":      {"[100%] Baumwolle"},
		"file_":       {"[file_]name"},
		"nothing":     {},
	} {
		if got := home.search(t, query).highlights(); !slices.Equal(got, want) {
			t.Errorf("search for %q = %q, want %q", query, got, want)
		}
	}
}

func TestSearchShowsOnlyOwnLinesAndNothingDeleted(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	home.receive(t, home.private, neighbour, "Parcel for the other line")
	home.receive(t, home.shared, neighbour, "Parcel at the door")
	home.receive(t, home.shared, bank, "Parcel insurance expired")

	if got, want := home.search(t, "parcel").contents(), []string{"Parcel insurance expired", "Parcel at the door"}; !slices.Equal(got, want) {
		t.Fatalf("results = %q, want %q", got, want)
	}
	if got := home.search(t, "parcel", "line_id="+home.sharedID).contents(); len(got) != 2 {
		t.Fatalf("results on the own line = %q, want both", got)
	}
	home.send(t, http.MethodDelete, "/api/v1/messages/threads", `{"line_id":"`+home.sharedID+`","peer":"`+bank+`"}`)
	if got, want := home.search(t, "parcel").contents(), []string{"Parcel at the door"}; !slices.Equal(got, want) {
		t.Fatalf("results after deleting a conversation = %q, want %q", got, want)
	}

	home.shared, home.private = home.private, home.shared
	other := home.sync(t, store.HardwareSnapshot{}).LineIDsByEndpoint[home.shared.ID]
	if got, want := home.refusal(t, "/api/v1/messages/search?q=parcel&line_id="+other), "404 line_not_found "; got != want {
		t.Fatalf("search on a line of somebody else = %q, want %q", got, want)
	}
}

func TestSearchPagesStayCompleteWhileMessagesArrive(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	var texts, want []string
	for number := range 7 {
		texts = append(texts, fmt.Sprintf("Invoice %d", number), "Thanks")
		want = append([]string{texts[2*number]}, want...)
	}
	home.receive(t, home.shared, bank, texts...)

	page := home.search(t, "invoice", "limit=3")
	got := page.contents()
	for page.Meta.HasMore {
		home.sync(t, store.HardwareSnapshot{Messages: []store.HardwareMessage{{
			LineID: home.shared.ID, EndpointMessageID: fmt.Sprintf("late-%d", home.revision), Number: neighbour,
			Text: "Invoice that has just arrived", Direction: "incoming", State: "received",
			Timestamp: time.Now().UTC(), ObservedAt: time.Now().UTC(),
		}}})
		page = home.search(t, "invoice", "limit=3", "cursor="+page.Meta.NextCursor)
		got = append(got, page.contents()...)
	}
	if !slices.Equal(got, want) {
		t.Fatalf("pages = %q, want %q", got, want)
	}
}

func TestSearchRefusesWhatItCannotAnswer(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	home.receive(t, home.shared, bank, "Invoice 1", "Invoice 2")
	cursor := home.search(t, "invoice", "limit=1").Meta.NextCursor
	for path, want := range map[string]string{
		"/api/v1/messages/search":                                                          "400 invalid_argument q",
		"/api/v1/messages/search?q=%20":                                                    "400 invalid_argument q",
		"/api/v1/messages/search?q=invoice&limit=0":                                        "400 invalid_argument limit",
		"/api/v1/messages/search?q=other&cursor=" + cursor:                                 "400 invalid_argument cursor",
		"/api/v1/messages/search?q=invoice&line_id=" + home.sharedID + "&cursor=" + cursor: "400 invalid_argument cursor",
	} {
		if got := home.refusal(t, path); got != want {
			t.Errorf("GET %s = %q, want %q", path, got, want)
		}
	}
}

func TestConversationOpensAtAnOldMessage(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	var texts []string
	for number := range 40 {
		texts = append(texts, fmt.Sprintf("Message %d.", number))
	}
	home.receive(t, home.shared, neighbour, texts...)
	home.receive(t, home.shared, bank, append([]string{"Older message in another conversation"}, texts[:20]...)...)
	var found int64
	for _, message := range home.search(t, "message 7.").Messages {
		if message.ThreadKey == home.sharedID+"|"+neighbour {
			found = message.ID
		}
	}

	conversation := "/api/v1/messages?limit=5&line_id=" + home.sharedID + "&peer=" + url.QueryEscape(neighbour)
	var page messagePage
	home.get(t, fmt.Sprintf("%s&through=%d", conversation, found), &page)
	if got, want := page.contents(), texts[2:]; !slices.Equal(got, want) {
		t.Fatalf("conversation = %q, want everything from five messages before the found one to the newest", got)
	}
	home.get(t, conversation+"&cursor="+page.Meta.NextCursor, &page)
	if got, want := page.contents(), texts[:2]; !slices.Equal(got, want) || page.Meta.HasMore {
		t.Fatalf("next page = %q (more: %t), want the first two messages", got, page.Meta.HasMore)
	}

	elsewhere := home.search(t, "another").Messages[0].ID
	for path, want := range map[string]string{
		fmt.Sprintf("%s&through=%d", conversation, elsewhere): "404 message_not_found ",
		conversation + "&through=first":                       "400 invalid_argument through",
	} {
		if got := home.refusal(t, path); got != want {
			t.Errorf("GET %s = %q, want %q", path, got, want)
		}
	}
}
