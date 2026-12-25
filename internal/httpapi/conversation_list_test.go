package httpapi

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/human-agent65535/modemdeck/internal/auth"
	platformdb "github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
)

// household is a server with two lines and a member who may use only the first.
type household struct {
	api             *API
	repository      *store.Store
	shared, private store.HardwareLine
	sharedID        string
	revision        int
}

func newHousehold(t *testing.T) *household {
	t.Helper()
	ctx := context.Background()
	db, err := platformdb.Open(ctx, platformdb.Config{TargetPath: filepath.Join(t.TempDir(), "household.db")})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	repository, err := store.New(db)
	if err != nil {
		t.Fatal(err)
	}
	home := &household{
		repository: repository,
		shared:     store.HardwareLine{ID: "endpoint-shared", EquipmentIdentifier: "990000000000001", ICCID: "8901000000000000001", IMSI: "440500000000001"},
		private:    store.HardwareLine{ID: "endpoint-private", EquipmentIdentifier: "990000000000002", ICCID: "8901000000000000002", IMSI: "440500000000002"},
	}
	home.sharedID = home.sync(t, store.HardwareSnapshot{}).LineIDsByEndpoint[home.shared.ID]
	member, err := repository.CreateMember(ctx, store.CreateMemberInput{
		Username: "member", PasswordHash: "fixture-hash", LineIDs: []string{home.sharedID},
	})
	if err != nil {
		t.Fatal(err)
	}
	home.api, err = New(repository, Options{testPrincipal: auth.Principal{
		UserID: member.ID, Username: "member", Role: auth.RoleMember, AllowedLineIDs: []string{home.sharedID},
	}})
	if err != nil {
		t.Fatal(err)
	}
	return home
}

func (home *household) sync(t *testing.T, snapshot store.HardwareSnapshot) store.HardwareSnapshotResult {
	t.Helper()
	home.revision++
	snapshot.BootEpoch = "household"
	snapshot.Revision = fmt.Sprintf("household-%d", home.revision)
	snapshot.ObservedAt = time.Now().UTC()
	snapshot.Lines = []store.HardwareLine{home.shared, home.private}
	result, err := home.repository.ApplyHardwareSnapshotWithResult(context.Background(), snapshot)
	if err != nil {
		t.Fatal(err)
	}
	return result
}

func (home *household) get(t *testing.T, path string, body any) {
	t.Helper()
	response := httptest.NewRecorder()
	home.api.ServeHTTP(response, httptest.NewRequest(http.MethodGet, path, nil))
	if response.Code != http.StatusOK {
		t.Fatalf("GET %s = %d, %s", path, response.Code, response.Body)
	}
	if err := json.Unmarshal(response.Body.Bytes(), body); err != nil {
		t.Fatalf("GET %s: %v", path, err)
	}
}

func (home *household) send(t *testing.T, method, path, body string) {
	t.Helper()
	request := httptest.NewRequest(method, path, strings.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()
	home.api.ServeHTTP(response, request)
	if response.Code >= http.StatusBadRequest {
		t.Fatalf("%s %s = %d, %s", method, path, response.Code, response.Body)
	}
}

func TestConversationListTellsThatTheLastMessageWasNotDelivered(t *testing.T) {
	t.Parallel()
	home := newHousehold(t)
	const landlord = "+12025550106"
	sent := time.Now().UTC().Add(-time.Hour)
	message := func(id, direction, text string, at time.Time) store.HardwareMessage {
		return store.HardwareMessage{
			LineID: home.shared.ID, EndpointMessageID: id, Number: landlord, Text: text,
			Direction: direction, Timestamp: at, ObservedAt: at,
		}
	}
	status := func() string {
		t.Helper()
		var list struct {
			Threads []struct {
				LastContent        string  `json:"last_content"`
				LastDeliveryStatus *string `json:"last_delivery_status"`
			} `json:"threads"`
		}
		home.get(t, "/api/v1/messages/threads", &list)
		if len(list.Threads) != 1 || list.Threads[0].LastDeliveryStatus == nil {
			t.Fatalf("threads = %+v, want one with its delivery status", list.Threads)
		}
		return list.Threads[0].LastContent + ": " + *list.Threads[0].LastDeliveryStatus
	}

	rent := message("rent", "outgoing", "The rent is on its way", sent)
	rent.DeliveryStatus = store.MessageDeliverySubmitted
	rent.DeliveryReportRequested, rent.DeliveryReportTrackable = true, true
	rent.MessageReference, rent.MessageReferenceKnown = 7, true
	home.sync(t, store.HardwareSnapshot{Messages: []store.HardwareMessage{rent}})
	if got, want := status(), "The rent is on its way: submitted"; got != want {
		t.Fatalf("list shows %q, want %q", got, want)
	}

	home.sync(t, store.HardwareSnapshot{DeliveryReports: []store.HardwareMessageDeliveryReport{{
		EndpointReportID: "rent-refused", LineID: home.shared.ID, Number: landlord,
		MessageReference: 7, MessageReferenceKnown: true, DeliveryState: 0x40, DeliveryStateKnown: true,
		Timestamp: sent.Add(time.Minute), ObservedAt: sent.Add(time.Minute),
	}}})
	if got, want := status(), "The rent is on its way: failed"; got != want {
		t.Fatalf("list shows %q, want %q", got, want)
	}

	home.sync(t, store.HardwareSnapshot{Messages: []store.HardwareMessage{
		message("reminder", "incoming", "Where is the rent?", sent.Add(2*time.Minute)),
	}})
	if got, want := status(), "Where is the rent?: "; got != want {
		t.Fatalf("list shows %q, want %q", got, want)
	}
}
