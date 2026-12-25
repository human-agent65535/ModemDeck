package applepush

import (
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/mobilepairing"
	"github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestMessageAlertIsTitledWithTheNameEachPersonSavedForTheSender(t *testing.T) {
	ctx := context.Background()
	now := time.Now().UTC()
	db, err := database.Open(ctx, database.Config{TargetPath: filepath.Join(t.TempDir(), "modemdeck.db")})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	repository, err := store.New(db)
	if err != nil {
		t.Fatal(err)
	}
	line := store.HardwareLine{
		ID:                  "endpoint-sender-name",
		EquipmentIdentifier: "990000000000166",
		ICCID:               "8901000000000000166",
		IMSI:                "440500000000166",
	}
	snapshot, err := repository.ApplyHardwareSnapshotWithResult(ctx, store.HardwareSnapshot{
		BootEpoch:  "sender-name",
		Revision:   "sender-name-line",
		ObservedAt: now,
		Lines:      []store.HardwareLine{line},
	})
	if err != nil {
		t.Fatal(err)
	}

	const sender = "+12025550106"
	// What each person's phone must show, by the push token of that phone.
	want := make(map[string]string)
	for index, person := range []struct{ username, savedAs, title string }{
		{"child", "Mom", "Mom"},
		{"tenant", "Ms. Lin", "Ms. Lin"},
		{"stranger", "", sender},
	} {
		member, err := repository.CreateMember(ctx, store.CreateMemberInput{
			Username:          person.username,
			PasswordHash:      "fixture-hash",
			IOSPairingEnabled: true,
			LineIDs:           []string{snapshot.LineIDsByEndpoint[line.ID]},
		})
		if err != nil {
			t.Fatal(err)
		}
		if person.savedAs != "" {
			own := auth.ContextWithPrincipal(ctx, auth.Principal{UserID: member.ID, Role: "member"})
			if _, err := repository.CreateContact(own, store.ContactInput{
				DisplayName: person.savedAs,
				Phones:      []store.ContactPhoneInput{{Label: "mobile", Number: "+1 202 555 0106", Primary: true}},
			}); err != nil {
				t.Fatal(err)
			}
		}
		digest := mobilepairing.TokenDigest{1, 6, byte(index + 1)}
		token := strings.Repeat("0"+string(rune('1'+index)), 32)
		want[token] = person.title
		if _, err := repository.CreateIOSPairingCredential(ctx, member.ID, digest); err != nil {
			t.Fatal(err)
		}
		if _, err := repository.ConfirmIOSPairingCredential(ctx, digest, mobilepairing.DeviceInfo{Name: "iPhone"}); err != nil {
			t.Fatal(err)
		}
		if err := repository.UpdateIOSPushRegistration(ctx, digest, mobilepairing.PushRegistration{
			APNSToken:   token,
			VoIPToken:   strings.Repeat("a"+string(rune('1'+index)), 32),
			Environment: "production",
			BundleID:    "com.example.modemdeck",
		}); err != nil {
			t.Fatal(err)
		}
	}
	if _, _, err := repository.UpsertHardwareMessage(ctx, store.HardwareMessage{
		LineID:            line.ID,
		EndpointMessageID: "sender-name-1",
		Number:            sender,
		Text:              "I am downstairs",
		Direction:         "incoming",
		State:             "received",
		Timestamp:         now,
		ObservedAt:        now,
	}); err != nil {
		t.Fatal(err)
	}

	push := &fakePushSender{bundleID: "com.example.modemdeck"}
	runtime := testRuntime(t, repository, push, now.Add(time.Second))
	deliveries, err := repository.PendingApplePushDeliveries(ctx, store.IOSPushTokenAPNS, now.Add(time.Second), 10)
	if err != nil {
		t.Fatal(err)
	}
	for _, delivery := range deliveries {
		runtime.deliverOutboxEntry(ctx, delivery)
	}

	got := make(map[string]string)
	for _, notification := range push.sent() {
		raw, err := json.Marshal(notification.Payload)
		if err != nil {
			t.Fatal(err)
		}
		var payload struct {
			APS struct {
				Alert struct{ Title, Body string } `json:"alert"`
			} `json:"aps"`
		}
		if err := json.Unmarshal(raw, &payload); err != nil {
			t.Fatal(err)
		}
		if payload.APS.Alert.Body != "I am downstairs" {
			t.Fatalf("alert body = %q", payload.APS.Alert.Body)
		}
		got[notification.DeviceToken] = payload.APS.Alert.Title
	}
	for token, title := range want {
		if got[token] != title {
			t.Errorf("phone %s… shows %q as the sender, want %q (all: %v)", token[:4], got[token], title, got)
		}
	}
}
