package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	platformdb "github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/runtimeevents"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestContactIndexIncludesEveryVisibleContact(t *testing.T) {
	t.Parallel()

	ctx := context.Background()
	database, err := platformdb.Open(ctx, platformdb.Config{
		TargetPath: filepath.Join(t.TempDir(), "contacts.db"),
	})
	if err != nil {
		t.Fatal(err)
	}
	defer database.Close()
	repository, err := store.New(database)
	if err != nil {
		t.Fatal(err)
	}
	authenticator, sessionToken, csrfToken := newAPIUserAuthenticator(t)
	hub := runtimeevents.NewHub()
	api, err := New(repository, Options{Authenticator: authenticator, RuntimeEvents: hub})
	if err != nil {
		t.Fatal(err)
	}
	const indexPath = "/api/v1/contacts/index"
	get := func(path, etag string) *httptest.ResponseRecorder {
		t.Helper()
		response := httptest.NewRecorder()
		request := authorizedAPIRequest(http.MethodGet, path, nil, sessionToken, "")
		request.Header.Set("If-None-Match", etag)
		api.ServeHTTP(response, request)
		return response
	}
	anonymous := httptest.NewRecorder()
	api.ServeHTTP(anonymous, httptest.NewRequest(http.MethodGet, indexPath, nil))
	assertAPIError(t, anonymous, http.StatusUnauthorized, "authentication_required")
	empty := get(indexPath, "")
	if empty.Code != http.StatusOK || empty.Body.String() != "{\"contacts\":[]}\n" {
		t.Fatalf("empty index status/body = %d %s", empty.Code, empty.Body)
	}

	for i := range 52 {
		id := fmt.Sprintf("contact-%02d", i)
		if _, err := database.ExecContext(ctx,
			`INSERT INTO contacts (id, owner_user_id, display_name, notes)
			 VALUES (?, 'user-1', ?, 'private details')`, id, id,
		); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := database.ExecContext(ctx, `
		UPDATE contacts SET revision = 7, preferred_line_id = 'line-provisional' WHERE id = 'contact-51';
		INSERT INTO contacts (id, owner_user_id, display_name)
		VALUES ('other-contact', 'user-2', 'Other account');
		INSERT INTO contact_phones (id, contact_id, label, original_number, canonical_e164, is_primary)
		VALUES ('own-secondary', 'contact-51', 'work', '1234', '', 0),
		       ('own-primary', 'contact-51', 'mobile', '+81 90 1234 5678', '+819012345678', 1),
		       ('other-phone', 'other-contact', 'mobile', '+81 90 1234 5678', '+819012345678', 1);
	`); err != nil {
		t.Fatal(err)
	}
	hub.Publish(runtimeevents.Change{Durable: true})
	firstPage := get("/api/v1/contacts", "")
	var page contactsResponse
	if err := json.Unmarshal(firstPage.Body.Bytes(), &page); err != nil {
		t.Fatal(err)
	}
	if firstPage.Code != http.StatusOK || len(page.Contacts) != 50 || !page.Meta.HasMore {
		t.Fatalf("first page status/count/meta = %d/%d/%+v", firstPage.Code, len(page.Contacts), page.Meta)
	}
	fullIndex := get(indexPath, empty.Header().Get("ETag"))
	var index struct {
		Contacts []json.RawMessage `json:"contacts"`
	}
	if err := json.Unmarshal(fullIndex.Body.Bytes(), &index); err != nil {
		t.Fatal(err)
	}
	if fullIndex.Code != http.StatusOK || len(index.Contacts) != 52 {
		t.Fatalf("index status/count = %d/%d", fullIndex.Code, len(index.Contacts))
	}
	for i := range index.Contacts {
		id := fmt.Sprintf("contact-%02d", i)
		phones, preferredLine, revision := `[]`, "", 1
		if i == 51 {
			phones = `[{"original_number":"+81 90 1234 5678","canonical_e164":"+819012345678"},{"original_number":"1234","canonical_e164":""}]`
			preferredLine, revision = "line-provisional", 7
		}
		want := fmt.Sprintf(`{"id":%q,"display_name":%q,"revision":%d,"preferred_line_id":%q,"phones":%s}`,
			id, id, revision, preferredLine, phones,
		)
		if got := string(index.Contacts[i]); got != want {
			t.Fatalf("contact %d = %s, want %s", i, got, want)
		}
	}
	etag := fullIndex.Header().Get("ETag")
	if etag == "" || get(indexPath, etag).Code != http.StatusNotModified {
		t.Fatal("index does not honor its ETag")
	}
	hub.Publish(runtimeevents.Change{Durable: true})
	if get(indexPath, etag).Code != http.StatusNotModified {
		t.Fatal("unrelated durable write changed the index representation")
	}
	// A stable-line rebind writes the preferred line without advancing the
	// contact revision or the runtime durable watermark.
	if _, err := database.ExecContext(ctx,
		`UPDATE contacts SET preferred_line_id = 'line-stable' WHERE preferred_line_id = 'line-provisional'`,
	); err != nil {
		t.Fatal(err)
	}
	hub.Publish(runtimeevents.Change{Sections: runtimeevents.SectionCommunication})
	rebound := get(indexPath, etag)
	if rebound.Code != http.StatusOK || rebound.Header().Get("ETag") == etag {
		t.Fatalf("rebound index = %d, ETag %q, want 200 with a fresh ETag", rebound.Code, rebound.Header().Get("ETag"))
	}
	if err := json.Unmarshal(rebound.Body.Bytes(), &index); err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(index.Contacts[51], []byte(`"revision":7,"preferred_line_id":"line-stable"`)) {
		t.Fatalf("rebound contact = %s, want new preferred line and original revision", index.Contacts[51])
	}
	write := httptest.NewRecorder()
	api.ServeHTTP(write, authorizedAPIRequest(http.MethodPost, indexPath, nil, sessionToken, csrfToken))
	assertAPIError(t, write, http.StatusMethodNotAllowed, "method_not_allowed")
}

func TestCreateContact(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{contact: store.Contact{ID: "contact-1", DisplayName: "Aiko", Revision: 1}}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	body := `{"display_name":"Aiko","avatar":"data:image/png;base64,iVBORw0KGgo=","notes":"Tokyo","preferred_line_id":"line-main","favorite":true,"phones":[{"label":"mobile","number":"090-1234-5678","region":"JP","primary":true}]}`
	request := httptest.NewRequest(http.MethodPost, "/api/v1/contacts", bytes.NewBufferString(body))
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()
	api.ServeHTTP(response, request)

	if response.Code != http.StatusCreated {
		t.Fatalf("status = %d, want 201; body = %s", response.Code, response.Body.String())
	}
	if repository.createContactInput.DisplayName != "Aiko" || len(repository.createContactInput.Phones) != 1 {
		t.Fatalf("create input = %+v", repository.createContactInput)
	}
	if repository.createContactInput.Avatar != "data:image/png;base64,iVBORw0KGgo=" {
		t.Fatalf("create avatar = %q", repository.createContactInput.Avatar)
	}
	if repository.createContactInput.PreferredLineID != "line-main" ||
		!repository.createContactInput.Favorite {
		t.Fatalf("create contact preferences = %+v", repository.createContactInput)
	}
	if repository.createContactInput.Phones[0].Number != "090-1234-5678" ||
		repository.createContactInput.Phones[0].Region != "JP" {
		t.Fatalf("create contact phone = %+v", repository.createContactInput.Phones[0])
	}
	var result contactResponse
	if err := json.Unmarshal(response.Body.Bytes(), &result); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	if result.Contact.ID != "contact-1" {
		t.Fatalf("contact ID = %q", result.Contact.ID)
	}
}

func TestUpdateAndDeleteContactCarryRevision(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{contact: store.Contact{ID: "contact-1", Revision: 8}}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	updateBody := `{"display_name":"Aiko","preferred_line_id":"line-main","favorite":true,"revision":7,"phones":[{"id":"phone-1","label":"mobile","number":"+819012345678","primary":true}]}`
	update := httptest.NewRequest(http.MethodPut, "/api/v1/contacts/contact-1", bytes.NewBufferString(updateBody))
	update.Header.Set("Content-Type", "application/json; charset=utf-8")
	updateResponse := httptest.NewRecorder()
	api.ServeHTTP(updateResponse, update)
	if updateResponse.Code != http.StatusOK {
		t.Fatalf("update status = %d, want 200; body = %s", updateResponse.Code, updateResponse.Body.String())
	}
	if repository.updateContactID != "contact-1" || repository.updateContactInput.Revision != 7 {
		t.Fatalf("update = id %q input %+v", repository.updateContactID, repository.updateContactInput)
	}
	if repository.updateContactInput.PreferredLineID != "line-main" ||
		!repository.updateContactInput.Favorite {
		t.Fatalf("update contact preferences = %+v", repository.updateContactInput)
	}

	remove := httptest.NewRequest(http.MethodDelete, "/api/v1/contacts/contact-1?revision=8", nil)
	removeResponse := httptest.NewRecorder()
	api.ServeHTTP(removeResponse, remove)
	if removeResponse.Code != http.StatusNoContent {
		t.Fatalf("delete status = %d, want 204; body = %s", removeResponse.Code, removeResponse.Body.String())
	}
	if repository.deleteContactID != "contact-1" || repository.deleteContactRev != 8 {
		t.Fatalf("delete = id %q revision %d", repository.deleteContactID, repository.deleteContactRev)
	}
}

func TestDeleteContactsCarriesEveryRevision(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	request := httptest.NewRequest(
		http.MethodPatch,
		"/api/v1/contacts/batch",
		bytes.NewBufferString(
			`{"action":"delete","contacts":[{"id":"contact-1","revision":3},{"id":"contact-2","revision":8}]}`,
		),
	)
	request.Header.Set("Content-Type", "application/json")
	response := httptest.NewRecorder()

	api.ServeHTTP(response, request)

	if response.Code != http.StatusNoContent {
		t.Fatalf("status = %d, want 204; body = %s", response.Code, response.Body.String())
	}
	want := []store.ContactRevision{
		{ID: "contact-1", Revision: 3},
		{ID: "contact-2", Revision: 8},
	}
	if len(repository.deleteContacts) != len(want) {
		t.Fatalf("contacts = %+v, want %+v", repository.deleteContacts, want)
	}
	for index := range want {
		if repository.deleteContacts[index] != want[index] {
			t.Fatalf("contact %d = %+v, want %+v", index, repository.deleteContacts[index], want[index])
		}
	}
}

func TestContactWriteValidationAndErrors(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name        string
		method      string
		path        string
		contentType string
		body        string
		repository  *fakeRepository
		wantStatus  int
		wantCode    string
	}{
		{name: "missing content type", method: http.MethodPost, path: "/api/v1/contacts", body: `{}`, repository: &fakeRepository{}, wantStatus: 415, wantCode: "unsupported_media_type"},
		{name: "unknown field", method: http.MethodPost, path: "/api/v1/contacts", contentType: "application/json", body: `{"display_name":"Aiko","unknown":true}`, repository: &fakeRepository{}, wantStatus: 400, wantCode: "invalid_json"},
		{name: "create revision forbidden", method: http.MethodPost, path: "/api/v1/contacts", contentType: "application/json", body: `{"revision":1}`, repository: &fakeRepository{}, wantStatus: 400, wantCode: "invalid_argument"},
		{name: "update revision required", method: http.MethodPut, path: "/api/v1/contacts/contact-1", contentType: "application/json", body: `{}`, repository: &fakeRepository{}, wantStatus: 400, wantCode: "invalid_argument"},
		{name: "delete revision required", method: http.MethodDelete, path: "/api/v1/contacts/contact-1", repository: &fakeRepository{}, wantStatus: 400, wantCode: "invalid_argument"},
		{name: "not found", method: http.MethodGet, path: "/api/v1/contacts/contact-1", repository: &fakeRepository{contactError: store.ErrContactNotFound}, wantStatus: 404, wantCode: "contact_not_found"},
		{name: "revision conflict", method: http.MethodPut, path: "/api/v1/contacts/contact-1", contentType: "application/json", body: `{"revision":2}`, repository: &fakeRepository{updateContactError: store.ErrContactRevisionConflict}, wantStatus: 409, wantCode: "revision_conflict"},
		{name: "phone conflict", method: http.MethodPost, path: "/api/v1/contacts", contentType: "application/json", body: `{}`, repository: &fakeRepository{createContactError: store.ErrContactPhoneConflict}, wantStatus: 409, wantCode: "phone_conflict"},
		{name: "invalid contact", method: http.MethodPost, path: "/api/v1/contacts", contentType: "application/json", body: `{}`, repository: &fakeRepository{createContactError: errors.Join(store.ErrContactValidation, errors.New("display_name is required"))}, wantStatus: 400, wantCode: "invalid_contact"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			api, err := New(test.repository, Options{disableAuthentication: true})
			if err != nil {
				t.Fatalf("New() error = %v", err)
			}
			request := httptest.NewRequest(test.method, test.path, bytes.NewBufferString(test.body))
			if test.contentType != "" {
				request.Header.Set("Content-Type", test.contentType)
			}
			response := httptest.NewRecorder()
			api.ServeHTTP(response, request)
			if response.Code != test.wantStatus {
				t.Fatalf("status = %d, want %d; body = %s", response.Code, test.wantStatus, response.Body.String())
			}
			var body errorResponse
			if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
				t.Fatalf("decode error response: %v", err)
			}
			if body.Code != test.wantCode {
				t.Fatalf("code = %q, want %q", body.Code, test.wantCode)
			}
		})
	}
}
