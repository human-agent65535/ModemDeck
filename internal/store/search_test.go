package store

import (
	"context"
	"testing"
)

func TestEveryListFindsAContactWhoseNameHasAccents(t *testing.T) {
	t.Parallel()
	repository := newHardwareTestStore(t)
	const number, at = "+12025550106", "2026-12-20T01:02:03Z"
	if _, err := repository.database.Exec(`
		INSERT INTO contacts (id, display_name) VALUES ('contact', 'Đặng Minh');
		INSERT INTO contact_phones (id, contact_id, original_number, canonical_e164, region, is_primary)
			VALUES ('phone', 'contact', '202-555-0106', ?, 'US', 1)
	`, number); err != nil {
		t.Fatal(err)
	}
	insertTestThread(t, repository.database, "line_main", number, 1, "Hello", at)
	insertTestCall(t, repository.database, "call", "line_main", number, at)
	insertTestRecording(t, repository.database, "recording", "call")

	ctx := context.Background()
	for _, list := range []struct {
		name string
		find func(string) (int, error)
	}{
		{"contacts", func(text string) (int, error) {
			found, err := repository.Contacts(ctx, ContactQuery{Search: text})
			return len(found), err
		}},
		{"conversations", func(text string) (int, error) {
			found, err := repository.MessageThreads(ctx, ThreadQuery{Search: text})
			return len(found), err
		}},
		{"calls", func(text string) (int, error) {
			found, err := repository.Calls(ctx, CallQuery{Search: text})
			return len(found), err
		}},
		{"recordings", func(text string) (int, error) {
			found, err := repository.RecordingEntries(ctx, RecordingQuery{Search: text})
			return len(found), err
		}},
	} {
		for text, want := range map[string]int{
			"Đặng": 1, "ĐẶNG MINH": 1, " dang ": 1, "2025550106": 1, "%": 0, "nobody": 0,
		} {
			if got, err := list.find(text); err != nil || got != want {
				t.Errorf("%s with %q = %d (%v), want %d", list.name, text, got, err, want)
			}
		}
	}
}
