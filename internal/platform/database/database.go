package database

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"modernc.org/sqlite"

	"github.com/human-agent65535/modemdeck/internal/textsearch"
)

// text_contains(text, query) searches for a query from textsearch.Fold. LOWER
// and LIKE of SQLite know only the letters A to Z:
// https://www.sqlite.org/lang_corefunc.html#lower
func init() {
	sqlite.MustRegisterDeterministicScalarFunction(
		"text_contains",
		2,
		func(_ *sqlite.FunctionContext, arguments []driver.Value) (driver.Value, error) {
			text, _ := arguments[0].(string)
			query, _ := arguments[1].(string)
			return textsearch.Contains(text, query), nil
		},
	)
}

type Config struct {
	TargetPath string
}

const (
	DefaultPath = "data/modemdeck.db"

	// SQLite still permits only one writer at a time. A small pool lets WAL
	// serve concurrent readers without multiplying write-lock contention.
	defaultMaxOpenConnections = 4
	sqliteBusyTimeoutMillis   = 5000
)

func Open(ctx context.Context, config Config) (*sql.DB, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	config = normalizeConfig(config)

	if err := os.MkdirAll(filepath.Dir(config.TargetPath), 0o755); err != nil {
		return nil, fmt.Errorf("create database directory: %w", err)
	}

	database, err := sql.Open("sqlite", sqliteDataSourceName(config.TargetPath))
	if err != nil {
		return nil, fmt.Errorf("open sqlite database: %w", err)
	}
	database.SetMaxOpenConns(defaultMaxOpenConnections)
	database.SetMaxIdleConns(defaultMaxOpenConnections)
	database.SetConnMaxLifetime(0)

	closeOnError := func(openErr error) (*sql.DB, error) {
		if closeErr := database.Close(); closeErr != nil {
			openErr = fmt.Errorf("%w; close database: %v", openErr, closeErr)
		}
		return nil, openErr
	}
	if err := database.PingContext(ctx); err != nil {
		return closeOnError(fmt.Errorf("ping sqlite database: %w", err))
	}
	if _, err := InitializeSchema(ctx, database); err != nil {
		return closeOnError(err)
	}
	return database, nil
}

func normalizeConfig(config Config) Config {
	config.TargetPath = strings.TrimSpace(config.TargetPath)
	if config.TargetPath == "" {
		config.TargetPath = DefaultPath
	}
	return config
}

func sqliteDataSourceName(targetPath string) string {
	parameters := url.Values{}
	parameters.Set("_busy_timeout", fmt.Sprint(sqliteBusyTimeoutMillis))
	parameters.Set("_foreign_keys", "on")
	parameters.Set("_journal_mode", "WAL")
	parameters.Set("_synchronous", "NORMAL")
	// The busy timeout does not apply when a transaction that has already read
	// asks for the write lock, so take the lock at the start. Read-only
	// transactions stay deferred:
	// https://pkg.go.dev/modernc.org/sqlite#Driver.Open
	parameters.Set("_txlock", "immediate")

	separator := "?"
	if strings.ContainsRune(targetPath, '?') {
		separator = "&"
	}
	return targetPath + separator + parameters.Encode()
}

func CloseWithTimeout(database *sql.DB, timeout time.Duration) error {
	if database == nil {
		return nil
	}
	if timeout <= 0 {
		timeout = 5 * time.Second
	}
	done := make(chan error, 1)
	go func() {
		done <- database.Close()
	}()
	select {
	case err := <-done:
		return err
	case <-time.After(timeout):
		return fmt.Errorf("close database: timeout after %s", timeout)
	}
}
