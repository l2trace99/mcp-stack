#!/usr/bin/env bash
# install-token-tracking.sh — Install the token-usage CLI, register the Stop hook,
# and install the Claude Code skill.
#
# Idempotent: safe to re-run on the same or a new machine.
# No sudo required.
set -euo pipefail

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly STACK_ROOT="${HOME}/.local/mcp-stack"
readonly STACK_BIN="${STACK_ROOT}/bin"
readonly TOKEN_TRACKING_STATE="${STACK_ROOT}/state/token-tracking"
readonly TOKEN_TRACKING_DB="${TOKEN_TRACKING_STATE}/usage.db"
readonly CLAUDE_SETTINGS="${HOME}/.claude/settings.json"
readonly SKILLS_DIR="${HOME}/.claude/skills/token-usage"
readonly SKILL_FILE="${SKILLS_DIR}/SKILL.md"
readonly BINARY="${STACK_BIN}/token-usage"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
info()  { printf '  \033[0;34m[info]\033[0m  %s\n' "$*"; }
ok()    { printf '  \033[0;32m[ok]\033[0m    %s\n' "$*"; }
warn()  { printf '  \033[0;33m[warn]\033[0m  %s\n' "$*" >&2; }
die()   { printf '  \033[0;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }
sep()   { printf '──────────────────────────────────────────────────\n'; }

# ---------------------------------------------------------------------------
# 1. Check prerequisites
# ---------------------------------------------------------------------------
check_deps() {
    sep
    info "Checking prerequisites..."

    if ! command -v go &>/dev/null; then
        die "go not found. Install Go 1.22+: brew install go"
    fi

    local go_ver go_major go_minor
    go_ver=$(go version | awk '{print $3}' | sed 's/go//')
    go_major=$(echo "${go_ver}" | cut -d. -f1)
    go_minor=$(echo "${go_ver}" | cut -d. -f2)
    if [[ "${go_major}" -lt 1 ]] || { [[ "${go_major}" -eq 1 ]] && [[ "${go_minor}" -lt 22 ]]; }; then
        die "Go ${go_ver} found but 1.22+ required. Run: brew install go"
    fi

    if ! command -v python3 &>/dev/null; then
        die "python3 not found (required for JSON config editing)."
    fi

    ok "Go ${go_ver} found."
}

# ---------------------------------------------------------------------------
# 2. Create directories
# ---------------------------------------------------------------------------
setup_dirs() {
    sep
    info "Creating directories..."
    mkdir -p "${STACK_BIN}" "${TOKEN_TRACKING_STATE}" "${SKILLS_DIR}"
    ok "Directories ready."
}

# ---------------------------------------------------------------------------
# 3. Build and install binary
# ---------------------------------------------------------------------------
build_binary() {
    sep
    info "Building token-usage binary..."

    # Skip rebuild if binary is newer than all .go sources
    if [[ -x "${BINARY}" ]]; then
        local stale
        stale=$(find "${SCRIPT_DIR}" -name "*.go" -newer "${BINARY}" 2>/dev/null | wc -l | tr -d ' ')
        if [[ "${stale}" -eq 0 ]]; then
            ok "token-usage binary is already up to date."
            return
        fi
        info "Source changed — rebuilding..."
    fi

    (
        cd "${SCRIPT_DIR}"
        go build -o "${BINARY}" ./cmd/token-usage/
    ) || die "Build failed. Check Go output above."

    chmod +x "${BINARY}"
    ok "Binary installed: ${BINARY}"
}

# ---------------------------------------------------------------------------
# 4. Initialise DB
# ---------------------------------------------------------------------------
init_db() {
    sep
    info "Initialising token-tracking database..."
    TOKEN_TRACKING_DB="${TOKEN_TRACKING_DB}" "${BINARY}" migrate
    ok "Database ready: ${TOKEN_TRACKING_DB}"
}

# ---------------------------------------------------------------------------
# 5. Register Claude Code Stop hook (idempotent)
# ---------------------------------------------------------------------------
register_hook() {
    sep
    info "Registering Claude Code Stop hook..."

    python3 - "${CLAUDE_SETTINGS}" "${BINARY}" <<'PYEOF'
import json, sys, os

settings_file = sys.argv[1]
hook_cmd      = sys.argv[2]

os.makedirs(os.path.dirname(os.path.abspath(settings_file)), exist_ok=True)

if os.path.exists(settings_file):
    try:
        with open(settings_file) as fh:
            settings = json.load(fh)
    except (json.JSONDecodeError, OSError):
        settings = {}
else:
    settings = {}

hooks      = settings.setdefault("hooks", {})
stop_hooks = hooks.setdefault("Stop", [])

# Idempotency check
for entry in stop_hooks:
    if isinstance(entry, dict):
        for h in entry.get("hooks", []):
            if h.get("command", "") == hook_cmd:
                print(f"  [skip] Stop hook already registered: {hook_cmd}", file=sys.stderr)
                sys.exit(0)

stop_hooks.append({
    "matcher": "",
    "hooks": [{"type": "command", "command": hook_cmd}]
})

with open(settings_file, "w") as fh:
    json.dump(settings, fh, indent=2)
    fh.write("\n")

print(f"  [added] Stop hook → {settings_file}", file=sys.stderr)
PYEOF

    ok "Stop hook registered in ${CLAUDE_SETTINGS}"
}

# ---------------------------------------------------------------------------
# 6. Install Claude Code skill
# ---------------------------------------------------------------------------
install_skill() {
    sep
    info "Installing token-usage skill..."

    mkdir -p "${SKILLS_DIR}"

    cat >"${SKILL_FILE}" <<'SKILL'
---
name: token-usage
description: View and manage local Claude token usage tracking
---

# token-usage

View and manage local Claude token usage tracking.

## When to use this skill

Invoke `/token-usage` when asked to:
- Show token usage for today, this week, or a date range
- Compare token usage across projects
- Generate a usage chart
- Check database health
- Ingest a manual usage event

## Commands

### Daily report (last 30 days)
```
token-usage report
token-usage report -days 7
token-usage report -days 0        # all time
token-usage report -project my-project
token-usage report -machine abc12345
```

### Cross-project comparison
```
token-usage compare
token-usage compare -days 7
```

### SVG chart (tokens over time)
```
token-usage graph                         # last 30 days, print to stdout
token-usage graph -out /tmp/usage.svg     # write to file
token-usage graph -days 14 -project foo
```

### Database status
```
token-usage status
```

### Manual event ingestion
```
token-usage ingest -session sess-123 -model claude-sonnet-4-6 \
  -input 1200 -output 450 -ms 3200
```

## Output fields

`report` columns:
| Column  | Description                                                    |
|---------|----------------------------------------------------------------|
| DAY     | Date (YYYY-MM-DD)                                              |
| MACHINE | 8-hex machine ID                                               |
| PROJECT | Project name                                                   |
| MODEL   | Model used                                                     |
| EVENTS  | Number of assistant turns                                      |
| INPUT   | Input tokens (actual if available, else estimated)             |
| OUTPUT  | Output tokens                                                  |
| CACHE   | Cache read + write tokens                                      |

## Token accuracy

Tokens labeled as **actual** come directly from the Anthropic API billing response
(via the Stop hook). Tokens labeled as **estimated** are derived at ~4 chars/token —
suitable for trend analysis but not billing reconciliation.

## Hook integration

The `Stop` hook at `~/.local/mcp-stack/bin/token-usage` fires automatically after
each Claude Code assistant turn and records billing-accurate token counts.

## Configuration

| Env var             | Default                                                        |
|---------------------|----------------------------------------------------------------|
| `TOKEN_TRACKING_DB` | `~/.local/mcp-stack/state/token-tracking/usage.db`            |
| `CLAUDE_PROJECT`    | Override project name (falls back to git root or cwd name)     |
SKILL

    ok "Skill installed: ${SKILL_FILE}"
}

# ---------------------------------------------------------------------------
# 7. Smoke test
# ---------------------------------------------------------------------------
smoke_test() {
    sep
    info "Smoke test..."
    local out
    out=$(TOKEN_TRACKING_DB="${TOKEN_TRACKING_DB}" "${BINARY}" status 2>&1) \
        || die "Smoke test failed: ${out}"
    ok "token-usage status: OK"
    printf '    %s\n' "${out}"
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
print_summary() {
    printf '\n'
    printf '══════════════════════════════════════════════════════════\n'
    printf '  token-usage — Installation Summary\n'
    printf '══════════════════════════════════════════════════════════\n'
    printf '  Binary:   %s\n' "${BINARY}"
    printf '  Database: %s\n' "${TOKEN_TRACKING_DB}"
    printf '  Hook:     Stop → %s\n' "${BINARY}"
    printf '  Skill:    %s\n' "${SKILL_FILE}"
    printf '\n'
    printf '  Commands:\n'
    printf '    token-usage report          # daily usage table\n'
    printf '    token-usage compare         # cross-project totals\n'
    printf '    token-usage graph           # SVG chart to stdout\n'
    printf '    token-usage status          # DB health\n'
    printf '\n'
    printf '  Claude Code skill: /token-usage\n'
    printf '\n'
    printf '  ► Restart Claude Code to activate the Stop hook.\n'
    printf '══════════════════════════════════════════════════════════\n\n'
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
printf '\n'
sep
info "token-usage installer"
sep
printf '\n'

check_deps
setup_dirs
build_binary
init_db
register_hook
install_skill
smoke_test
print_summary
