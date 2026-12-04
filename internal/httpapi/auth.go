package httpapi

import (
	"context"
	"errors"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/store"
)

const (
	sessionCookieName = "modemdeck_session"
	csrfCookieName    = "modemdeck_csrf"
	csrfHeaderName    = "X-ModemDeck-CSRF"
	maxUsernameRunes  = 64
	maxPasswordBytes  = 1024
	// Browsers cap persistent cookies. Reissuing these cookies during session
	// inspection keeps active devices signed in; the server-side idle timeout
	// (auth.SessionIdleTimeout), not this transport limit, is the auth policy.
	persistentCookieLifetime = 400 * 24 * time.Hour
	// setupCodeFailureKey keys failed setup codes in the login failure limiter.
	// It is not a valid username, so setup failures do not lock out an account.
	setupCodeFailureKey = "\x00setup-code"
)

type loginRequest struct {
	Username string `json:"username"`
	Password string `json:"password"`
}

type setupRequest struct {
	Username  string `json:"username"`
	Password  string `json:"password"`
	SetupCode string `json:"setup_code"`
}

type changePasswordRequest struct {
	CurrentPassword string `json:"current_password"`
	NewPassword     string `json:"new_password"`
}

func (api *API) session(response http.ResponseWriter, request *http.Request) {
	switch request.Method {
	case http.MethodGet:
		api.getSession(response, request)
	case http.MethodPost:
		api.login(response, request)
	case http.MethodDelete:
		if api.authorizeAPI(response, request) {
			api.logout(response, request)
		}
	default:
		response.Header().Set("Allow", http.MethodGet+", "+http.MethodPost+", "+http.MethodDelete)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only GET, POST, and DELETE are supported", "")
	}
}

func (api *API) getSession(response http.ResponseWriter, request *http.Request) {
	language := string(store.SystemLanguageAuto)
	if api.authenticator == nil {
		writeJSON(response, http.StatusOK, sessionResponse{
			Authenticated: false,
			SetupRequired: false,
			Language:      language,
		})
		return
	}
	status, err := api.authenticator.Status(request.Context())
	if err != nil {
		api.logger.Error("read administrator status", "error", err)
		writeError(response, http.StatusServiceUnavailable, "authentication_unavailable", "Authentication is unavailable", "")
		return
	}
	if !status.Configured {
		api.clearAuthCookies(response)
		writeJSON(response, http.StatusOK, sessionResponse{
			Authenticated:     false,
			SetupRequired:     true,
			SetupCodeRequired: true,
			Language:          language,
		})
		return
	}
	sessionToken, authentication, ok, handled := api.requestAuthentication(response, request, false)
	if !ok {
		if handled {
			return
		}
		writeJSON(response, http.StatusOK, sessionResponse{
			Authenticated: false,
			SetupRequired: false,
			Language:      language,
		})
		return
	}
	csrfCookie, err := request.Cookie(csrfCookieName)
	if err != nil || authentication.VerifyCSRF(auth.CSRFToken(csrfCookie.Value)) != nil {
		if revokeErr := api.revokeCallSessionToken(
			request.Context(),
			sessionToken,
		); revokeErr != nil {
			api.logger.Error(
				"end calls for session with invalid CSRF cookie",
				"error",
				revokeErr,
			)
		}
		if err := api.authenticator.Logout(request.Context(), sessionToken); err != nil {
			api.logger.Error("revoke session with invalid CSRF cookie", "error", err)
			writeError(response, http.StatusServiceUnavailable, "authentication_unavailable", "Authentication is unavailable", "")
			return
		}
		api.clearAuthCookies(response)
		writeJSON(response, http.StatusOK, sessionResponse{
			Authenticated: false,
			SetupRequired: false,
			Language:      language,
		})
		return
	}
	session := sessionResponse{
		Authenticated: true,
		SetupRequired: false,
		Username:      status.Username,
		CSRFToken:     csrfCookie.Value,
		Language:      language,
	}
	if principal, exists := authentication.Principal(); exists {
		applyPrincipalToSessionResponse(&session, principal)
		session.Language = api.sessionLanguage(
			auth.ContextWithPrincipal(request.Context(), principal),
		)
	}
	api.setAuthCookieValues(
		response,
		sessionToken,
		auth.CSRFToken(csrfCookie.Value),
	)
	writeJSON(response, http.StatusOK, session)
}

