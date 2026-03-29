# mcp-stack

A local MCP (Model Context Protocol) development stack for macOS — fully offline, no external APIs required. Includes an extended ComfyUI image-generation skill and a local Claude token-usage tracker.

## Components

| Component | Description |
|-----------|-------------|
| `install-mcp-stack.sh` | One-shot installer for all MCP servers and supporting infrastructure |
| `comfy_skill/` | Extended ComfyUI MCP skill with multi-workflow routing |
| `token_tracking/` | Go CLI (`token-usage`) for tracking Claude token consumption |

---

## Quick Start

```bash
# Install everything (no sudo required)
bash install-mcp-stack.sh

# Optional: index git repos for codebase-memory
bash install-mcp-stack.sh --repo ~/workspace/myrepo
bash install-mcp-stack.sh --workspace-root ~/workspace/go/src
```

Restart Claude Code after installation to activate all hooks and MCP servers.

---

## install-mcp-stack.sh

Installs and configures the full local MCP stack into `~/.local/mcp-stack/`.

### What it installs

**Node MCP servers** (isolated npm prefix):
- `mcp-filesystem` — file read/write access
- `mcp-memory` — persistent key-value memory across sessions
- `mcp-sequential-thinking` — structured multi-step reasoning

**Python MCP servers**:
- `mcp-sqlite` — SQLite database access (separate venv)
- `mcp-comfyui` — basic ComfyUI bridge (PyPI: `comfy-ui-mcp-server`)
- `mcp-comfyui-skill` — extended ComfyUI skill from this repo (replaces basic bridge for production use)

**Go binary**:
- `codebase-memory-mcp` — per-repo code graph and semantic search

**Supporting tools**:
- ComfyUI — local image generation server (CPU-safe, GPU if available)
- PlantUML — local diagram rendering

### Options

```
--repo <path>           Index a git repo as a codebase-memory context (repeatable)
--workspace-root <path> Scan a directory tree and index every git repo found
--reindex               Re-run codebase-memory indexing for all known contexts
--dry-run               Print what would happen; make no changes
-h, --help              Show help
```

### Install layout

```
~/.local/mcp-stack/
  bin/          Installed binaries and wrapper scripts
  src/          Cloned source repos (ComfyUI, codebase-memory-mcp)
  state/        Runtime state — models, outputs, databases
    comfyui/
      models/   Place checkpoint .safetensors files here
      outputs/  Generated images written here
    token-tracking/
      usage.db  SQLite token usage database
    memory/     mcp-memory persistent store
    sqlite/     mcp-sqlite databases
  venv-comfyui/ Python venv for ComfyUI and comfy_skill
  venv-sqlite/  Python venv for mcp-sqlite
  node/         Isolated npm prefix for Node MCP servers
logs/           Installer logs
```

### MCP server registration

The installer registers all servers with:
- **Claude Code** — `~/.claude.json`
- **Windsurf** — `~/.codeium/windsurf/mcp_settings.json`

---

## comfy_skill — Extended ComfyUI MCP Skill

A richer MCP server (`mcp-comfyui-skill`) that adds workflow routing, model selection, and five workflow families on top of the basic `mcp-comfyui` bridge.

### Workflows

| Workflow | Trigger | Description |
|----------|---------|-------------|
| `txt2img` | default | Text-to-image, full resolution control |
| `img2img` | `input_image` provided | Image transformation with denoise control |
| `inpaint` | `input_image` + `mask_image` | Regenerate masked regions |
| `upscale` | upscale/hires keywords or `input_image` | 2× upscale with detail pass |
| `product_render` | product/render/mockup keywords | Studio photography defaults (1024×1024, 35 steps) |

### Routing priority

When `workflow` is not specified explicitly:

1. Explicit `workflow` parameter — always wins
2. Upscale keywords in prompt (`upscale`, `hires`, `highres`, `refine`) → `upscale`
3. Product keywords (`product`, `render`, `mockup`, `studio`, `catalog`) → `product_render`
4. `input_image` + `mask_image` → `inpaint`
5. `input_image` only → `img2img`
6. Default → `txt2img`

### Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| `COMFYUI_URL` | `http://127.0.0.1:8188` | ComfyUI API endpoint |
| `COMFYUI_CHECKPOINT` | `v1-5-pruned-emaonly.safetensors` | Default checkpoint |
| `COMFYUI_OUTPUT_DIR` | `~/.local/mcp-stack/state/comfyui/outputs` | Output directory |
| `COMFYUI_SAMPLER` | `euler_ancestral` | Default sampler |
| `COMFYUI_SCHEDULER` | `karras` | Default scheduler |
| `COMFYUI_TIMEOUT` | `300` | Completion timeout (seconds) |

Set these in `~/.local/mcp-stack/bin/mcp-comfyui-skill` or your shell profile.

### Prerequisites

- Python 3.12+
- ComfyUI running (`comfyui-server`)
- At least one checkpoint in `~/.local/mcp-stack/state/comfyui/models/checkpoints/`

See [`comfy_skill/README.md`](comfy_skill/README.md) for full documentation including workflow templates and troubleshooting.

---

## token_tracking — Token Usage Tracker

A Go CLI that records Claude token consumption via a Claude Code `Stop` hook and stores it in a local SQLite database.

### Install

```bash
cd token_tracking
bash install.sh
```

Requires Go 1.22+. Installs to `~/.local/mcp-stack/bin/token-usage` and registers the `Stop` hook in `~/.claude/settings.json`.

### Commands

```bash
# Daily usage table (last 30 days)
token-usage report
token-usage report -days 7
token-usage report -days 0          # all time
token-usage report -project myrepo
token-usage report -machine abc12345

# Cross-project comparison
token-usage compare
token-usage compare -days 7

# SVG bar chart (tokens over time)
token-usage graph                        # stdout
token-usage graph -out /tmp/usage.svg
token-usage graph -days 14 -project foo

# DB health check
token-usage status

# Manual event ingestion
token-usage ingest -session sess-123 -model claude-sonnet-4-6 \
  -input 1200 -output 450 -ms 3200
```

Use the Claude Code skill with `/token-usage` for in-conversation access to all commands.

### How it works

The `Stop` hook fires after each Claude Code assistant turn and sends a JSON payload (session ID, model, token counts, duration) to `token-usage hook` via stdin. When the Anthropic API returns billing-accurate token counts they are stored directly; otherwise counts are estimated at ~4 chars/token.

### Configuration

| Env var | Default | Description |
|---------|---------|-------------|
| `TOKEN_TRACKING_DB` | `~/.local/mcp-stack/state/token-tracking/usage.db` | SQLite database path |
| `CLAUDE_PROJECT` | git root or cwd name | Override project name |

---

## Requirements

| Tool | Version | Notes |
|------|---------|-------|
| macOS | any recent | Linux may work but is untested |
| Node.js + npm | any LTS | For Node MCP servers |
| Python | 3.12+ | For ComfyUI and comfy_skill |
| Go | 1.22+ | For token-usage and codebase-memory-mcp |
| git | any | For source cloning |
| curl | any | For binary downloads |
| uv | optional | Faster sqlite MCP install |
| java | optional | For PlantUML jar fallback |

No sudo is required at any point.
