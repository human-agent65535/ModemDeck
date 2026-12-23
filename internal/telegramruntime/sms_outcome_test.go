package telegramruntime

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/agentclient"
	"github.com/human-agent65535/modemdeck/internal/communication"
	"github.com/human-agent65535/modemdeck/internal/messageevents"
	platformdb "github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
	"github.com/human-agent65535/modemdeck/internal/telegram"
)

type smsAgent struct {
	communication.Agent
	accept   bool
	refusal  error
	requests []agentclient.SendMessageRequest
}

func (*smsAgent) Health(context.Context) (agentclient.Health, error) {
	return agentclient.Health{
		Status: "ok", APIVersion: agentclient.APIVersion, AgentVersion: "test",
		Provider: agentclient.ProviderHealth{Name: "test", Available: true, BootEpoch: "boot-1"},
	}, nil
}

func (*smsAgent) Snapshot(context.Context) (agentclient.Snapshot, error) {
	return agentclient.Snapshot{
		Revision: "snapshot-1", ObservedAt: time.Now().UTC(),
		Lines: []agentclient.Line{{
			ID: "line-1", State: "registered", EquipmentIdentifier: "990000000000001",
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
	db, err := platformdb.Open(ctx, platformdb.Config{TargetPath: filepath.Join(t.TempDir(), "bot.db")})
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	repository, err := store.New(db)
	if err != nil {
		t.Fatal(err)
	}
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
		Enabled: true, BotToken: "100001:abcdefghijklmnopqrstuvwxyz", ChatID: 42, AdminID: 7, LineScopeMode: "all",
	}, telegram.Dependencies{
		Bot: bot, Lines: runtime, SMS: runtime, Calls: runtime, SMSSender: runtime,
		Replies: runtime, Read: runtime, CallRead: runtime,
	})
	if err != nil {
		t.Fatal(err)
	}
	update := telegram.Update{UpdateID: 9, Message: &telegram.Message{
		MessageID: 1, Chat: telegram.Chat{ID: 42}, From: &telegram.BotUser{ID: 7},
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
