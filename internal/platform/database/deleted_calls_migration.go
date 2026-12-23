package database

import (
	"context"
	"database/sql"
	"fmt"
)

const deletedCallsTable = "modemdeck_deleted_calls"

func schemaBeforeDeletedCalls(current schemaShape) schemaShape {
	previous := cloneSchemaShape(current)
	delete(previous.tables, deletedCallsTable)
	return previous
}

func migrateDeletedCallsSchema(ctx context.Context, database *sql.DB) error {
	expected, err := expectedSchemaShape(ctx)
	if err != nil {
		return err
	}
	actual, err := readSchemaShape(ctx, database)
	if err != nil {
		return err
	}
	if _, exists := actual.tables[deletedCallsTable]; exists {
		return nil
	}
	if !schemaContains(schemaBeforeDeletedCalls(expected), actual) {
		return nil
	}
	if _, err := database.ExecContext(ctx, `
		CREATE TABLE modemdeck_deleted_calls (
			call_id TEXT PRIMARY KEY,
			deleted_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
		)`,
	); err != nil {
		return fmt.Errorf("migrate deleted calls: %w", err)
	}
	return nil
}
