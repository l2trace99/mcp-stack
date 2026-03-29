package tracker

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"time"

	"github.com/l2trace99/mcp-stack/token_tracking/internal/counters"
)

// Event holds all fields for a single usage event.
type Event struct {
	EventID      string
	CreatedAt    time.Time
	MachineID    string
	MachineAlias string
	ProjectID    string
	ProjectName  string
	SessionID    string
	RequestID    string
	Provider     string
	Model        string

	// Estimated tokens (always present; derived from char counts when actual not available)
	EstInput      int
	EstOutput     int
	EstCacheRead  int
	EstCacheWrite int

	// Actual tokens from API response (-1 = not provided)
	ActualInput      int
	ActualOutput     int
	ActualCacheRead  int
	ActualCacheWrite int

	// Raw char counts used to derive estimates
	InputChars  int
	OutputChars int

	DurationMs   int64
	Status       string // "ok" | "error"
	ErrorType    string
	ToolName     string
	WorkflowName string
	Metadata     map[string]any
}

// NewEvent constructs an Event with sensible defaults and derived estimates.
func NewEvent(machineID, machineAlias, projectID, projectName string) Event {
	return Event{
		EventID:          fmt.Sprintf("%d", time.Now().UnixNano()),
		CreatedAt:        time.Now().UTC(),
		MachineID:        machineID,
		MachineAlias:     machineAlias,
		ProjectID:        projectID,
		ProjectName:      projectName,
		Provider:         "anthropic",
		Status:           "ok",
		ActualInput:      -1,
		ActualOutput:     -1,
		ActualCacheRead:  -1,
		ActualCacheWrite: -1,
		Metadata:         map[string]any{},
	}
}

// SetChars sets raw char counts and derives token estimates.
func (e *Event) SetChars(inputChars, outputChars int) {
	e.InputChars = inputChars
	e.OutputChars = outputChars
	e.EstInput = counters.Estimate(inputChars)
	e.EstOutput = counters.Estimate(outputChars)
}

// Store writes the event to the database.
func Store(db *sql.DB, e Event) error {
	meta, err := json.Marshal(e.Metadata)
	if err != nil {
		meta = []byte("{}")
	}
	const q = `INSERT INTO usage_events (
		event_id, created_at, machine_id, machine_alias,
		project_id, project_name, session_id, request_id,
		provider, model,
		est_input, est_output, est_cache_read, est_cache_write,
		actual_input, actual_output, actual_cache_read, actual_cache_write,
		input_chars, output_chars,
		duration_ms, status, error_type, tool_name, workflow_name, metadata_json
	) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`
	_, err = db.Exec(q,
		e.EventID, e.CreatedAt.Format(time.RFC3339), e.MachineID, e.MachineAlias,
		e.ProjectID, e.ProjectName, e.SessionID, e.RequestID,
		e.Provider, e.Model,
		e.EstInput, e.EstOutput, e.EstCacheRead, e.EstCacheWrite,
		e.ActualInput, e.ActualOutput, e.ActualCacheRead, e.ActualCacheWrite,
		e.InputChars, e.OutputChars,
		e.DurationMs, e.Status, e.ErrorType, e.ToolName, e.WorkflowName, string(meta),
	)
	return err
}
