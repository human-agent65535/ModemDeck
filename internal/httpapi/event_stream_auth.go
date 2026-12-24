package httpapi

import (
	"errors"
	"net/http"
	"time"

	"github.com/human-agent65535/modemdeck/internal/auth"
)

var errCurrentStreamAdminRequired = errors.New("current session is not an administrator")

const eventStreamAuthenticationInterval = 15 * time.Second

func (api *API) authorizeEventStream(
	response http.ResponseWriter,
	request *http.Request,
	requireAdmin bool,
) (auth.Principal, bool) {
	var principal auth.Principal
	if isMobileRequest(request) || api.authenticator == nil {
		current, err := api.currentStreamPrincipal(request)
		if err != nil {
			writeError(response, http.StatusUnauthorized, "authentication_required", "Authentication is required", "")
			return auth.Principal{}, false
		}
		principal = current
	} else {
		_, authentication, ok, _ := api.requestAuthentication(response, request, true)
		if !ok {
			return auth.Principal{}, false
		}
		principal = authentication.Principal()
	}
	if requireAdmin && !principal.IsAdmin() {
		writeError(response, http.StatusForbidden, "admin_required", "Administrator access is required", "")
		return auth.Principal{}, false
	}
	return principal, true
}

func (api *API) currentStreamAccess(
	request *http.Request,
	requireAdmin bool,
) (auth.Principal, error) {
	principal, err := api.currentStreamPrincipal(request)
	if err != nil {
		return auth.Principal{}, err
	}
	if requireAdmin && !principal.IsAdmin() {
		return auth.Principal{}, errCurrentStreamAdminRequired
	}
	return principal, nil
}

func (api *API) currentStreamPrincipal(request *http.Request) (auth.Principal, error) {
	if isMobileRequest(request) {
		return api.currentMobilePrincipal(request.Context())
	}
	if api.authenticator == nil {
		principal, _ := auth.PrincipalFromContext(api.withTestPrincipal(request.Context()))
		return principal, nil
	}
	cookie, err := request.Cookie(sessionCookieName)
	if err != nil {
		return auth.Principal{}, err
	}
	authentication, err := api.authenticator.Authenticate(
		request.Context(),
		auth.SessionToken(cookie.Value),
	)
	if err != nil {
		return auth.Principal{}, err
	}
	return authentication.Principal(), nil
}
