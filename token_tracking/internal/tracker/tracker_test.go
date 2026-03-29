package tracker_test

import (
	"database/sql"
	"os"
	"testing"

	"github.com/l2trace99/mcp-stack/token_tracking/internal/db"
	"github.com/l2trace99/mcp-stack/token_tracking/internal/tracker"
)

func openTestDB(t *testing.T) *db.DB {
	t.Helper()
	f, err := os.CreateTemp(t.TempDir(), "test-*.db")
	if err != nil {
		t.Fatal(err)
	}
	f.Close()
	d, err := db.Open(f.Name())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { d.Close() })
	return d
}

func TestStoreAndRetrieve(t *testing.T) {
	d := openTestDB(t)

	ev := tracker.NewEvent("machine1", "host.local", "proj1", "my-project")
	ev.Model = "claude-sonnet-4-6"
	ev.SessionID = "sess-abc"
	ev.ActualInput = 500
	ev.ActualOutput = 200
	ev.SetChars(2000, 800)

	if err := tracker.Store(d.DB, ev); err != nil {
		t.Fatalf("Store: %v", err)
	}

	var count int
	if err := d.QueryRow(`SELECT COUNT(*) FROM usage_events`).Scan(&count); err != nil {
		t.Fatal(err)
	}
	if count != 1 {
		t.Errorf("expected 1 row, got %d", count)
	}

	var model, sessionID string
	var actualInput int
	err := d.QueryRow(`SELECT model, session_id, actual_input FROM usage_events WHERE event_id = ?`, ev.EventID).
		Scan(&model, &sessionID, &actualInput)
	if err != nil {
		t.Fatal(err)
	}
	if model != "claude-sonnet-4-6" {
		t.Errorf("model: got %q", model)
	}
	if sessionID != "sess-abc" {
		t.Errorf("session_id: got %q", sessionID)
	}
	if actualInput != 500 {
		t.Errorf("actual_input: got %d", actualInput)
	}
}

func TestStoreDuplicateEventID(t *testing.T) {
	d := openTestDB(t)
	ev := tracker.NewEvent("m", "h", "p", "proj")
	ev.EventID = "fixed-id"

	if err := tracker.Store(d.DB, ev); err != nil {
		t.Fatal(err)
	}
	// Second insert with same event_id should fail (PRIMARY KEY constraint)
	if err := tracker.Store(d.DB, ev); err == nil {
		t.Error("expected error on duplicate event_id, got nil")
	}
}

func TestNewEventDefaults(t *testing.T) {
	ev := tracker.NewEvent("m", "h", "p", "proj")
	if ev.Status != "ok" {
		t.Errorf("default status: got %q", ev.Status)
	}
	if ev.ActualInput != -1 {
		t.Errorf("default actual_input: got %d", ev.ActualInput)
	}
	if ev.Provider != "anthropic" {
		t.Errorf("default provider: got %q", ev.Provider)
	}
}

func TestSetChars(t *testing.T) {
	ev := tracker.NewEvent("m", "h", "p", "proj")
	ev.SetChars(400, 800)
	if ev.EstInput != 100 {
		t.Errorf("est_input: want 100, got %d", ev.EstInput)
	}
	if ev.EstOutput != 200 {
		t.Errorf("est_output: want 200, got %d", ev.EstOutput)
	}
}

func TestDailySummaryView(t *testing.T) {
	d := openTestDB(t)

	store := func(model string, input, output int) {
		ev := tracker.NewEvent("m", "h", "p", "proj")
		ev.Model = model
		ev.ActualInput = input
		ev.ActualOutput = output
		ev.EstInput = input
		ev.EstOutput = output
		if err := tracker.Store(d.DB, ev); err != nil {
			t.Fatal(err)
		}
	}

	store("claude-sonnet-4-6", 100, 50)
	store("claude-sonnet-4-6", 200, 80)

	var totalIn, totalOut int64
	err := d.QueryRow(`
		SELECT SUM(total_input), SUM(total_output)
		FROM daily_summary
		WHERE project_name = 'proj' AND model = 'claude-sonnet-4-6'
	`).Scan(&totalIn, &totalOut)
	if err != nil && err != sql.ErrNoRows {
		t.Fatal(err)
	}
	if totalIn != 300 {
		t.Errorf("total_input: want 300, got %d", totalIn)
	}
	if totalOut != 130 {
		t.Errorf("total_output: want 130, got %d", totalOut)
	}
}
