package main

import (
	"context"
	"errors"
	"log/slog"
	"testing"
	"testing/synctest"
	"time"
)

type purgeRecorder chan time.Duration

func (recorder purgeRecorder) PurgeOldRecords(_ context.Context, before time.Time) error {
	recorder <- time.Since(before)
	return errors.New("database is locked")
}

func TestOldRecordsAreRemovedAtStartupAndEveryDay(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		recorder, started := make(purgeRecorder), time.Now()
		go purgeOldRecords(t.Context(), recorder, slog.New(slog.DiscardHandler))
		for day := range 3 {
			if age := <-recorder; age != oldRecordRetention || time.Since(started) != time.Duration(day)*24*time.Hour {
				t.Fatalf("after %v: removed records older than %v", time.Since(started), age)
			}
		}
	})
}

func TestHostAgentRequestTimeoutExceedsSingleReadBudget(t *testing.T) {
	const (
		agentSingleReadBudget = 10 * time.Second
		maximumBoundedTimeout = 30 * time.Second
	)
	if hostAgentRequestTimeout <= agentSingleReadBudget {
		t.Fatalf(
			"hostAgentRequestTimeout = %s, must exceed %s",
			hostAgentRequestTimeout,
			agentSingleReadBudget,
		)
	}
	if hostAgentRequestTimeout > maximumBoundedTimeout {
		t.Fatalf(
			"hostAgentRequestTimeout = %s, exceeds bounded maximum %s",
			hostAgentRequestTimeout,
			maximumBoundedTimeout,
		)
	}
}
