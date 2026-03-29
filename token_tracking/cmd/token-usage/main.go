package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/l2trace99/mcp-stack/token_tracking/internal/config"
	"github.com/l2trace99/mcp-stack/token_tracking/internal/counters"
	"github.com/l2trace99/mcp-stack/token_tracking/internal/db"
	"github.com/l2trace99/mcp-stack/token_tracking/internal/graphs"
	"github.com/l2trace99/mcp-stack/token_tracking/internal/reports"
	"github.com/l2trace99/mcp-stack/token_tracking/internal/resolver"
	"github.com/l2trace99/mcp-stack/token_tracking/internal/tracker"
)

const usageText = `token-usage — local Claude token tracker

USAGE
  token-usage <command> [flags]

COMMANDS
  hook      Read Stop-hook JSON from stdin and record event (default when no args)
  ingest    Record a usage event via flags
  report    Show daily usage table
  compare   Cross-project totals
  graph     Emit SVG bar chart to stdout
  status    One-line DB health check
  migrate   Ensure DB schema is up to date (no-op, schema applied on open)
`

func main() {
	if len(os.Args) < 2 {
		// Called with no args — assume hook mode (Claude Code Stop hook)
		runHook()
		return
	}

	cmd := os.Args[1]
	args := os.Args[2:]

	switch cmd {
	case "hook":
		runHook()
	case "ingest":
		runIngest(args)
	case "report":
		runReport(args)
	case "compare":
		runCompare(args)
	case "graph":
		runGraph(args)
	case "status":
		d := mustOpen()
		defer d.Close()
		if err := reports.Status(d.DB, os.Stdout); err != nil {
			die(err)
		}
	case "migrate":
		d := mustOpen()
		d.Close()
		fmt.Println("Schema is up to date.")
	default:
		fmt.Fprintf(os.Stderr, "unknown command: %s\n\n%s", cmd, usageText)
		os.Exit(1)
	}
}

func mustOpen() *db.DB {
	cfg := config.Load()
	d, err := db.Open(cfg.DBPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: open db %s: %v\n", cfg.DBPath, err)
		os.Exit(1)
	}
	return d
}

func die(err error) {
	fmt.Fprintf(os.Stderr, "error: %v\n", err)
	os.Exit(1)
}

// hookPayload matches the JSON structure emitted by Claude Code Stop hooks.
type hookPayload struct {
	SessionID string `json:"session_id"`
	Model     string `json:"model"`
	// usage is present when the Anthropic API returns billing-accurate counts
	Usage *struct {
		InputTokens              int `json:"input_tokens"`
		OutputTokens             int `json:"output_tokens"`
		CacheCreationInputTokens int `json:"cache_creation_input_tokens"`
		CacheReadInputTokens     int `json:"cache_read_input_tokens"`
	} `json:"usage"`
	DurationMs       int64 `json:"duration_ms"`
	TotalInputChars  int   `json:"total_input_chars"`
	TotalOutputChars int   `json:"total_output_chars"`
}

// runHook reads a Claude Code Stop hook payload from stdin and stores the event.
// Hook binaries must not exit non-zero or they block Claude Code.
func runHook() {
	cfg := config.Load()
	d, err := db.Open(cfg.DBPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "token-usage hook: open db: %v\n", err)
		return
	}
	defer d.Close()

	var p hookPayload
	if err := json.NewDecoder(os.Stdin).Decode(&p); err != nil {
		fmt.Fprintf(os.Stderr, "token-usage hook: decode: %v\n", err)
		return
	}

	machineID := resolver.Machine()
	machineAlias := resolver.MachineAlias()
	projectID, projectName := resolver.Project()

	ev := tracker.NewEvent(machineID, machineAlias, projectID, projectName)
	ev.EventID = fmt.Sprintf("%s-%d", p.SessionID, time.Now().UnixNano())
	ev.SessionID = p.SessionID
	ev.Model = p.Model
	ev.DurationMs = p.DurationMs

	if p.Usage != nil {
		ev.ActualInput = p.Usage.InputTokens
		ev.ActualOutput = p.Usage.OutputTokens
		ev.ActualCacheRead = p.Usage.CacheReadInputTokens
		ev.ActualCacheWrite = p.Usage.CacheCreationInputTokens
		ev.EstInput = p.Usage.InputTokens
		ev.EstOutput = p.Usage.OutputTokens
	} else {
		// Derive estimates from char counts when billing data not available
		ev.SetChars(p.TotalInputChars, p.TotalOutputChars)
	}

	if err := tracker.Store(d.DB, ev); err != nil {
		fmt.Fprintf(os.Stderr, "token-usage hook: store: %v\n", err)
	}
}

