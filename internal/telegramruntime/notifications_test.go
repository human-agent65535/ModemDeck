package telegramruntime

import (
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/human-agent65535/modemdeck/internal/store"
)

// receiveSMS stores messages that arrived on a line, in order.
func receiveSMS(t *testing.T, repository *store.Store, texts ...string) {
	t.Helper()
	line := store.HardwareLine{
		ID:                  "endpoint-1",
		EquipmentIdentifier: "990000000000001",
		ICCID:               "8901000000000000001",
		IMSI:                "440500000000001",
	}
	if err := repository.ApplyHardwareSnapshot(t.Context(), store.HardwareSnapshot{
		BootEpoch:  "boot-1",
		Revision:   "line-1",
		ObservedAt: time.Now(),
		Lines:      []store.HardwareLine{line},
	}); err != nil {
		t.Fatal(err)
	}
	for index, text := range texts {
		if _, _, err := repository.UpsertHardwareMessage(t.Context(), store.HardwareMessage{
			LineID:            line.ID,
			EndpointMessageID: fmt.Sprintf("message-%d", index),
			Number:            "+818012345678",
			Text:              text,
			Direction:         "incoming",
			State:             "received",
			Timestamp:         time.Now(),
			ObservedAt:        time.Now(),
		}); err != nil {
			t.Fatal(err)
		}
	}
}

// requireChat checks that the chat shows one notification for each text, in
// order, and nothing else.
func requireChat(t *testing.T, server *telegramServer, texts ...string) {
	t.Helper()
	chat, _ := server.received()
	matches := len(chat) == len(texts)
	for index := 0; matches && index < len(texts); index++ {
		matches = strings.Contains(chat[index], texts[index])
	}
	if !matches {
		t.Fatalf("chat = %q, want notifications of %q", chat, texts)
	}
}

func TestNotificationsWaitOutARateLimit(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		repository := newBotStore(t)
		createBot(t, repository, "unit-1")
		receiveSMS(t, repository, "first", "second", "third")
		server := newTelegramServer(t, botToken)
		start := time.Now()
		server.onSend = func(_ int, response http.ResponseWriter, _ *http.Request) bool {
			if time.Since(start) > 40*time.Second {
				return false
			}
			response.WriteHeader(http.StatusTooManyRequests)
			_, _ = io.WriteString(response, `{"ok":false,"error_code":429,"description":"Too Many Requests: retry after 40","parameters":{"retry_after":40}}`)
			return true
		}
		runBots(t, newBotSettings(map[string]string{"unit-1": botToken}), repository, server)

		time.Sleep(time.Minute)
		requireChat(t, server, "first", "second", "third")
		if _, attempts := server.received(); attempts != 4 {
			t.Fatalf("sent %d times, want one refused attempt and three messages", attempts)
		}
	})
}

func TestNotificationsWaitForTelegramToWorkAgain(t *testing.T) {
	t.Parallel()
	for name, answer := range map[string]string{
		"the Bot API fails":           `{"ok":false,"error_code":502,"description":"Bad Gateway"}`,
		"the gateway before it fails": "<html><h1>502 Bad Gateway</h1></html>",
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				repository := newBotStore(t)
				createBot(t, repository, "unit-1")
				receiveSMS(t, repository, "first", "second", "third")
				server := newTelegramServer(t, botToken)
				start := time.Now()
				server.onSend = func(_ int, response http.ResponseWriter, _ *http.Request) bool {
					if time.Since(start) > 30*time.Second {
						return false
					}
					response.WriteHeader(http.StatusBadGateway)
					_, _ = io.WriteString(response, answer)
					return true
				}
				runBots(t, newBotSettings(map[string]string{"unit-1": botToken}), repository, server)

				time.Sleep(time.Minute)
				requireChat(t, server, "first", "second", "third")
			})
		})
	}
}

func TestNotificationsArriveOnceTheNetworkIsBack(t *testing.T) {
	t.Parallel()
	for _, outage := range []time.Duration{10 * time.Second, 10 * time.Minute} {
		t.Run(outage.String(), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				repository := newBotStore(t)
				createBot(t, repository, "unit-1")
				server := newTelegramServer(t, botToken)
				runBots(t, newBotSettings(map[string]string{"unit-1": botToken}), repository, server)
				time.Sleep(time.Minute)

				server.disconnect()
				receiveSMS(t, repository, "first", "second", "third")
				time.Sleep(outage)
				server.reconnect()
				time.Sleep(6 * time.Minute)
				requireChat(t, server, "first", "second", "third")
			})
		})
	}
}

func TestNotificationIsNotRepeatedWhenTelegramMayHaveIt(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		repository := newBotStore(t)
		createBot(t, repository, "unit-1")
		receiveSMS(t, repository, "first", "second")
		server := newTelegramServer(t, botToken)
		server.onSend = func(attempt int, _ http.ResponseWriter, _ *http.Request) bool {
			if attempt == 1 {
				panic(http.ErrAbortHandler) // The connection breaks before the answer.
			}
			return false
		}
		runBots(t, newBotSettings(map[string]string{"unit-1": botToken}), repository, server)

		time.Sleep(time.Minute)
		requireChat(t, server, "second")
		if _, attempts := server.received(); attempts != 2 {
			t.Fatalf("sent %d times, want once for each message", attempts)
		}
	})
}

func TestDisabledBotSendsNothingMore(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		repository := newBotStore(t)
		createBot(t, repository, "unit-1")
		receiveSMS(t, repository, "first", "second", "third")
		settings := newBotSettings(map[string]string{"unit-1": botToken})
		server := newTelegramServer(t, botToken)
		server.onSend = func(attempt int, _ http.ResponseWriter, request *http.Request) bool {
			if attempt == 1 {
				settings.disable("unit-1")
			}
			return !delay(request, 3*time.Second)
		}
		runBots(t, settings, repository, server)

		time.Sleep(time.Minute)
		requireChat(t, server, "first")
	})
}

func TestBotsDoNotWaitForEachOther(t *testing.T) {
	t.Parallel()
	synctest.Test(t, func(t *testing.T) {
		const slowToken, unreachableToken = "100002:abcdefghijklmnopqrstuvwxyz", "100003:abcdefghijklmnopqrstuvwxyz"
		repository := newBotStore(t)
		for _, unitID := range []string{"a-slow", "b-unreachable", "c-working"} {
			createBot(t, repository, unitID)
		}
		receiveSMS(t, repository, "first", "second")
		slow, unreachable, working := newTelegramServer(t, slowToken), newTelegramServer(t, unreachableToken), newTelegramServer(t, botToken)
		slow.onSend = func(_ int, _ http.ResponseWriter, request *http.Request) bool {
			return !delay(request, 8*time.Second)
		}
		unreachable.disconnect()
		runBots(t, newBotSettings(map[string]string{
			"a-slow": slowToken, "b-unreachable": unreachableToken, "c-working": botToken,
		}), repository, slow, unreachable, working)

		time.Sleep(4 * time.Second)
		requireChat(t, working, "first", "second")
		unreachable.reconnect()
		time.Sleep(time.Minute)
		requireChat(t, slow, "first", "second")
		requireChat(t, unreachable, "first", "second")
	})
}
