package httpapi

import (
	"net/http"
	"slices"

	"github.com/human-agent65535/modemdeck/internal/phone"
	"github.com/human-agent65535/modemdeck/internal/store"
)

type numberDestinationResponse struct {
	CountryISO  string               `json:"country_iso"`
	CallingCode string               `json:"calling_code"`
	Local       *localNumberResponse `json:"local"`
}

type localNumberResponse struct {
	CountryISO  string `json:"country_iso"`
	CallingCode string `json:"calling_code"`
	Number      string `json:"number"`
}

// numberDestination tells which country a number would go to before it is called or written to from a line, and what it
// is in the country where the line is now.
func (api *API) numberDestination(response http.ResponseWriter, request *http.Request) {
	number, ok := boundedFilter(response, request.URL.Query().Get("number"), "number", maxPhoneLength)
	if !ok {
		return
	}
	lineID, ok := boundedFilter(response, request.URL.Query().Get("line_id"), "line_id", maxIdentifierLength)
	if !ok {
		return
	}
	if number == "" || lineID == "" {
		field := "number"
		if lineID == "" {
			field = "line_id"
		}
		writeError(response, http.StatusBadRequest, "invalid_argument", field+" is required", field)
		return
	}
	projection, err := api.currentCommunicationProjection(request, false)
	if err != nil {
		api.writeInternalError(response, request, "read lines", err)
		return
	}
	index := slices.IndexFunc(projection.Lines, func(line store.LineSummary) bool { return line.ID == lineID })
	if index < 0 {
		writeError(response, http.StatusNotFound, "line_not_found", "Line was not found", "")
		return
	}
	line := projection.Lines[index]
	country := phone.DestinationCountry(number, line.HomeCountryISO)
	body := numberDestinationResponse{CountryISO: country.Region, CallingCode: country.CallingCode}
	if local, localNumber := phone.LocalNumber(number, line.HomeCountryISO, line.ServingCountryISO); localNumber != "" {
		body.Local = &localNumberResponse{CountryISO: local.Region, CallingCode: local.CallingCode, Number: localNumber}
	}
	writeJSON(response, http.StatusOK, body)
}