func (api *API) setup(response http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodPost {
		response.Header().Set("Allow", http.MethodPost)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only POST is supported", "")
		return
	}

	var input setupRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}
	input.Username = strings.TrimSpace(input.Username)
	if input.Username == "" ||
		utf8.RuneCountInString(input.Username) > maxUsernameRunes ||
		len(input.Password) == 0 ||
		len(input.Password) > maxPasswordBytes {
		writeError(response, http.StatusUnprocessableEntity, "invalid_setup", "Enter a valid username and password", "")
		return
	}

	// Setup shares the login slots. Reject a configured install with a read
	// first, so unauthenticated setup requests cannot hold slots that login
	// needs. Setup below still rejects the race between two first setups.
	status, err := api.authenticator.Status(request.Context())
	if err != nil {
		api.logger.Error("read administrator status before setup", "error", err)
		writeError(response, http.StatusServiceUnavailable, "authentication_unavailable", "Authentication is unavailable", "")
		return
	}
	if status.Configured {
		writeError(response, http.StatusConflict, "setup_complete", "Administrator setup is already complete", "")
		return
	}
	// The code is read only here, while no administrator exists, so an
	// installation that is already set up never depends on the file.
	setupCode, err := api.loadSetupCode()
	if err != nil {
		api.logger.Error("refuse first administrator setup: setup code is not configured", "error", err)
		writeError(response, http.StatusServiceUnavailable, "setup_code_not_configured", "Administrator setup code is not configured", "")
		return
	}
	if retryAfter := api.loginFailures.retryAfter(setupCodeFailureKey); retryAfter > 0 {
		writeLoginRateLimit(response, retryAfter)
		return
	}

	select {
	case api.loginSlots <- struct{}{}:
		defer func() { <-api.loginSlots }()
	default:
		writeError(response, http.StatusTooManyRequests, "setup_busy", "Another setup is in progress", "")
		return
	}

	if !setupCode.Matches(strings.TrimSpace(input.SetupCode)) {
		api.loginFailures.recordFailure(setupCodeFailureKey)
		writeError(response, http.StatusForbidden, "setup_code_invalid", "Administrator setup code is incorrect", "setup_code")
		return
	}
	api.loginFailures.recordSuccess(setupCodeFailureKey)

	if err := api.authenticator.Setup(request.Context(), input.Username, input.Password); err != nil {
		switch {
		case errors.Is(err, auth.ErrAlreadyConfigured):
			writeError(response, http.StatusConflict, "setup_complete", "Administrator setup is already complete", "")
		case errors.Is(err, auth.ErrUsernameInvalid):
			writeError(response, http.StatusUnprocessableEntity, "username_invalid", "Enter a valid username", "username")
		case errors.Is(err, auth.ErrPasswordTooShort):
			writeError(response, http.StatusUnprocessableEntity, "password_too_short", "Password must contain at least 8 characters", "password")
		case errors.Is(err, auth.ErrPasswordTooLong):
			writeError(response, http.StatusUnprocessableEntity, "password_too_long", "Password cannot exceed 1024 bytes", "password")
		case errors.Is(err, auth.ErrPasswordInvalid):
			writeError(response, http.StatusUnprocessableEntity, "password_invalid", "Password contains unsupported characters", "password")
		default:
			api.logger.Error("set up administrator", "error", err)
			writeError(response, http.StatusServiceUnavailable, "authentication_unavailable", "Authentication is unavailable", "")
		}
		return
	}

	result, err := api.authenticator.Login(
		auth.ContextWithSessionClient(request.Context(), requestSessionClient(request)),
		input.Username,
		input.Password,
	)
	if err != nil {
		api.logger.Error("start administrator session after setup", "error", err)
		writeError(response, http.StatusServiceUnavailable, "authentication_unavailable", "Authentication is unavailable", "")
		return
	}
	api.setAuthCookies(response, result)
	session := sessionResponse{
		Authenticated: true,
		SetupRequired: false,
		Username:      input.Username,
		CSRFToken:     string(result.CSRFToken),
		Language:      api.sessionLanguageForPrincipal(request.Context(), result.Principal),
	}
	if result.Principal != nil {
		applyPrincipalToSessionResponse(&session, *result.Principal)
	}
	writeJSON(response, http.StatusCreated, session)
}

