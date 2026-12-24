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
	"github.com/human-agent65535/modemdeck/internal/secretbox"
	"github.com/human-agent65535/modemdeck/internal/store"
	"github.com/human-agent65535/modemdeck/internal/telegram"
	"github.com/human-agent65535/modemdeck/internal/telegramsettings"
)

const (
	botToken = "100001:abcdefghijklmnopqrstuvwxyz"
	botChat  = int64(10)
	botAdmin = int64(20)
)

// telegramServer answers one bot's requests as api.telegram.org does.
type telegramServer struct {
	server *httptest.Server
	token  string
	bot    telegram.BotAPI

	mu           sync.Mutex
	offline      bool
	updates      []telegram.Update
	nextUpdateID int64
	attempts     int
	chat         []string
	// onSend may answer the given attempt to send a message itself.
	onSend func(attempt int, response http.ResponseWriter, request *http.Request) (answered bool)
}

func newTelegramServer(t *testing.T, token string) *telegramServer {
	t.Helper()
	s := &telegramServer{token: token}
	s.server = httptest.NewTestServer(t, s)
	s.server.EnableHTTP2 = true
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
	bot, err := telegram.NewClient(token, telegram.ClientOptions{HTTPClient: s.server.Client()})
	if err != nil {
		t.Fatal(err)
	}
	s.bot = bot
	return s
}

func (s *telegramServer) disconnect() {
	s.mu.Lock()
	s.offline = true
	s.mu.Unlock()
	s.server.CloseClientConnections()
}

func (s *telegramServer) reconnect() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.offline = false
}

// queue adds updates that Telegram has numbered in order.
func (s *telegramServer) queue(updates ...telegram.Update) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.updates = append(s.updates, updates...)
	s.nextUpdateID = updates[len(updates)-1].UpdateID + 1
}

// received returns the messages in the chat and how often one was sent.
func (s *telegramServer) received() (chat []string, attempts int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.chat), s.attempts
}

