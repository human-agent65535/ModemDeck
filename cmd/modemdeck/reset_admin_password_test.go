package main

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/mobilepairing"
	"github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
)

// runningServer opens the database as the server that keeps running does.
func runningServer(t *testing.T, path string) (*store.Store, *auth.Service) {
	t.Helper()
	db, err := database.Open(t.Context(), database.Config{TargetPath: path})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	repository, err := store.New(db)
	if err != nil {
		t.Fatal(err)
	}
	authenticator, err := auth.NewService(repository)
	if err != nil {
		t.Fatal(err)
	}
	return repository, authenticator
}

func TestResetAdminPasswordLetsTheAdministratorBackIn(t *testing.T) {
	path := filepath.Join(t.TempDir(), "modemdeck.db")
	t.Setenv("MODEMDECK_DATABASE_PATH", path)
	ctx := t.Context()
	repository, server := runningServer(t, path)
	if err := server.Setup(ctx, "admin", "forgotten password"); err != nil {
		t.Fatal(err)
	}
	if _, err := repository.UpdateMember(ctx, auth.InitialAdminUserID, store.UpdateMemberInput{
		Username: "owner", Enabled: true, Revision: 1,
	}); err != nil {
		t.Fatal(err)
	}
	adminSession, err := server.Login(ctx, "owner", "forgotten password")
	if err != nil {
		t.Fatal(err)
	}
	phone := mobilepairing.TokenDigest(sha256.Sum256([]byte("paired phone")))
	if _, err := repository.CreateIOSPairingCredential(ctx, auth.InitialAdminUserID, phone); err != nil {
		t.Fatal(err)
	}
	if _, paired, err := repository.IOSPairingPrincipalByTokenDigest(ctx, phone); err != nil || !paired {
		t.Fatalf("the phone is not paired (%t, %v)", paired, err)
	}
	memberHash, err := auth.HashPassword("password of the member")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := repository.CreateMember(ctx, store.CreateMemberInput{Username: "member", PasswordHash: memberHash}); err != nil {
		t.Fatal(err)
	}
	memberSession, err := server.Login(ctx, "member", "password of the member")
	if err != nil {
		t.Fatal(err)
	}

	var output bytes.Buffer
	if err := resetAdminPassword(ctx, nil, &output); err != nil {
		t.Fatal(err)
	}
	password := regexp.MustCompile(`(?m)^\s*([a-z2-9]{4}(?:-[a-z2-9]{4}){3})$`).FindStringSubmatch(output.String())
	if password == nil || !strings.Contains(output.String(), `"owner"`) {
		t.Fatalf("output does not name the account and its password:\n%s", output.String())
	}
	if _, err := server.Login(ctx, "owner", password[1]); err != nil {
		t.Fatalf("the new password is refused: %v", err)
	}
	if _, err := server.Login(ctx, "owner", "forgotten password"); !errors.Is(err, auth.ErrInvalidCredentials) {
		t.Fatalf("login with the old password = %v, want it refused", err)
	}
	if _, err := server.Authenticate(ctx, adminSession.SessionToken); !errors.Is(err, auth.ErrUnauthenticated) {
		t.Fatalf("the old login = %v, want it ended", err)
	}
	if _, paired, err := repository.IOSPairingPrincipalByTokenDigest(ctx, phone); err != nil || paired {
		t.Fatalf("the phone is still paired (%t, %v)", paired, err)
	}
	if _, err := server.Authenticate(ctx, memberSession.SessionToken); err != nil {
		t.Fatalf("the member was signed out: %v", err)
	}
	if _, err := server.Login(ctx, "member", "password of the member"); err != nil {
		t.Fatalf("the password of the member changed: %v", err)
	}

	output.Reset()
	if err := resetAdminPassword(ctx, nil, &output); err != nil || strings.Contains(output.String(), password[1]) {
		t.Fatalf("a second reset gives the same password again (%v)", err)
	}
}

func TestResetAdminPasswordRefusesArguments(t *testing.T) {
	path := filepath.Join(t.TempDir(), "modemdeck.db")
	t.Setenv("MODEMDECK_DATABASE_PATH", path)
	_, server := runningServer(t, path)
	if err := server.Setup(t.Context(), "admin", "remembered password"); err != nil {
		t.Fatal(err)
	}
	for _, argument := range []string{"help", "admin"} {
		var output bytes.Buffer
		if err := resetAdminPassword(t.Context(), []string{argument}, &output); err == nil || output.Len() > 0 {
			t.Errorf("reset-admin-password %s = %v and prints %q, want it refused", argument, err, output.String())
		}
		if _, err := server.Login(t.Context(), "admin", "remembered password"); err != nil {
			t.Fatalf("reset-admin-password %s changed the password: %v", argument, err)
		}
	}
}

func TestResetAdminPasswordWithoutAnAdministrator(t *testing.T) {
	path := filepath.Join(t.TempDir(), "modemdeck.db")
	t.Setenv("MODEMDECK_DATABASE_PATH", path)
	var output bytes.Buffer
	if err := resetAdminPassword(t.Context(), nil, &output); err == nil {
		t.Fatalf("a database that does not exist was reset: %s", output.String())
	}
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the command left a database behind (%v)", err)
	}

	runningServer(t, path)
	if err := resetAdminPassword(t.Context(), nil, &output); !errors.Is(err, auth.ErrNotConfigured) {
		t.Fatalf("reset before the first setup = %v, want %v", err, auth.ErrNotConfigured)
	}
	if output.Len() > 0 {
		t.Fatalf("the command printed %q without changing anything", output.String())
	}
}

func TestMistypedCommandDoesNotStartAServer(t *testing.T) {
	const command = "reset-admin-pasword"
	if os.Getenv("MODEMDECK_TEST_MAIN") != "" {
		os.Args = []string{"modemdeck", command}
		main()
		return
	}
	run := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^"+t.Name()+"$")
	run.Env = append(os.Environ(), "MODEMDECK_TEST_MAIN=1", "MODEMDECK_DATABASE_PATH="+filepath.Join(t.TempDir(), "modemdeck.db"))
	output, err := run.CombinedOutput()
	if err == nil || !strings.Contains(string(output), command) {
		t.Fatalf("the server does not refuse %q (%v):\n%s", command, err, output)
	}
}
