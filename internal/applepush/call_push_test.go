package applepush

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/human-agent65535/modemdeck/internal/callevents"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestIncomingCallPushWaitsForNoOtherPush(t *testing.T) {
	for _, test := range []struct {
		name  string
		under func(*slowApple)
	}{
		{name: "messages are waiting", under: func(apple *slowApple) {
			apple.receiveMessages(4)
		}},
		{name: "the previous call is still being announced", under: func(apple *slowApple) {
			apple.ring("call-previous")
		}},
		{name: "the previous call is still being ended", under: func(apple *slowApple) {
			apple.ring("call-previous")
			time.Sleep(20 * time.Second)
			apple.calls.Publish(callevents.Event{Kind: callevents.KindTerminal, CallID: "call-previous"})
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				apple := newSlowApple(t)
				test.under(apple)
				synctest.Wait()

				apple.ring("call-example")
				time.Sleep(time.Second)
				reached := apple.phonesRungFor("call-example")
				if len(reached) != len(slowApplePhones) {
					t.Fatalf("a second after the call arrived, Apple had its push for %v, want %v", reached, slowApplePhones)
				}
			})
		})
	}
}

func TestIncomingCallPushIsSentAgainAfterAppleRefusedIt(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		apple := newSlowApple(t)
		apple.answer = func(push int) error {
			if push == 1 {
				return &ResponseError{StatusCode: http.StatusServiceUnavailable}
			}
			return nil
		}
		apple.ring("call-example")
		time.Sleep(15 * time.Second)
		if reached := apple.phonesRungFor("call-example"); len(reached) != len(slowApplePhones)+1 {
			t.Fatalf("pushes for the call = %v, want one more than %v", reached, slowApplePhones)
		}
	})
}

var slowApplePhones = []string{"ios-phone", "ios-tablet", "ios-spare"}

// slowApple runs the push service against an Apple that takes five seconds to
// answer each push.
type slowApple struct {
	fakePushSender
	repository *fakePushRepository
	messages   *messageevents.Buffer
	calls      *callevents.Buffer
	answer     func(push int) error
}

func newSlowApple(t *testing.T) *slowApple {
	t.Helper()
	apple := &slowApple{
		fakePushSender: fakePushSender{bundleID: "com.example.modemdeck"},
		repository:     newFakePushRepository(),
		messages:       messageevents.NewBuffer(8),
		calls:          callevents.NewBuffer(8),
		answer:         func(int) error { return nil },
	}
	runtime, err := NewRuntime(apple.repository, apple, apple.messages, apple.calls, Options{
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
	})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	ready := make(chan struct{})
	go func() {
		defer close(done)
		runtime.RunReady(ctx, ready)
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	<-ready
	return apple
}

func (apple *slowApple) Send(ctx context.Context, notification Notification) error {
	_ = apple.fakePushSender.Send(ctx, notification)
	push := len(apple.sent())
	select {
	case <-time.After(5 * time.Second):
		return apple.answer(push)
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (apple *slowApple) receiveMessages(count int) {
	for index := range count {
		message := exampleDelivery(time.Now(), store.NotificationIncomingSMS, store.IOSPushTokenAPNS)
		message.EventKey = fmt.Sprintf("sms:%d", index)
		apple.repository.add(message, store.NotificationPending, time.Now())
	}
	apple.messages.Publish(messageevents.IncomingSMS{MessageID: "0"})
}

func (apple *slowApple) ring(callID string) {
	for index, phone := range slowApplePhones {
		call := exampleDelivery(time.Now(), store.NotificationIncomingCall, store.IOSPushTokenVoIP)
		call.EventKey = "incoming-call:" + callID
		call.ResourceID = callID
		call.CredentialID = phone
		call.DeviceToken = strings.Repeat(fmt.Sprintf("%02d", index), 32)
		call.ExpiresAt = time.Now().Add(30 * time.Second)
		apple.repository.add(call, store.NotificationPending, time.Now())
	}
	apple.calls.Publish(callevents.Event{Kind: callevents.KindIncoming, CallID: callID})
}

func (apple *slowApple) phonesRungFor(callID string) []string {
	var phones []string
	for _, notification := range apple.sent() {
		payload, _ := json.Marshal(notification.Payload)
		if !strings.Contains(string(payload), `"event":"incoming","call_id":"`+callID+`"`) {
			continue
		}
		for index, phone := range slowApplePhones {
			if notification.DeviceToken == strings.Repeat(fmt.Sprintf("%02d", index), 32) {
				phones = append(phones, phone)
			}
		}
	}
	return phones
}
