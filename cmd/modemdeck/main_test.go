package main

import (
	"context"
	"errors"
	"log/slog"
	"testing"
	"testing/synctest"
	"time"
)

type purgeRecorder struct{ ages []time.Duration }

func (recorder *purgeRecorder) PurgeOldRecords(_ context.Context, before time.Time) error {
	recorder.ages = append(recorder.ages, time.Since(before))
	return errors.New("database is locked")
}

func TestOldRecordsAreRemovedAtStartupAndEveryDay(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		recorder := &purgeRecorder{}
		go purgeOldRecords(t.Context(), recorder, slog.New(slog.DiscardHandler))
		for day := range 3 {
			synctest.Wait()
			if len(recorder.ages) != day+1 || recorder.ages[day] != oldRecordRetention {
				t.Fatalf("day %d: removed records older than %v", day, recorder.ages)
			}
			time.Sleep(24 * time.Hour)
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
