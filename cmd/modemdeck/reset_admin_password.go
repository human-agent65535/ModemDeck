package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/platform/database"
	"github.com/human-agent65535/modemdeck/internal/store"
)

const resetAdminPasswordCommand = "reset-admin-password"

// resetAdminPassword works on the database of a server that keeps running, as in
// docker exec modemdeck-api modemdeck reset-admin-password.
func resetAdminPassword(ctx context.Context, arguments []string, output io.Writer) error {
	flags := flag.NewFlagSet(resetAdminPasswordCommand, flag.ExitOnError)
	path := databasePathFlag(flags)
	_ = flags.Parse(arguments)
	if flags.NArg() > 0 {
		return fmt.Errorf("unexpected argument %q, nothing was changed: there is only one administrator, so %s takes no name",
			flags.Arg(0), resetAdminPasswordCommand)
	}
	if _, err := os.Stat(*path); err != nil {
		return fmt.Errorf("find the database: %w", err)
	}
	db, err := database.Open(ctx, database.Config{TargetPath: *path})
	if err != nil {
		return fmt.Errorf("open the database: %w", err)
	}
	defer db.Close()
	repository, err := store.New(db)
	if err != nil {
		return err
	}
	authenticator, err := auth.NewService(repository)
	if err != nil {
		return err
	}
	username, password, err := authenticator.ResetAdminPassword(ctx)
	if errors.Is(err, auth.ErrNotConfigured) {
		return fmt.Errorf("there is no administrator yet, open the web page to create one: %w", err)
	}
	if err != nil {
		return err
	}
	_, err = fmt.Fprintf(output, `New password of the administrator %q:

    %s

Every browser that was signed in to this account is signed out, and its iPhones
and iPads have to be paired again. Change the password under Settings > Security.
If signing in still fails because of too many attempts, wait a minute.
`, username, password)
	return err
}
