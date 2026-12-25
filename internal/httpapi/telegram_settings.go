package httpapi

import (
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/telegramsettings"
)

type telegramUnitRequest struct {
	Revision       int64    `json:"revision"`
	DisplayName    string   `json:"display_name"`
	Enabled        bool     `json:"enabled"`
	BotToken       *string  `json:"bot_token"`
	ChatID         string   `json:"chat_id"`
	AdminID        string   `json:"admin_id"`
	AssignedUserID string   `json:"assigned_user_id"`
	LineScopes     []string `json:"line_scopes"`
	IncomingSMS    bool     `json:"incoming_sms"`
	MissedCalls    bool     `json:"missed_calls"`
}

type telegramUnitsResponse struct {
	Units []telegramsettings.Unit `json:"units"`
}

type telegramUnitResponse struct {
	Unit telegramsettings.Unit `json:"unit"`
}

func (api *API) telegramCollection(response http.ResponseWriter, request *http.Request) {
	if api.telegram == nil {
		writeError(
			response,
			http.StatusServiceUnavailable,
			"telegram_settings_unavailable",
			"Telegram settings are unavailable",
			"",
		)
		return
	}
	switch request.Method {
	case http.MethodGet:
		units, err := api.telegram.List(request.Context())
		if err != nil {
			api.writeTelegramSettingsError(response, request, "list Telegram settings", err)
			return
		}
		writeJSON(response, http.StatusOK, telegramUnitsResponse{
			Units: telegramUnitsVisibleToPrincipal(request, units),
		})
	case http.MethodPost:
		var input telegramUnitRequest
		if !decodeJSONBody(response, request, &input) {
			return
		}
		token := ""
		if input.BotToken != nil {
			token = *input.BotToken
		}
		assignedUserID := input.AssignedUserID
		if principal, _ := auth.PrincipalFromContext(request.Context()); !principal.IsAdmin() {
			assignedUserID = principal.UserID
		}
		unit, err := api.telegram.Create(request.Context(), telegramsettings.CreateInput{
			DisplayName:    input.DisplayName,
			Enabled:        input.Enabled,
			BotToken:       token,
			ChatID:         input.ChatID,
			AdminID:        input.AdminID,
			AssignedUserID: assignedUserID,
			LineScopes:     input.LineScopes,
			IncomingSMS:    input.IncomingSMS,
			MissedCalls:    input.MissedCalls,
		})
		if err != nil {
			api.writeTelegramSettingsError(response, request, "create Telegram unit", err)
			return
		}
		writeJSON(response, http.StatusCreated, telegramUnitResponse{Unit: unit})
	default:
		response.Header().Set("Allow", http.MethodGet+", "+http.MethodPost)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only GET and POST are supported", "")
	}
}

func (api *API) telegramResource(response http.ResponseWriter, request *http.Request, id, action string) {
	if api.telegram == nil {
		writeError(
			response,
			http.StatusServiceUnavailable,
			"telegram_settings_unavailable",
			"Telegram settings are unavailable",
			"",
		)
		return
	}
	if action == "test" {
		api.postOnly(response, request, func(response http.ResponseWriter, request *http.Request) {
			api.sendTelegramTestMessage(response, request, id)
		})
		return
	}
	switch request.Method {
	case http.MethodPut:
		if !api.requireTelegramUnitAccess(response, request, id) {
			return
		}
		var input telegramUnitRequest
		if !decodeJSONBody(response, request, &input) {
			return
		}
		assignedUserID := input.AssignedUserID
		if principal, _ := auth.PrincipalFromContext(request.Context()); !principal.IsAdmin() {
			assignedUserID = principal.UserID
		}
		unit, err := api.telegram.Update(request.Context(), id, telegramsettings.UpdateInput{
			Revision:       input.Revision,
			DisplayName:    input.DisplayName,
			Enabled:        input.Enabled,
			BotToken:       input.BotToken,
			ChatID:         input.ChatID,
			AdminID:        input.AdminID,
			AssignedUserID: assignedUserID,
			LineScopes:     input.LineScopes,
			IncomingSMS:    input.IncomingSMS,
			MissedCalls:    input.MissedCalls,
		})
		if err != nil {
			api.writeTelegramSettingsError(response, request, "update Telegram unit", err)
			return
		}
		writeJSON(response, http.StatusOK, telegramUnitResponse{Unit: unit})
	case http.MethodDelete:
		if !api.requireTelegramUnitAccess(response, request, id) {
			return
		}
		revision, err := strconv.ParseInt(strings.TrimSpace(request.URL.Query().Get("revision")), 10, 64)
		if err != nil || revision <= 0 {
			writeError(response, http.StatusBadRequest, "invalid_argument", "A positive revision is required", "revision")
			return
		}
		if err := api.telegram.Delete(request.Context(), id, revision); err != nil {
			api.writeTelegramSettingsError(response, request, "delete Telegram unit", err)
			return
		}
		response.Header().Set("Cache-Control", "no-store")
		response.WriteHeader(http.StatusNoContent)
	default:
		response.Header().Set("Allow", http.MethodPut+", "+http.MethodDelete)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PUT and DELETE are supported", "")
	}
}