func runIngest(args []string) {
	d := mustOpen()
	defer d.Close()

	fs := flag.NewFlagSet("ingest", flag.ExitOnError)
	sessionID := fs.String("session", "", "session ID")
	requestID := fs.String("request", "", "request ID")
	model := fs.String("model", "", "model name")
	actualInput := fs.Int("input", -1, "actual input tokens (-1=unknown)")
	actualOutput := fs.Int("output", -1, "actual output tokens (-1=unknown)")
	inputChars := fs.Int("ichars", 0, "input character count")
	outputChars := fs.Int("ochars", 0, "output character count")
	durationMs := fs.Int64("ms", 0, "duration in milliseconds")
	toolName := fs.String("tool", "", "tool name")
	workflowName := fs.String("workflow", "", "workflow name")
	status := fs.String("status", "ok", "ok|error")
	errType := fs.String("errtype", "", "error type")
	_ = fs.Parse(args)

	machineID := resolver.Machine()
	machineAlias := resolver.MachineAlias()
	projectID, projectName := resolver.Project()

	ev := tracker.NewEvent(machineID, machineAlias, projectID, projectName)
	ev.SessionID = *sessionID
	ev.RequestID = *requestID
	ev.Model = *model
	ev.ActualInput = *actualInput
	ev.ActualOutput = *actualOutput
	ev.DurationMs = *durationMs
	ev.ToolName = *toolName
	ev.WorkflowName = *workflowName
	ev.Status = *status
	ev.ErrorType = *errType
	ev.SetChars(*inputChars, *outputChars)

	// When actual tokens are present, sync estimates to them for consistency.
	if ev.ActualInput >= 0 {
		ev.EstInput = ev.ActualInput
	}
	if ev.ActualOutput >= 0 {
		ev.EstOutput = ev.ActualOutput
	}

	if err := tracker.Store(d.DB, ev); err != nil {
		die(err)
	}
	total := counters.TotalTokens(ev.ActualInput, ev.ActualOutput, ev.EstInput, ev.EstOutput)
	fmt.Printf("stored event %s (%d total tokens)\n", ev.EventID, total)
}

func runReport(args []string) {
	d := mustOpen()
	defer d.Close()

	fs := flag.NewFlagSet("report", flag.ExitOnError)
	days := fs.Int("days", 30, "window in days (0=all)")
	project := fs.String("project", "", "filter by project")
	machine := fs.String("machine", "", "filter by machine ID")
	_ = fs.Parse(args)

	if err := reports.Summary(d.DB, os.Stdout, *days, *project, *machine); err != nil {
		die(err)
	}
}

func runCompare(args []string) {
	d := mustOpen()
	defer d.Close()

	fs := flag.NewFlagSet("compare", flag.ExitOnError)
	days := fs.Int("days", 30, "window in days (0=all)")
	_ = fs.Parse(args)

	if err := reports.Compare(d.DB, os.Stdout, *days); err != nil {
		die(err)
	}
}

func runGraph(args []string) {
	d := mustOpen()
	defer d.Close()

	fs := flag.NewFlagSet("graph", flag.ExitOnError)
	days := fs.Int("days", 30, "window in days")
	project := fs.String("project", "", "filter by project")
	out := fs.String("out", "", "output file (default stdout)")
	_ = fs.Parse(args)

	w := os.Stdout
	if *out != "" {
		f, err := os.Create(*out)
		if err != nil {
			die(err)
		}
		defer f.Close()
		w = f
	}

	if err := graphs.TokensOverTime(d.DB, w, *days, *project); err != nil {
		die(err)
	}
}
