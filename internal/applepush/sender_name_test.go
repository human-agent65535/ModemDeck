package applepush

import (
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/mobilepairing"
	"github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestNotificationsNameTheOtherPersonAsTheOwnerOfThePhoneSavedThem(t *testing.T) {
	const mom, bank = "+12025550106", "+12025550109"
	for _, test := range []struct {
		name, number string
		// savedAs is the name in the address book of each person, title what their phone must show.
		savedAs, title map[string]string
	}{
		{
			name: "two people saved the number", number: mom,
			savedAs: map[string]string{"child": "Mom", "tenant": "Ms. Lin"},
			title:   map[string]string{"child": "Mom", "tenant": "Ms. Lin", "guest": mom},
		},
		{
			name: "one person saved the number", number: bank,
			savedAs: map[string]string{"tenant": "Debt collector"},
			title:   map[string]string{"child": bank, "tenant": "Debt collector", "guest": bank},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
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
				ID:                  "endpoint-names",
				EquipmentIdentifier: "990000000000166",
				ICCID:               "8901000000000000166",
				IMSI:                "440500000000166",
			}
			snapshot := store.HardwareSnapshot{
				BootEpoch: "names", Revision: "line", ObservedAt: now, Lines: []store.HardwareLine{line},
			}
			result, err := repository.ApplyHardwareSnapshotWithResult(ctx, snapshot)
			if err != nil {
				t.Fatal(err)
			}

			owner := make(map[string]string) // Whose phone a push token belongs to.
			for index, person := range []string{"child", "tenant", "guest"} {
				member, err := repository.CreateMember(ctx, store.CreateMemberInput{
					Username:          person,
					PasswordHash:      "fixture-hash",
					IOSPairingEnabled: true,
					LineIDs:           []string{result.LineIDsByEndpoint[line.ID]},
				})
				if err != nil {
					t.Fatal(err)
				}
				if saved := test.savedAs[person]; saved != "" {
					own := auth.ContextWithPrincipal(ctx, auth.Principal{UserID: member.ID, Role: auth.RoleMember})
					if _, err := repository.CreateContact(own, store.ContactInput{
						DisplayName: saved,
						Phones:      []store.ContactPhoneInput{{Label: "mobile", Number: test.number, Primary: true}},
					}); err != nil {
						t.Fatal(err)
					}
				}
				digest := mobilepairing.TokenDigest{1, 6, byte(index + 1)}
				if _, err := repository.CreateIOSPairingCredential(ctx, member.ID, digest); err != nil {
					t.Fatal(err)
				}
				if _, err := repository.ConfirmIOSPairingCredential(ctx, digest, mobilepairing.DeviceInfo{Name: "iPhone"}); err != nil {
					t.Fatal(err)
				}
				registration := mobilepairing.PushRegistration{
					APNSToken:   strings.Repeat(fmt.Sprintf("0%d", index+1), 32),
					VoIPToken:   strings.Repeat(fmt.Sprintf("a%d", index+1), 32),
					Environment: "production",
					BundleID:    "com.example.modemdeck",
				}
				owner[registration.APNSToken], owner[registration.VoIPToken] = person, person
				if err := repository.UpdateIOSPushRegistration(ctx, digest, registration); err != nil {
					t.Fatal(err)
				}
			}
			snapshot.Revision = "message and call"
			snapshot.Messages = []store.HardwareMessage{{
				LineID: line.ID, EndpointMessageID: "message", Number: test.number, Text: "Call me back",
				Direction: "incoming", State: "received", Timestamp: now, ObservedAt: now,
			}}
			snapshot.Calls = []store.HardwareCall{{
				LineID: line.ID, AppID: "call", EndpointCallID: "endpoint-call", Number: test.number,
				Direction: "incoming", Phase: "ringing", ObservedAt: now,
			}}
			if _, err := repository.ApplyHardwareSnapshotWithResult(ctx, snapshot); err != nil {
				t.Fatal(err)
			}

			push := &fakePushSender{bundleID: "com.example.modemdeck"}
			runtime := testRuntime(t, repository, push, now.Add(time.Second))
			for _, kind := range []store.IOSPushTokenKind{store.IOSPushTokenAPNS, store.IOSPushTokenVoIP} {
				deliveries, err := repository.PendingApplePushDeliveries(ctx, kind, now.Add(time.Second), 10)
				if err != nil {
					t.Fatal(err)
				}
				for _, delivery := range deliveries {
					runtime.deliverOutboxEntry(ctx, delivery)
				}
			}
			messages, calls := make(map[string]string), make(map[string]string)
			for _, notification := range push.sent() {
				raw, err := json.Marshal(notification.Payload)
				if err != nil {
					t.Fatal(err)
				}
				var payload struct {
					APS struct {
						Alert struct{ Title string } `json:"alert"`
					} `json:"aps"`
					Call struct {
						DisplayName string `json:"display_name"`
					} `json:"modemdeck_call"`
				}
				if err := json.Unmarshal(raw, &payload); err != nil {
					t.Fatal(err)
				}
				if notification.PushType == PushTypeVoIP {
					calls[owner[notification.DeviceToken]] = payload.Call.DisplayName
				} else {
					messages[owner[notification.DeviceToken]] = payload.APS.Alert.Title
				}
			}
			if !maps.Equal(messages, test.title) {
				t.Errorf("the message is announced as from %v, want %v", messages, test.title)
			}
			if !maps.Equal(calls, test.title) {
				t.Errorf("the call is announced as from %v, want %v", calls, test.title)
			}
		})
	}
}