func (api *API) sendTelegramTestMessage(response http.ResponseWriter, request *http.Request, id string) {
	if !api.requireTelegramUnitAccess(response, request, id) {
		return
	}
	if err := api.telegram.SendTestMessage(request.Context(), id); err != nil {
		api.writeTelegramSettingsError(response, request, "send Telegram test message", err)
		return
	}
	response.Header().Set("Cache-Control", "no-store")
	response.WriteHeader(http.StatusNoContent)
}

func telegramUnitsVisibleToPrincipal(
	request *http.Request,
	units []telegramsettings.Unit,
) []telegramsettings.Unit {
	principal, signedIn := auth.PrincipalFromContext(request.Context())
	if principal.IsAdmin() {
		return units
	}
	visible := make([]telegramsettings.Unit, 0, len(units))
	for _, unit := range units {
		if signedIn && unit.AssignedUserID == principal.UserID {
			visible = append(visible, unit)
		}
	}
	return visible
}

func (api *API) requireTelegramUnitAccess(
	response http.ResponseWriter,
	request *http.Request,
	id string,
) bool {
	principal, signedIn := auth.PrincipalFromContext(request.Context())
	if principal.IsAdmin() {
		return true
	}
	units, err := api.telegram.List(request.Context())
	if err != nil {
		api.writeTelegramSettingsError(response, request, "authorize Telegram unit", err)
		return false
	}
	for _, unit := range units {
		if signedIn && unit.ID == id && unit.AssignedUserID == principal.UserID {
			return true
		}
	}
	writeError(response, http.StatusNotFound, "not_found", "Telegram unit was not found", "")
	return false
}

func telegramResourcePath(path string) (id, action string, ok bool) {
	rest, ok := strings.CutPrefix(path, "/api/v1/settings/telegram/")
	if !ok {
		return "", "", false
	}
	id, action, hasAction := strings.Cut(rest, "/")
	id = strings.TrimSpace(id)
	if id == "" || len(id) > maxIdentifierLength || hasAction && action != "test" {
		return "", "", false
	}
	return id, action, true
}

func (api *API) writeTelegramSettingsError(
	response http.ResponseWriter,
	request *http.Request,
	operation string,
	err error,
) {
	var settingsError *telegramsettings.Error
	if errors.As(err, &settingsError) {
		switch settingsError.Code {
		case telegramsettings.CodeInvalidArgument:
			writeError(response, http.StatusBadRequest, "invalid_argument", settingsError.Message, settingsError.Field)
		case telegramsettings.CodeNotFound:
			writeError(response, http.StatusNotFound, "not_found", settingsError.Message, settingsError.Field)
		case telegramsettings.CodeConflict:
			writeError(response, http.StatusConflict, "conflict", settingsError.Message, settingsError.Field)
		case telegramsettings.CodeTokenInvalid,
			telegramsettings.CodeChatNotStarted,
			telegramsettings.CodeChatNotFound:
			writeError(
				response,
				http.StatusUnprocessableEntity,
				string(settingsError.Code),
				settingsError.Message,
				settingsError.Field,
			)
		case telegramsettings.CodeUnreachable:
			writeError(
				response,
				http.StatusServiceUnavailable,
				string(settingsError.Code),
				settingsError.Message,
				settingsError.Field,
			)
		case telegramsettings.CodeUnavailable:
			writeError(
				response,
				http.StatusServiceUnavailable,
				"telegram_settings_unavailable",
				settingsError.Message,
				settingsError.Field,
			)
		default:
			api.writeInternalError(response, request, operation, err)
		}
		return
	}
	api.writeInternalError(response, request, operation, err)
}