func (s *telegramServer) ServeHTTP(response http.ResponseWriter, request *http.Request) {
	answer := func(result any) {
		_ = json.NewEncoder(response).Encode(map[string]any{"ok": true, "result": result})
	}
	switch path.Base(request.URL.Path) {
	case "getMe":
		id, _, _ := strings.Cut(s.token, ":")
		answer(map[string]any{"id": json.Number(id), "is_bot": true, "username": "fixture_bot"})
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
		if delay(request, time.Duration(query.Timeout)*time.Second) {
			answer([]telegram.Update{})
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
		if s.onSend != nil && s.onSend(attempt, response, request) {
			return
		}
		s.mu.Lock()
		s.chat = append(s.chat, message.Text)
		id := int64(len(s.chat))
		s.mu.Unlock()
		answer(telegram.Message{MessageID: id, Chat: telegram.Chat{ID: botChat}})
	}
}

// delay waits before an answer and reports whether the client still wants it.
func delay(request *http.Request, duration time.Duration) bool {
	select {
	case <-time.After(duration):
		return true
	case <-request.Context().Done():
		return false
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

// botSettings holds the enabled bots by unit ID.
type botSettings struct {
	mu      sync.Mutex
	enabled map[string]telegram.Config
	changes chan struct{}
}

func newBotSettings(tokens map[string]string) *botSettings {
	settings := &botSettings{enabled: make(map[string]telegram.Config), changes: make(chan struct{}, 1)}
	for unitID, token := range tokens {
		settings.enabled[unitID] = telegram.Config{
			Enabled:       true,
			BotToken:      token,
			ChatID:        botChat,
			AdminID:       botAdmin,
			LineScopeMode: "all",
			Notifications: telegram.NotificationConfig{IncomingSMS: true, MissedCalls: true},
		}
	}
	return settings
}

func (s *botSettings) List(context.Context) ([]telegramsettings.Unit, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var units []telegramsettings.Unit
	for unitID := range s.enabled {
		units = append(units, telegramsettings.Unit{ID: unitID, Enabled: true, EffectiveEnabled: true})
	}
	return units, nil
}

func (s *botSettings) RuntimeConfig(_ context.Context, unitID string) (telegram.Config, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.enabled[unitID], nil
}

func (s *botSettings) Changes() <-chan struct{} { return s.changes }

func (s *botSettings) disable(unitID string) {
	s.mu.Lock()
	delete(s.enabled, unitID)
	s.mu.Unlock()
	s.changes <- struct{}{}
}

// runBots runs the bots in the background until the test ends.
func runBots(t *testing.T, settings Settings, repository *store.Store, servers ...*telegramServer) {
	t.Helper()
	manager, err := New(settings, fakeCommunications{}, repository, Options{
		BotFactory: func(token string) (telegram.BotAPI, error) {
			for _, server := range servers {
				if server.token == token {
					return server.bot, nil
				}
			}
			return nil, errors.New("unknown bot token")
		},
	})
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

func TestBotAnswersAfterTelegramStartsNumberingLower(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		repository := newBotStore(t)
		createBot(t, repository, "unit-1")
		if err := repository.AdvanceTelegramOffset(t.Context(), "unit-1", 1000); err != nil {
			t.Fatal(err)
		}
		server := newTelegramServer(t, botToken)
		server.queue(helpCommand(5), helpCommand(6))
		runBots(t, newBotSettings(map[string]string{"unit-1": botToken}), repository, server)

		time.Sleep(10 * time.Second)
		answers, _ := server.received()
		if len(answers) != 2 || !strings.Contains(answers[0], "/list") || answers[0] != answers[1] {
			t.Fatalf("answers = %q, want the help text for both commands", answers)
		}
		if next, err := repository.TelegramNextOffset(t.Context(), "unit-1"); err != nil || next != 7 {
			t.Fatalf("position = %d, error = %v, want 7", next, err)
		}
	})
}

// The key that encrypts the tokens is kept outside the database, so a database
// restored without it holds tokens nobody can read.
func TestBotWhoseTokenCannotBeReadStopsAlone(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		const lostToken, newToken = "100002:abcdefghijklmnopqrstuvwxyz", "100002:zyxwvutsrqponmlkjihgfedcba"
		repository := newBotStore(t)
		owner, err := repository.CreateMember(t.Context(), store.CreateMemberInput{Username: "owner", PasswordHash: "hash"})
		if err != nil {
			t.Fatal(err)
		}
		settingsWithKey := func(key string) *telegramsettings.Service {
			box, err := secretbox.New([]byte(strings.Repeat(key, secretbox.KeySize)))
			if err != nil {
				t.Fatal(err)
			}
			settings, err := telegramsettings.New(repository, box)
			if err != nil {
				t.Fatal(err)
			}
			return settings
		}
		create := func(settings *telegramsettings.Service, token string) telegramsettings.Unit {
			unit, err := settings.Create(t.Context(), telegramsettings.CreateInput{
				DisplayName: token, Enabled: true, BotToken: token,
				ChatID: "10", AdminID: "20", AssignedUserID: owner.ID,
			})
			if err != nil {
				t.Fatal(err)
			}
			return unit
		}
		lost := create(settingsWithKey("a"), lostToken)
		settings := settingsWithKey("b")
		create(settings, botToken)

		working, repaired := newTelegramServer(t, botToken), newTelegramServer(t, newToken)
		working.queue(helpCommand(1))
		repaired.queue(helpCommand(1))
		runBots(t, settings, repository, working, repaired)
		time.Sleep(10 * time.Second)
		if answers, _ := working.received(); len(answers) != 1 {
			t.Fatalf("the other bot answered %q", answers)
		}
		if unit, err := repository.TelegramUnit(t.Context(), lost.ID); err != nil || unit.LastErrorClass == "" {
			t.Fatalf("bot with the lost token = %+v, %v, want an error on it", unit, err)
		}

		token := newToken
		if _, err := settings.Update(t.Context(), lost.ID, telegramsettings.UpdateInput{
			Revision: lost.Revision, DisplayName: "repaired", Enabled: true, BotToken: &token,
			ChatID: "10", AdminID: "20", AssignedUserID: owner.ID,
		}); err != nil {
			t.Fatal(err)
		}
		time.Sleep(10 * time.Second)
		if answers, _ := repaired.received(); len(answers) != 1 {
			t.Fatalf("the repaired bot answered %q", answers)
		}
	})
}
