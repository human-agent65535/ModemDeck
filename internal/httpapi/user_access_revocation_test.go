package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/calllease"
	"github.com/human-agent65535/modemdeck/internal/mobilepairing"
	platformdb "github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"
)

func TestAccessReductionClosesExistingMedia(t *testing.T) {
	for _, tc := range []struct {
		name, body  string
		wantRevoked bool
	}{
		{"disable pairing", `{"username":"alice","enabled":true,"ios_pairing_enabled":false,"line_ids":["line-1"],"revision":1}`, true},
		{"remove line", `{"username":"alice","enabled":true,"ios_pairing_enabled":true,"line_ids":[],"revision":1}`, true},
		{"rename only", `{"username":"alice2","enabled":true,"ios_pairing_enabled":true,"line_ids":["line-1"],"revision":1}`, false},
		{"add line", `{"username":"alice","enabled":true,"ios_pairing_enabled":true,"line_ids":["line-1","line-2"],"revision":1}`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			repository := &fakeUserRepository{fakeRepository: &fakeRepository{}, users: []store.User{{ID: "member-1", Username: "alice", Role: auth.RoleMember, Enabled: true, IOSPairingEnabled: true, LineIDs: []string{"line-1"}, Revision: 1}}, updateUser: store.User{ID: "member-1", Username: "alice", Role: auth.RoleMember, Enabled: true, Revision: 2}}
			leases := &fakeCallLeases{revokedCallIDs: []string{"call-member"}}
			media := &fakeCallMedia{}
			communications := &fakeCommunications{}
			api, err := New(repository, Options{disableAuthentication: true, CallLeases: leases, Communications: communications, CallMedia: media})
			if err != nil {
				t.Fatal(err)
			}
			request := httptest.NewRequest(http.MethodPut, "/api/v1/users/member-1", bytes.NewBufferString(tc.body))
			request.Header.Set("Content-Type", "application/json")
			response := httptest.NewRecorder()
			api.ServeHTTP(response, request)
			if response.Code != http.StatusOK {
				t.Fatalf("status=%d body=%s", response.Code, response.Body.String())
			}
			if (media.closed == "call-member") != tc.wantRevoked {
				t.Fatalf("access revoked but media was not closed; revokedSubject=%q revokedHolder=%q endedCall=%q", leases.revokedSubjectID, leases.revokedHolderID, communications.endCallID)
			}
		})
	}
}

func TestPairingRevocationInvalidatesLiveLease(t *testing.T) {
	ctx := context.Background()
	db, err := platformdb.Open(ctx, platformdb.Config{TargetPath: filepath.Join(t.TempDir(), "review.db")})
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	repository, err := store.New(db)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = db.Exec(`INSERT INTO modemdeck_lines(line_id,phone_number) VALUES('line_review','+819011111111')`); err != nil {
		t.Fatal(err)
	}
	member, err := repository.CreateMember(ctx, store.CreateMemberInput{Username: "review", PasswordHash: "hash", IOSPairingEnabled: true, LineIDs: []string{"line_review"}})
	if err != nil {
		t.Fatal(err)
	}
	digest := mobilepairing.TokenDigest{1}
	if _, err = repository.CreateIOSPairingCredential(ctx, member.ID, digest); err != nil {
		t.Fatal(err)
	}
	if _, err = repository.ConfirmIOSPairingCredential(ctx, digest, mobilepairing.DeviceInfo{Name: "review"}); err != nil {
		t.Fatal(err)
	}
	if _, found, err := repository.IOSPairingPrincipalByTokenDigest(ctx, digest); err != nil || !found {
		t.Fatalf("setup credential found=%v error=%v", found, err)
	}
	now := time.Now().UTC()
	communications := &fakeCommunications{}
	leases, err := calllease.New(repository, communications, calllease.Options{Duration: time.Second, Now: func() time.Time { return now }})
	if err != nil {
		t.Fatal(err)
	}
	if err = leases.ReconcileAuthoritativeCalls(ctx, nil); err != nil {
		t.Fatal(err)
	}
	_, err = repository.UpsertHardwareCall(ctx, store.HardwareCall{AppID: "call-review", LineID: "line_review", EndpointLineID: "endpoint-review", EndpointCallID: "endpoint-call-review", Number: "+819012345678", Direction: "incoming", Phase: "ringing", ObservedAt: now})
	if err != nil {
		t.Fatal(err)
	}
	holder := callLeaseHolderForMobileCredential(digest)
	if _, err = leases.ClaimFor(ctx, "call-review", calllease.Owner{HolderID: holder, SubjectID: member.ID}); err != nil {
		t.Fatal(err)
	}
	leases.MediaConnected("call-review")
	media := &fakeCallMedia{}
	api, err := New(repository, Options{disableAuthentication: true, CallLeases: leases, Communications: communications, CallMedia: media})
	if err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(http.MethodPut, "/api/v1/users/"+member.ID, bytes.NewBufferString(`{"username":"review","enabled":true,"ios_pairing_enabled":false,"line_ids":["line_review"],"revision":1}`))
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()
	api.ServeHTTP(response, request)
	if response.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", response.Code, response.Body.String())
	}
	if _, found, err := repository.IOSPairingPrincipalByTokenDigest(ctx, digest); err != nil || found {
		t.Fatalf("credential should be revoked: found=%v error=%v", found, err)
	}
	now = now.Add(time.Hour)
	if err := leases.Require(ctx, "call-review", holder); err == nil {
		t.Fatalf("credential is revoked but real call lease still accepts the former owner; media.closed=%q endedCall=%q", media.closed, communications.endCallID)
	}
}

