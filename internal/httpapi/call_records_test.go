package httpapi

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestCallHistoryResponseAlwaysReportsRecordings(t *testing.T) {
	t.Parallel()

	repository := &fakeRepository{calls: []store.Call{
		{ID: "call-recorded", LineID: "line-main", HasRecordings: true},
		{ID: "call-plain", LineID: "line-main"},
	}}
	api, err := New(repository, Options{disableAuthentication: true})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	response := httptest.NewRecorder()
	api.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/api/v1/calls", nil))
	if response.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", response.Code, response.Body.String())
	}
	var body struct {
		Calls []map[string]json.RawMessage `json:"calls"`
	}
	if err := json.Unmarshal(response.Body.Bytes(), &body); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	want := map[string]string{"call-recorded": "true", "call-plain": "false"}
	if len(body.Calls) != len(want) {
		t.Fatalf("calls = %s", response.Body.String())
	}
	for _, call := range body.Calls {
		var id string
		if err := json.Unmarshal(call["id"], &id); err != nil {
			t.Fatalf("decode call id: %v", err)
		}
		value, present := call["has_recordings"]
		if !present || string(value) != want[id] {
			t.Fatalf(
				"call %s has_recordings = %q (present %t), want %s",
				id, value, present, want[id],
			)
		}
	}
}
