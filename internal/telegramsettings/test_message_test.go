package telegramsettings

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/human-agent65535/modemdeck/internal/telegram"
)

func TestTestMessageReachesTheChatOrSaysWhyNot(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name string
		// The answers are those that https://core.telegram.org/bots/api gives.
		status int
		answer string
		want   ErrorCode
		field  string
	}{
		{"delivered", 200, `{"ok":true,"result":{"message_id":7,"chat":{"id":-100123},"date":1}}`, "", ""},
		{"revoked token", 401, `{"ok":false,"error_code":401,"description":"Unauthorized"}`, CodeTokenInvalid, "bot_token"},
		{"token of no bot", 404, `{"ok":false,"error_code":404,"description":"Not Found"}`, CodeTokenInvalid, "bot_token"},
		{"never started", 403, `{"ok":false,"error_code":403,"description":"Forbidden: bot can't initiate conversation with a user"}`, CodeChatNotStarted, "chat_id"},
		{"blocked", 403, `{"ok":false,"error_code":403,"description":"Forbidden: bot was blocked by the user"}`, CodeChatNotStarted, "chat_id"},
		{"wrong chat", 400, `{"ok":false,"error_code":400,"description":"Bad Request: chat not found"}`, CodeChatNotFound, "chat_id"},
		{"too many messages", 429, `{"ok":false,"error_code":429,"description":"Too Many Requests: retry after 5","parameters":{"retry_after":5}}`, CodeUnreachable, ""},
		{"Telegram is down", 502, `<html>502 Bad Gateway</html>`, CodeUnreachable, ""},
		{"a page in between", 200, `<html>Please sign in to the hotel network</html>`, CodeUnreachable, ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			var chat, text string
			server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
				var message struct {
					ChatID json.Number `json:"chat_id"`
					Text   string      `json:"text"`
				}
				if request.URL.Path != "/bot"+testBotToken+"/sendMessage" || json.NewDecoder(request.Body).Decode(&message) != nil {
					t.Errorf("unexpected request for %s", request.URL.Path)
				}
				chat, text = message.ChatID.String(), message.Text
				response.WriteHeader(test.status)
				_, _ = io.WriteString(response, test.answer)
			}))
			defer server.Close()
			service := newTestService(t)
			service.useTelegramAt(server.URL)
			unit, err := service.Create(t.Context(), CreateInput{
				DisplayName: "Not switched on yet", BotToken: testBotToken, ChatID: "-100123", AssignedUserID: testOwnerUserID,
			})
			if err != nil {
				t.Fatal(err)
			}

			err = service.SendTestMessage(t.Context(), unit.ID)
			if chat != "-100123" || !strings.Contains(text, "ModemDeck") {
				t.Fatalf("Telegram got %q for chat %q", text, chat)
			}
			requireTestError(t, err, test.want, test.field)
		})
	}
}

func TestTestMessageSaysThatTelegramCannotBeReached(t *testing.T) {
	t.Parallel()
	server := httptest.NewServer(http.NotFoundHandler())
	server.Close()
	service := newTestService(t)
	service.useTelegramAt(server.URL)
	unit, err := service.Create(t.Context(), CreateInput{
		DisplayName: "Offline", BotToken: testBotToken, ChatID: "42", AssignedUserID: testOwnerUserID,
	})
	if err != nil {
		t.Fatal(err)
	}
	requireTestError(t, service.SendTestMessage(t.Context(), unit.ID), CodeUnreachable, "")
}

func TestTestMessageNeedsATokenAndAChat(t *testing.T) {
	t.Parallel()
	service := newTestService(t)
	service.newBot = func(string) (telegram.BotAPI, error) {
		t.Error("Telegram was asked without a token and a chat")
		return nil, errors.New("not reached")
	}
	for name, test := range map[string]struct {
		input CreateInput
		want  ErrorCode
		field string
	}{
		"no token": {CreateInput{ChatID: "42"}, CodeTokenInvalid, "bot_token"},
		"no chat":  {CreateInput{BotToken: testBotToken}, CodeChatNotFound, "chat_id"},
	} {
		test.input.DisplayName, test.input.AssignedUserID = name, testOwnerUserID
		unit, err := service.Create(t.Context(), test.input)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		requireTestError(t, service.SendTestMessage(t.Context(), unit.ID), test.want, test.field)
	}
	requireTestError(t, service.SendTestMessage(t.Context(), "telegram_unknown"), CodeNotFound, "")
}

func (s *Service) useTelegramAt(url string) {
	s.newBot = func(token string) (telegram.BotAPI, error) {
		return telegram.NewClient(token, telegram.ClientOptions{BaseURL: url})
	}
}

func requireTestError(t *testing.T, err error, code ErrorCode, field string) {
	t.Helper()
	if code == "" {
		if err != nil {
			t.Fatalf("SendTestMessage() error = %v", err)
		}
		return
	}
	var settingsError *Error
	if !errors.As(err, &settingsError) || settingsError.Code != code || settingsError.Field != field {
		t.Fatalf("SendTestMessage() error = %#v, want %s for field %q", err, code, field)
	}
	if strings.Contains(err.Error(), testBotToken) {
		t.Fatalf("error shows the token: %v", err)
	}
}