func (api *API) login(response http.ResponseWriter, request *http.Request) {
	var credentials loginRequest
	if !decodeJSONBody(response, request, &credentials) {
		return
	}
	credentials.Username = strings.TrimSpace(credentials.Username)
	if credentials.Username == "" ||
		utf8.RuneCountInString(credentials.Username) > maxUsernameRunes ||
		len(credentials.Password) == 0 ||
		len(credentials.Password) > maxPasswordBytes {
		writeError(response, http.StatusUnauthorized, "invalid_credentials", "Username or password is incorrect", "")
		return
	}
	if retryAfter := api.loginFailures.retryAfter(credentials.Username); retryAfter > 0 {
		writeLoginRateLimit(response, retryAfter)
		return
	}
	select {
	case api.loginSlots <- struct{}{}:
		defer func() { <-api.loginSlots }()
	default:
		writeError(response, http.StatusTooManyRequests, "login_busy", "Another login is being verified", "")
		return
	}

	result, err := api.authenticator.Login(
		auth.ContextWithSessionClient(request.Context(), requestSessionClient(request)),
		credentials.Username,
		credentials.Password,
	)
	if err != nil {
		if errors.Is(err, auth.ErrInvalidCredentials) || errors.Is(err, auth.ErrPasswordRequired) {
			api.loginFailures.recordFailure(credentials.Username)
			writeError(response, http.StatusUnauthorized, "invalid_credentials", "Username or password is incorrect", "")
			return
		}
		api.logger.Error("login failed", "error", err)
		writeError(response, http.StatusServiceUnavailable, "authentication_unavailable", "Authentication is unavailable", "")
		return
	}
	api.loginFailures.recordSuccess(credentials.Username)
	api.setAuthCookies(response, result)
	session := sessionResponse{
		Authenticated: true,
		SetupRequired: false,
		Username:      credentials.Username,
		CSRFToken:     string(result.CSRFToken),
		Language:      api.sessionLanguageForPrincipal(request.Context(), result.Principal),
	}
	if result.Principal != nil {
		applyPrincipalToSessionResponse(&session, *result.Principal)
	}
	writeJSON(response, http.StatusOK, session)
}

// errSetupCodeFileUnset reports that MODEMDECK_SETUP_CODE_FILE was not given.
var errSetupCodeFileUnset = errors.New("MODEMDECK_SETUP_CODE_FILE is not set")

// loadSetupCode reads the one-time setup code from the configured file. It is
// called for each first setup attempt so a code file created or replaced after
// startup takes effect without a restart.
func (api *API) loadSetupCode() (auth.SetupCode, error) {
	if strings.TrimSpace(api.setupCodeFile) == "" {
		return auth.SetupCode{}, errSetupCodeFileUnset
	}
	return auth.LoadSetupCodeFile(api.setupCodeFile)
}

func writeLoginRateLimit(response http.ResponseWriter, retryAfter time.Duration) {
	retryAfterSeconds := (retryAfter + time.Second - 1) / time.Second
	response.Header().Set("Retry-After", strconv.FormatInt(int64(retryAfterSeconds), 10))
	writeError(
		response,
		http.StatusTooManyRequests,
		"login_rate_limited",
		"Too many failed login attempts; try again later",
		"",
	)
}

func applyPrincipalToSessionResponse(response *sessionResponse, principal auth.Principal) {
	if response == nil || principal.UserID == "" {
		return
	}
	response.UserID = principal.UserID
	response.Username = principal.Username
	response.Role = string(principal.Role)
	response.ProfileContactID = principal.ProfileContactID
	response.IOSPairingEnabled = principal.IOSPairingEnabled
	response.AllowedLineIDs = append([]string(nil), principal.AllowedLineIDs...)
}

func (api *API) sessionLanguage(ctx context.Context) string {
	settings, err := api.repository.SystemSettings(ctx)
	if err != nil {
		api.logger.Warn("system language is unavailable", "error", err)
		return string(store.SystemLanguageAuto)
	}
	return string(settings.Language)
}

func (api *API) sessionLanguageForPrincipal(
	ctx context.Context,
	principal *auth.Principal,
) string {
	if principal == nil {
		return string(store.SystemLanguageAuto)
	}
	ctx = auth.ContextWithPrincipal(ctx, *principal)
	return api.sessionLanguage(ctx)
}

