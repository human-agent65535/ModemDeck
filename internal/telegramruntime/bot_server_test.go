package telegramruntime

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	platformdb "github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
	"github.com/human-agent65535/modemdeck/internal/telegram"
	"github.com/human-agent65535/modemdeck/internal/telegramsettings"
)

const (
	botToken = "100001:abcdefghijklmnopqrstuvwxyz"
	botChat  = int64(10)
	botAdmin = int64(20)
)

// telegramServer answers Bot API requests as api.telegram.org does.
type telegramServer struct {
	server *httptest.Server
	bot    telegram.BotAPI

	mu           sync.Mutex
	offline      bool
	updates      []telegram.Update
	nextUpdateID int64
	attempts     int
	chat         []string
	// onSend may answer the given attempt to send a message itself.
	onSend func(attempt int, response http.ResponseWriter) (answered bool)
}

func newTelegramServer(t *testing.T) *telegramServer {
	t.Helper()
	s := &telegramServer{}
	s.server = httptest.NewTestServer(t, s)
	transport := s.server.Client().Transport.(*http.Transport)
	connect := transport.DialTLSContext
	transport.DialTLSContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.offline {
			return nil, errors.New("network is unreachable")
		}
		return connect(ctx, network, address)
	}
	bot, err := telegram.NewClient(botToken, telegram.ClientOptions{HTTPClient: s.server.Client()})
	if err != nil {
		t.Fatal(err)
	}
	s.bot = bot
	return s
}

// queue adds updates that Telegram has numbered in order.
func (s *telegramServer) queue(updates ...telegram.Update) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.updates = append(s.updates, updates...)
	s.nextUpdateID = updates[len(updates)-1].UpdateID + 1
}

func (s *telegramServer) received() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.chat)
}

func (s *telegramServer) ServeHTTP(response http.ResponseWriter, request *http.Request) {
	answer := func(result any) {
		_ = json.NewEncoder(response).Encode(map[string]any{"ok": true, "result": result})
	}
	switch path.Base(request.URL.Path) {
	case "getMe":
		answer(telegram.BotUser{ID: 100001, IsBot: true, Username: "fixture_bot"})
	case "setMyCommands":
		answer(true)
	case "getUpdates":
		var query struct {
			Offset  int64 `json:"offset"`
			Timeout int   `json:"timeout"`
		}
		_ = json.NewDecoder(request.Body).Decode(&query)
		if updates := s.poll(query.Offset); len(updates) > 0 {
			answer(updates)
			return
		}
		select {
		case <-time.After(time.Duration(query.Timeout) * time.Second):
			answer([]telegram.Update{})
		case <-request.Context().Done():
		}
	case "sendMessage":
		var message struct {
			Text string `json:"text"`
		}
		_ = json.NewDecoder(request.Body).Decode(&message)
		s.mu.Lock()
		s.attempts++
		attempt := s.attempts
		s.mu.Unlock()
		if s.onSend != nil && s.onSend(attempt, response) {
			return
		}
		s.mu.Lock()
		s.chat = append(s.chat, message.Text)
		id := int64(len(s.chat))
		s.mu.Unlock()
		answer(telegram.Message{MessageID: id, Chat: telegram.Chat{ID: botChat}})
	}
}

// poll forgets every update below offset. An offset more than ten past the
// last update is refused and leaves them all, as in Client::do_get_updates of
// https://github.com/tdlib/telegram-bot-api.
func (s *telegramServer) poll(offset int64) []telegram.Update {
	s.mu.Lock()
	defer s.mu.Unlock()
	if offset <= s.nextUpdateID+10 {
		s.updates = slices.DeleteFunc(s.updates, func(update telegram.Update) bool {
			return update.UpdateID < offset
		})
	}
	return slices.Clone(s.updates)
}

func newBotStore(t *testing.T) *store.Store {
	t.Helper()
	database, err := platformdb.Open(context.Background(), platformdb.Config{
		TargetPath: filepath.Join(t.TempDir(), "modemdeck.db"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = database.Close() })
	repository, err := store.New(database)
	if err != nil {
		t.Fatal(err)
	}
	return repository
}

func createBot(t *testing.T, repository *store.Store, id string) {
	t.Helper()
	if _, err := repository.CreateTelegramUnit(context.Background(), store.TelegramUnitRecord{
		ID:             id,
		DisplayName:    id,
		Enabled:        true,
		ChatID:         botChat,
		AdminID:        botAdmin,
		ScopeSource:    "manual",
		ManualAllLines: true,
		IncomingSMS:    true,
		MissedCalls:    true,
	}); err != nil {
		t.Fatal(err)
	}
}

func botSettings(ids ...string) *fakeSettings {
	settings := &fakeSettings{
		changes: make(chan struct{}, 1),
		config: telegram.Config{
			Enabled:       true,
			BotToken:      botToken,
			ChatID:        botChat,
			AdminID:       botAdmin,
			LineScopeMode: "all",
			Notifications: telegram.NotificationConfig{IncomingSMS: true, MissedCalls: true},
		},
	}
	for _, id := range ids {
		settings.units = append(settings.units, telegramsettings.Unit{ID: id, Enabled: true, EffectiveEnabled: true})
	}
	return settings
}

// runBots runs the bots in the background until the test ends.
func runBots(t *testing.T, settings *fakeSettings, repository *store.Store, connect BotFactory) {
	t.Helper()
	manager, err := New(settings, fakeCommunications{}, repository, Options{BotFactory: connect})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		_ = manager.Run(ctx)
	}()
	t.Cleanup(func() {
		cancel()
		<-stopped
	})
}

func (s *telegramServer) connect(string) (telegram.BotAPI, error) {
	return s.bot, nil
}

func TestBotAnswersAfterTelegramStartsNumberingLower(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		repository := newBotStore(t)
		createBot(t, repository, "unit-1")
		if err := repository.AdvanceTelegramOffset(t.Context(), "unit-1", 1000); err != nil {
			t.Fatal(err)
		}
		server := newTelegramServer(t)
		server.queue(helpCommand(5), helpCommand(6))
		runBots(t, botSettings("unit-1"), repository, server.connect)

		time.Sleep(10 * time.Second)
		answers := server.received()
		if len(answers) != 2 || !strings.Contains(answers[0], "/list") || answers[0] != answers[1] {
			t.Fatalf("answers = %q, want the help text for both commands", answers)
		}
		if next, err := repository.TelegramNextOffset(t.Context(), "unit-1"); err != nil || next != 7 {
			t.Fatalf("position = %d, error = %v, want 7", next, err)
		}
	})
}
