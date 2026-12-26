package httpapi

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/communication"
	"github.com/human-agent65535/modemdeck/internal/store"
)

func TestNumberDestinationNamesTheCountryBeforeTheCall(t *testing.T) {
	t.Parallel()
	communications := &fakeCommunications{status: communication.Status{Connected: true, Lines: []store.LineSummary{
		{ID: "abroad", HomeCountryISO: "CN", ServingCountryISO: "JP"},
		{ID: "at-home", HomeCountryISO: "CN", ServingCountryISO: "CN"},
		{ID: "of-somebody-else", HomeCountryISO: "CN", ServingCountryISO: "CN"},
	}}}
	api, err := New(&fakeRepository{}, Options{Communications: communications, testPrincipal: auth.Principal{
		UserID: "member", Username: "member", Role: auth.RoleMember, AllowedLineIDs: []string{"abroad", "at-home"},
	}})
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct{ line, number, want string }{
		{"abroad", "090-1234-5678", `200 {"country_iso":"CN","calling_code":"86","local":{"country_iso":"JP","calling_code":"81","number":"+819012345678"}}`},
		{"abroad", "13800138000", `200 {"country_iso":"CN","calling_code":"86","local":null}`},
		{"abroad", "+819012345678", `200 {"country_iso":"JP","calling_code":"81","local":null}`},
		{"at-home", "09012345678", `200 {"country_iso":"CN","calling_code":"86","local":null}`},
		{"at-home", "10086", `200 {"country_iso":"","calling_code":"","local":null}`},
		{"of-somebody-else", "13800138000", `404 line_not_found`},
		{"unplugged", "13800138000", `404 line_not_found`},
		{"", "13800138000", `400 invalid_argument`},
		{"at-home", " ", `400 invalid_argument`},
	} {
		response := httptest.NewRecorder()
		api.ServeHTTP(response, httptest.NewRequest(http.MethodGet,
			"/api/v1/numbers/destination?line_id="+test.line+"&number="+url.QueryEscape(test.number), nil))
		status, content, _ := strings.Cut(test.want, " ")
		if response.Result().Status[:3] != status || !strings.Contains(response.Body.String(), content) {
			t.Errorf("%q from %q = %d %s, want %s", test.number, test.line, response.Code, response.Body, test.want)
		}
	}
	if communications.statusCalls != 0 {
		t.Errorf("the modem was asked %d times", communications.statusCalls)
	}
}