func (api *API) logout(response http.ResponseWriter, request *http.Request) {
	cookie, err := request.Cookie(sessionCookieName)
	if err == nil {
		token := auth.SessionToken(cookie.Value)
		if revokeErr := api.revokeCallSessionToken(
			request.Context(),
			token,
		); revokeErr != nil {
			api.logger.Error("end calls for logged-out session", "error", revokeErr)
		}
		if err := api.authenticator.Logout(request.Context(), token); err != nil {
			api.logger.Error("logout failed", "error", err)
			writeError(response, http.StatusServiceUnavailable, "authentication_unavailable", "Authentication is unavailable", "")
			return
		}
	}
	api.clearAuthCookies(response)
	response.Header().Set("Cache-Control", "no-store")
	response.WriteHeader(http.StatusNoContent)
}

func (api *API) accountPassword(response http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodPut {
		response.Header().Set("Allow", http.MethodPut)
		writeError(response, http.StatusMethodNotAllowed, "method_not_allowed", "Only PUT is supported", "")
		return
	}

	var input changePasswordRequest
	if !decodeJSONBody(response, request, &input) {
		return
	}

	select {
	case api.loginSlots <- struct{}{}:
		defer func() { <-api.loginSlots }()
	default:
		writeError(response, http.StatusTooManyRequests, "password_change_busy", "Another password operation is in progress", "")
		return
	}

	err := api.authenticator.ChangePassword(
		request.Context(),
		input.CurrentPassword,
		input.NewPassword,
	)
	switch {
	case err == nil:
		var revokeErr error
		if principal, ok := auth.PrincipalFromContext(request.Context()); ok {
			revokeErr = api.revokeCallSubject(request.Context(), principal.UserID)
		} else if holderID, holderErr := api.callLeaseHolder(request.Context()); holderErr == nil {
			revokeErr = api.revokeCallHolder(request.Context(), holderID)
		}
		if revokeErr != nil {
			api.logger.Error("end calls after password change", "error", revokeErr)
		}
		api.publishDurableChange()
		api.clearAuthCookies(response)
		response.Header().Set("Cache-Control", "no-store")
		response.WriteHeader(http.StatusNoContent)
	case errors.Is(err, auth.ErrInvalidCredentials):
		writeError(response, http.StatusBadRequest, "invalid_current_password", "Current password is incorrect", "current_password")
	case errors.Is(err, auth.ErrPasswordTooShort):
		writeError(response, http.StatusUnprocessableEntity, "password_too_short", "New password must contain at least 8 characters", "new_password")
	case errors.Is(err, auth.ErrPasswordTooLong):
		writeError(response, http.StatusUnprocessableEntity, "password_too_long", "New password cannot exceed 1024 bytes", "new_password")
	case errors.Is(err, auth.ErrPasswordInvalid):
		writeError(response, http.StatusUnprocessableEntity, "password_invalid", "New password contains unsupported characters", "new_password")
	case errors.Is(err, auth.ErrPasswordUnchanged):
		writeError(response, http.StatusUnprocessableEntity, "password_unchanged", "New password must differ from the current password", "new_password")
	default:
		api.logger.Error("change administrator password", "error", err)
		writeError(response, http.StatusServiceUnavailable, "authentication_unavailable", "Authentication is unavailable", "")
	}
}

func (api *API) authorizeAPI(response http.ResponseWriter, request *http.Request) bool {
	if len(request.Header.Values("Authorization")) > 0 {
		return api.authorizeMobileAPI(response, request)
	}
	if api.authenticator == nil {
		return true
	}
	sessionToken, authentication, ok, _ := api.requestAuthentication(
		response,
		request,
		true,
	)
	if !ok {
		return false
	}
	ctx := contextWithCallLeaseSession(request.Context(), sessionToken)
	principal, exists := authentication.Principal()
	if exists {
		ctx = auth.ContextWithPrincipal(ctx, principal)
	} else if api.authenticatorRequiresPrincipal() {
		// Handlers treat a missing principal as unrestricted single-admin
		// access. A multi-user session must never reach them without one.
		api.logger.Error("authenticated session has no user principal")
		writeError(response, http.StatusUnauthorized, "authentication_required", "Authentication is required", "")
		return false
	}
	*request = *request.WithContext(ctx)
	if request.Method == http.MethodGet || request.Method == http.MethodHead || request.Method == http.MethodOptions {
		return true
	}
	if err := authentication.VerifyCSRF(auth.CSRFToken(request.Header.Get(csrfHeaderName))); err != nil {
		writeError(response, http.StatusForbidden, "csrf_failed", "CSRF token is missing or invalid", "")
		return false
	}
	return true
}

type principalRequirement interface {
	RequiresPrincipal() bool
}

func (api *API) authenticatorRequiresPrincipal() bool {
	requirement, ok := api.authenticator.(principalRequirement)
	return ok && requirement.RequiresPrincipal()
}

