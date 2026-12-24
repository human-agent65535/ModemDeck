package telegramruntime

import (
	"cmp"
	"context"
	"errors"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/agentclient"
	"github.com/human-agent65535/modemdeck/internal/communication"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	"github.com/human-agent65535/modemdeck/internal/telegram"
)

type smsAgent struct {
	communication.Agent
	accept       bool
	refusal      error
	state        string
	registration string
	requests     []agentclient.SendMessageRequest
}

func (*smsAgent) Health(context.Context) (agentclient.Health, error) {
	return agentclient.Health{
		Status: "ok", APIVersion: agentclient.APIVersion, AgentVersion: "test",
		Provider: agentclient.ProviderHealth{Name: "test", Available: true, BootEpoch: "boot-1"},
	}, nil
}

func (a *smsAgent) Snapshot(context.Context) (agentclient.Snapshot, error) {
	return agentclient.Snapshot{
		Revision: "snapshot-1", ObservedAt: time.Now().UTC(),
		Lines: []agentclient.Line{{
			ID: "line-1", State: cmp.Or(a.state, "registered"), EquipmentIdentifier: "990000000000001",
			RegistrationStateKnown: a.registration != "", RegistrationState: a.registration,
			SIMIdentifier: "8901000000000000001", IMSI: "440500000000001",
			Capabilities: agentclient.LineCapabilities{MessagingInterface: true, SendMessage: true},
		}},
	}, nil
}

func (a *smsAgent) SendMessage(_ context.Context, request agentclient.SendMessageRequest) (agentclient.CommandReceipt, error) {
	a.requests = append(a.requests, request)
	if a.accept {
		return agentclient.CommandReceipt{RequestID: request.RequestID, ResourceID: "message-1"}, nil
	}
	return agentclient.CommandReceipt{}, a.refusal
}

type replyRecorder struct {
	telegram.BotAPI
	replies []string
}

func (r *replyRecorder) SendMessage(_ context.Context, request telegram.SendMessageRequest) (telegram.Message, error) {
	r.replies = append(r.replies, request.Text)
	return telegram.Message{MessageID: 1, Chat: telegram.Chat{ID: request.ChatID}}, nil
}

// replyThroughBot handles one /reply command twice, as Telegram delivers it
// again when the server restarts before it has recorded its position.
func replyThroughBot(t *testing.T, agent *smsAgent) []string {
	t.Helper()
	ctx := context.Background()
	repository := newBotStore(t)
	communications, err := communication.New(agent, repository, messageevents.NewBuffer(8))
	if err != nil {
		t.Fatal(err)
	}
	status, err := communications.Status(ctx)
	if err != nil || len(status.Lines) != 1 {
		t.Fatalf("live status = %+v, error = %v", status, err)
	}
	bot := &replyRecorder{}
	runtime := adapters{communications: communications, repository: repository}
	service, err := telegram.NewService(telegram.Config{
		Enabled: true, BotToken: botToken, ChatID: botChat, AdminID: botAdmin, LineScopeMode: "all",
	}, telegram.Dependencies{
		Bot: bot, Lines: runtime, SMS: runtime, Calls: runtime, SMSSender: runtime,
		Replies: runtime, Read: runtime, CallRead: runtime,
	})
	if err != nil {
		t.Fatal(err)
	}
	update := telegram.Update{UpdateID: 9, Message: &telegram.Message{
		MessageID: 1, Chat: telegram.Chat{ID: botChat}, From: &telegram.BotUser{ID: botAdmin},
		Text: "/reply " + status.Lines[0].ID + " +818012345678 see you at seven",
	}}
	for range 2 {
		if err := service.HandleUpdate(ctx, update); err != nil {
			t.Fatal(err)
		}
	}
	return bot.replies
}

func TestBotSendsAnSMSOnce(t *testing.T) {
	agent := &smsAgent{accept: true}
	replies := replyThroughBot(t, agent)

	if len(agent.requests) != 1 || agent.requests[0].Number != "+818012345678" || agent.requests[0].Text != "see you at seven" {
		t.Fatalf("messages given to the modem = %+v, want one with the text of the command", agent.requests)
	}
	const want = "短信已提交发送：+818012345678"
	if len(replies) != 2 || replies[0] != want || replies[1] != want {
		t.Fatalf("replies = %q, want %q twice", replies, want)
	}
}

// The state of a modem also tells what its mobile data does, which the state of
// its registration does not.
func TestBotSendsOnALineThatIsRegistered(t *testing.T) {
	for _, test := range []struct {
		state, registration string
		want                int
	}{
		{"connecting", "home", 1},
		{"disconnecting", "roaming", 1},
		{"connected", "roaming", 1},
		{"searching", "searching", 0},
		{"enabled", "emergency-only", 0},
	} {
		t.Run(test.state+" "+test.registration, func(t *testing.T) {
			agent := &smsAgent{accept: true, state: test.state, registration: test.registration}
			replies := replyThroughBot(t, agent)
			if len(agent.requests) != test.want {
				t.Fatalf("messages given to the modem = %d, want %d; replies %q", len(agent.requests), test.want, replies)
			}
		})
	}
}

func TestBotTellsAnUnsentSMSFromOneThatMayHaveBeenSent(t *testing.T) {
	const (
		unsent  = "操作失败，请稍后重试。"
		unknown = "不确定短信是否已发出。请稍后用 /sms 查看，确认没有发出再重发。"
	)
	for _, test := range []struct {
		name    string
		refusal error
		want    string
	}{
		{"refused before sending", &agentclient.OperationError{Status: 503, Code: "unavailable", Outcome: agentclient.MessageNotSent}, unsent},
		{"no answer from the modem", &agentclient.OperationError{Status: 503, Code: "unavailable", Outcome: "unknown"}, unknown},
		{"connection to the modem service lost", errors.New("connection reset"), unknown},
		{"unusable answer from the modem service", nil, unknown},
	} {
		t.Run(test.name, func(t *testing.T) {
			agent := &smsAgent{refusal: test.refusal}
			replies := replyThroughBot(t, agent)
			if len(agent.requests) != 1 {
				t.Fatalf("messages given to the modem = %d, want 1", len(agent.requests))
			}
			if len(replies) != 2 || replies[0] != test.want || replies[1] != test.want {
				t.Fatalf("replies = %q, want %q twice", replies, test.want)
			}
		})
	}
}