func TestPairingCodeIsWorthlessOnceItsPhoneIsPaired(t *testing.T) {
	ctx := t.Context()
	db, err := platformdb.Open(ctx, platformdb.Config{TargetPath: filepath.Join(t.TempDir(), "pairing.db")})
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	repository, err := store.New(db)
	if err != nil {
		t.Fatal(err)
	}
	member, err := repository.CreateMember(ctx, store.CreateMemberInput{Username: "member", PasswordHash: "hash", IOSPairingEnabled: true})
	if err != nil {
		t.Fatal(err)
	}
	code, digest, err := mobilepairing.NewToken()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := repository.CreateIOSPairingCredential(ctx, member.ID, digest); err != nil {
		t.Fatal(err)
	}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatal(err)
	}
	send := func(method, path string, token mobilepairing.Token) *httptest.ResponseRecorder {
		request := httptest.NewRequest(method, path, nil)
		request.Header.Set("Authorization", "Bearer "+string(token))
		request.Header.Set(mobileDeviceNameHeader, "Phone")
		response := httptest.NewRecorder()
		api.ServeHTTP(response, request)
		return response
	}

	paired := send(http.MethodPost, "/api/v1/mobile/pairing/redeem", code)
	var pairing struct {
		Token   mobilepairing.Token `json:"token"`
		Session sessionResponse     `json:"session"`
	}
	if err := json.Unmarshal(paired.Body.Bytes(), &pairing); err != nil || paired.Code != http.StatusOK {
		t.Fatalf("pair the phone = %d %s, %v", paired.Code, paired.Body, err)
	}
	if !pairing.Session.Authenticated || pairing.Session.UserID != member.ID {
		t.Fatalf("session of the paired phone = %+v", pairing.Session)
	}
	if response := send(http.MethodGet, "/api/v1/contacts", pairing.Token); response.Code != http.StatusOK {
		t.Fatalf("the paired phone reads contacts = %d %s", response.Code, response.Body)
	}
	for _, request := range []struct{ method, path string }{
		{http.MethodGet, "/api/v1/contacts"},
		{http.MethodGet, "/api/v1/mobile/session"},
		{http.MethodPost, "/api/v1/mobile/pairing/redeem"},
	} {
		if response := send(request.method, request.path, code); response.Code != http.StatusUnauthorized {
			t.Fatalf("%s %s with the used code = %d %s", request.method, request.path, response.Code, response.Body)
		}
	}
}

func TestAccessChangeReportsCallsThatCouldNotBeEnded(t *testing.T) {
	for _, tc := range []struct {
		name, path, body string
	}{
		{"password reset", "/api/v1/users/member-1/password", `{"password":"a replacement password"}`},
		{"remove line", "/api/v1/users/member-1", `{"username":"alice","enabled":true,"ios_pairing_enabled":true,"line_ids":[],"revision":1}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			repository := &fakeUserRepository{fakeRepository: &fakeRepository{}, users: []store.User{{ID: "member-1", Username: "alice", Role: auth.RoleMember, Enabled: true, IOSPairingEnabled: true, LineIDs: []string{"line-1"}, Revision: 1}}, updateUser: store.User{ID: "member-1", Username: "alice", Role: auth.RoleMember, Enabled: true, Revision: 2}}
			leases := &fakeCallLeases{err: errors.New("lease store unavailable")}
			api, err := New(repository, Options{disableAuthentication: true, CallLeases: leases, Communications: &fakeCommunications{}, CallMedia: &fakeCallMedia{}})
			if err != nil {
				t.Fatal(err)
			}
			request := httptest.NewRequest(http.MethodPut, tc.path, bytes.NewBufferString(tc.body))
			request.Header.Set("Content-Type", "application/json")
			response := httptest.NewRecorder()
			api.ServeHTTP(response, request)
			if leases.revokedSubjectID != "member-1" {
				t.Fatalf("revoked subject = %q, want member-1", leases.revokedSubjectID)
			}
			assertAPIError(t, response, http.StatusInternalServerError, "call_revocation_failed")
		})
	}
}

func TestRevocationReportsPreparationThatCouldNotBeReleased(t *testing.T) {
	leases := cancelFailingCallLeases{fakeCallLeases: &fakeCallLeases{}}
	api, err := New(&fakeRepository{}, Options{disableAuthentication: true, CallLeases: leases, Communications: &fakeCommunications{}, CallMedia: &fakeCallMedia{}})
	if err != nil {
		t.Fatal(err)
	}
	preparation := &outgoingPreparation{id: "prepare-1", owner: calllease.Owner{HolderID: "holder-1", SubjectID: "member-1"}}
	api.preparationsMu.Lock()
	api.preparations = map[string]*outgoingPreparation{preparation.id: preparation}
	api.preparationsMu.Unlock()

	err = api.revokeCallSubject(context.Background(), "member-1")
	if !errors.Is(err, calllease.ErrNotOwner) {
		t.Fatalf("revokeCallSubject() error = %v, want the lease cancellation failure", err)
	}
	if preparation.state != preparationCancelled || !preparation.cancelRequested.Load() {
		t.Fatalf("preparation state = %v, cancel requested = %v; it must never dispatch", preparation.state, preparation.cancelRequested.Load())
	}
}

type cancelFailingCallLeases struct{ *fakeCallLeases }

func (cancelFailingCallLeases) CancelOutgoing(string, string) (string, error) {
	return "", calllease.ErrNotOwner
}
