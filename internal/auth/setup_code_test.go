package auth

import (
	"os"
	"path/filepath"
	"testing"
)

func TestLoadSetupCodeFileTrimsAndMatchesExactCode(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "setup-code")
	if err := os.WriteFile(path, []byte("  abcdefghijklmnop0123\n"), 0o600); err != nil {
		t.Fatalf("write setup code: %v", err)
	}
	code, err := LoadSetupCodeFile(path)
	if err != nil {
		t.Fatalf("LoadSetupCodeFile() error = %v", err)
	}
	if !code.Configured() {
		t.Fatal("Configured() = false, want true")
	}
	if !code.Matches("abcdefghijklmnop0123") {
		t.Fatal("Matches(exact code) = false")
	}
	for _, candidate := range []string{
		"",
		"abcdefghijklmnop012",
		"abcdefghijklmnop01234",
		"ABCDEFGHIJKLMNOP0123",
		"  abcdefghijklmnop0123\n",
	} {
		if code.Matches(candidate) {
			t.Fatalf("Matches(%q) = true", candidate)
		}
	}
}

func TestLoadSetupCodeFileRejectsShortOrMissingCode(t *testing.T) {
	t.Parallel()

	directory := t.TempDir()
	short := filepath.Join(directory, "short")
	if err := os.WriteFile(short, []byte("  0123456789abcde \n"), 0o600); err != nil {
		t.Fatalf("write setup code: %v", err)
	}
	if _, err := LoadSetupCodeFile(short); err == nil {
		t.Fatal("LoadSetupCodeFile(15 characters) error = nil")
	}
	if _, err := LoadSetupCodeFile(filepath.Join(directory, "missing")); err == nil {
		t.Fatal("LoadSetupCodeFile(missing file) error = nil")
	}
}

func TestUnconfiguredSetupCodeMatchesNothing(t *testing.T) {
	t.Parallel()

	var code SetupCode
	if code.Configured() {
		t.Fatal("zero SetupCode is configured")
	}
	if code.Matches("") {
		t.Fatal("zero SetupCode matched an empty candidate")
	}
}
