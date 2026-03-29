package db

import (
	"database/sql"
	"os"
	"path/filepath"

	_ "modernc.org/sqlite"
)

const schema = `
CREATE TABLE IF NOT EXISTS usage_events (
    event_id           TEXT    PRIMARY KEY,
    created_at         TEXT    NOT NULL,
    machine_id         TEXT    NOT NULL,
    machine_alias      TEXT    NOT NULL DEFAULT '',
    project_id         TEXT    NOT NULL,
    project_name       TEXT    NOT NULL,
    session_id         TEXT    NOT NULL DEFAULT '',
    request_id         TEXT    NOT NULL DEFAULT '',
    provider           TEXT    NOT NULL DEFAULT 'anthropic',
    model              TEXT    NOT NULL DEFAULT '',
    est_input          INTEGER NOT NULL DEFAULT 0,
    est_output         INTEGER NOT NULL DEFAULT 0,
    est_cache_read     INTEGER NOT NULL DEFAULT 0,
    est_cache_write    INTEGER NOT NULL DEFAULT 0,
    actual_input       INTEGER NOT NULL DEFAULT -1,
    actual_output      INTEGER NOT NULL DEFAULT -1,
    actual_cache_read  INTEGER NOT NULL DEFAULT -1,
    actual_cache_write INTEGER NOT NULL DEFAULT -1,
    input_chars        INTEGER NOT NULL DEFAULT 0,
    output_chars       INTEGER NOT NULL DEFAULT 0,
    duration_ms        INTEGER NOT NULL DEFAULT 0,
    status             TEXT    NOT NULL DEFAULT 'ok',
    error_type         TEXT    NOT NULL DEFAULT '',
    tool_name          TEXT    NOT NULL DEFAULT '',
    workflow_name      TEXT    NOT NULL DEFAULT '',
    metadata_json      TEXT    NOT NULL DEFAULT '{}'
);

CREATE INDEX IF NOT EXISTS idx_usage_created ON usage_events(created_at);
CREATE INDEX IF NOT EXISTS idx_usage_project ON usage_events(project_name);
CREATE INDEX IF NOT EXISTS idx_usage_model   ON usage_events(provider, model);
CREATE INDEX IF NOT EXISTS idx_usage_status  ON usage_events(status);
CREATE INDEX IF NOT EXISTS idx_usage_machine ON usage_events(machine_id);
CREATE INDEX IF NOT EXISTS idx_usage_session ON usage_events(session_id);

CREATE VIEW IF NOT EXISTS daily_summary AS
SELECT
    date(created_at)                                                AS day,
    machine_id,
    project_name,
    model,
    COUNT(*)                                                        AS events,
    SUM(COALESCE(NULLIF(actual_input,  -1), est_input))             AS total_input,
    SUM(COALESCE(NULLIF(actual_output, -1), est_output))            AS total_output,
    SUM(COALESCE(NULLIF(actual_cache_read,  -1), est_cache_read))   AS total_cache_read,
    SUM(COALESCE(NULLIF(actual_cache_write, -1), est_cache_write))  AS total_cache_write
FROM usage_events
GROUP BY day, machine_id, project_name, model;

CREATE VIEW IF NOT EXISTS weekly_summary AS
SELECT
    strftime('%Y-W%W', created_at)                                  AS week,
    machine_id,
    project_name,
    model,
    COUNT(*)                                                        AS events,
    SUM(COALESCE(NULLIF(actual_input,  -1), est_input))             AS total_input,
    SUM(COALESCE(NULLIF(actual_output, -1), est_output))            AS total_output,
    SUM(COALESCE(NULLIF(actual_cache_read,  -1), est_cache_read))   AS total_cache_read,
    SUM(COALESCE(NULLIF(actual_cache_write, -1), est_cache_write))  AS total_cache_write
FROM usage_events
GROUP BY week, machine_id, project_name, model;
`

// DB wraps *sql.DB and exposes it for callers that need the raw handle.
type DB struct {
	*sql.DB
}

// Open opens (and initializes) the SQLite database at path.
func Open(path string) (*DB, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return nil, err
	}
	sqlDB, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	sqlDB.SetMaxOpenConns(1)
	if _, err := sqlDB.Exec(schema); err != nil {
		sqlDB.Close()
		return nil, err
	}
	return &DB{sqlDB}, nil
}
