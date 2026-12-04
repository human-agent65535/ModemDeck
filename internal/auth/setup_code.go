package auth

import (
	"crypto/sha256"
	"crypto/subtle"
	"fmt"
	"os"
	"strings"
	"unicode/utf8"
)

// MinimumSetupCodeRunes is the shortest one-time setup code accepted from the
// installer's setup code file.
const MinimumSetupCodeRunes = 16

// SetupCode is the one-time code that first administrator setup must present.
// The zero value is an unconfigured code that matches nothing.
type SetupCode struct {
	digest     [sha256.Size]byte
	configured bool
}

// LoadSetupCodeFile reads the setup code from path. Surrounding whitespace is
// ignored; the remaining code must contain at least MinimumSetupCodeRunes.
func LoadSetupCodeFile(path string) (SetupCode, error) {
	content, err := os.ReadFile(path)
	if err != nil {
		return SetupCode{}, fmt.Errorf("read setup code file: %w", err)
	}
	code := strings.TrimSpace(string(content))
	if !utf8.ValidString(code) || utf8.RuneCountInString(code) < MinimumSetupCodeRunes {
		return SetupCode{}, fmt.Errorf(
			"setup code file %s must contain at least %d characters",
			path,
			MinimumSetupCodeRunes,
		)
	}
	return SetupCode{digest: sha256.Sum256([]byte(code)), configured: true}, nil
}

// Configured reports whether a setup code was loaded.
func (c SetupCode) Configured() bool {
	return c.configured
}

// Matches compares candidate with the setup code in constant time. Both values
// are compared as digests, so neither the length nor a shared prefix of the
// candidate affects the comparison time.
func (c SetupCode) Matches(candidate string) bool {
	digest := sha256.Sum256([]byte(candidate))
	return subtle.ConstantTimeCompare(digest[:], c.digest[:]) == 1 && c.configured
}
