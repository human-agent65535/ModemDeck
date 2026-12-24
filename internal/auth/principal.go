package auth

import (
	"context"
	"time"
)

const InitialAdminUserID = "user_admin"

type Role string

const (
	RoleAdmin  Role = "admin"
	RoleMember Role = "member"
)

type Principal struct {
	UserID            string
	Username          string
	Role              Role
	ProfileContactID  string
	IOSPairingEnabled bool
	AllowedLineIDs    []string
}

func (p Principal) IsAdmin() bool {
	return p.Role == RoleAdmin
}

func (p Principal) CanAccessLine(lineID string) bool {
	for _, allowed := range p.AllowedLineIDs {
		if allowed == lineID {
			return true
		}
	}
	return false
}

func (p Principal) Copy() Principal {
	result := p
	result.AllowedLineIDs = append([]string(nil), p.AllowedLineIDs...)
	return result
}

type principalContextKey struct{}

func ContextWithPrincipal(ctx context.Context, principal Principal) context.Context {
	return context.WithValue(ctx, principalContextKey{}, principal.Copy())
}

func PrincipalFromContext(ctx context.Context) (Principal, bool) {
	principal, ok := ctx.Value(principalContextKey{}).(Principal)
	if !ok || principal.UserID == "" {
		return Principal{}, false
	}
	return principal.Copy(), true
}

type UserCredentials struct {
	ID           string
	Username     string
	PasswordHash string
	Role         Role
	Enabled      bool
}

// UserSessionRecord is the complete session representation exposed to the
// persistence layer. It deliberately contains digests rather than either
// plaintext token.
type UserSessionRecord struct {
	UserID             string
	SessionTokenDigest SessionTokenDigest
	CSRFTokenDigest    CSRFTokenDigest
	CreatedAt          time.Time
	LastSeenAt         time.Time
	UserAgent          string
	AccessIP           string
	AccessHost         string
}