func (api *API) requestAuthentication(
	response http.ResponseWriter,
	request *http.Request,
	writeFailure bool,
) (auth.SessionToken, auth.Authentication, bool, bool) {
	cookie, err := request.Cookie(sessionCookieName)
	if err != nil || cookie.Value == "" {
		if writeFailure {
			writeError(response, http.StatusUnauthorized, "authentication_required", "Authentication is required", "")
		}
		return "", auth.Authentication{}, false, writeFailure
	}
	token := auth.SessionToken(cookie.Value)
	authentication, err := api.authenticator.Authenticate(
		auth.ContextWithSessionClient(request.Context(), requestSessionClient(request)),
		token,
	)
	if err == nil {
		return token, authentication, true, false
	}
	if request.Context().Err() != nil || errors.Is(err, context.Canceled) {
		return "", auth.Authentication{}, false, true
	}
	if errors.Is(err, auth.ErrUnauthenticated) ||
		errors.Is(err, auth.ErrInvalidSessionToken) ||
		errors.Is(err, auth.ErrInvalidSessionRecord) {
		if revokeErr := api.revokeCallSessionToken(
			request.Context(),
			token,
		); revokeErr != nil {
			api.logger.Error("end calls for invalid session", "error", revokeErr)
		}
		if logoutErr := api.authenticator.Logout(request.Context(), token); logoutErr != nil {
			api.logger.Warn("remove invalid session", "error", logoutErr)
		}
		api.clearAuthCookies(response)
		if writeFailure {
			writeError(response, http.StatusUnauthorized, "authentication_required", "Authentication is required", "")
		}
		return "", auth.Authentication{}, false, writeFailure
	}
	api.logger.Error("authenticate request", "error", err)
	writeError(response, http.StatusServiceUnavailable, "authentication_unavailable", "Authentication is unavailable", "")
	return "", auth.Authentication{}, false, true
}

func (api *API) setAuthCookies(response http.ResponseWriter, result auth.LoginResult) {
	api.setAuthCookieValues(response, result.SessionToken, result.CSRFToken)
}

func (api *API) setAuthCookieValues(
	response http.ResponseWriter,
	sessionToken auth.SessionToken,
	csrfToken auth.CSRFToken,
) {
	maxAge := int(persistentCookieLifetime.Seconds())
	expiresAt := time.Now().UTC().Add(persistentCookieLifetime)
	http.SetCookie(response, &http.Cookie{
		Name:     sessionCookieName,
		Value:    string(sessionToken),
		Path:     "/",
		Expires:  expiresAt,
		MaxAge:   maxAge,
		HttpOnly: true,
		Secure:   api.secureCookies,
		SameSite: http.SameSiteStrictMode,
	})
	http.SetCookie(response, &http.Cookie{
		Name:     csrfCookieName,
		Value:    string(csrfToken),
		Path:     "/",
		Expires:  expiresAt,
		MaxAge:   maxAge,
		HttpOnly: false,
		Secure:   api.secureCookies,
		SameSite: http.SameSiteStrictMode,
	})
}

func requestSessionClient(request *http.Request) auth.SessionClient {
	return auth.SessionClient{
		UserAgent:  request.UserAgent(),
		AccessIP:   requestClientIP(request),
		AccessHost: request.Host,
	}
}

func requestClientIP(request *http.Request) string {
	for _, header := range []string{"X-ModemDeck-Client-IP", "X-Real-IP"} {
		if value := strings.TrimSpace(request.Header.Get(header)); value != "" {
			if address := net.ParseIP(value); address != nil {
				return address.String()
			}
		}
	}
	remoteAddress := strings.TrimSpace(request.RemoteAddr)
	if host, _, err := net.SplitHostPort(remoteAddress); err == nil {
		if address := net.ParseIP(host); address != nil {
			return address.String()
		}
	}
	if address := net.ParseIP(remoteAddress); address != nil {
		return address.String()
	}
	return ""
}

func (api *API) clearAuthCookies(response http.ResponseWriter) {
	for _, name := range []string{sessionCookieName, csrfCookieName} {
		http.SetCookie(response, &http.Cookie{
			Name:     name,
			Value:    "",
			Path:     "/",
			MaxAge:   -1,
			HttpOnly: name == sessionCookieName,
			Secure:   api.secureCookies,
			SameSite: http.SameSiteStrictMode,
		})
	}
}
