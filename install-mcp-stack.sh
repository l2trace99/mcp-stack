#!/usr/bin/env bash
# =============================================================================
# install-mcp-stack.sh — Local MCP Development Stack Installer for macOS
# =============================================================================
#
# Installs and configures a fully local MCP development stack for Claude Code
# and Windsurf on macOS. All processing is local; no external APIs.
#
# Core MCP servers:
#   mcp-filesystem           (@modelcontextprotocol/server-filesystem)
#   mcp-memory               (@modelcontextprotocol/server-memory)
#   mcp-sequential-thinking  (@modelcontextprotocol/server-sequential-thinking)
#   mcp-sqlite               (mcp-server-sqlite via uvx or pip venv)
#   codebase-memory-mcp      (DeusData/codebase-memory-mcp — Go binary)
#
# Image MCP:
#   ComfyUI                  (comfyanonymous/ComfyUI — Python, CPU-safe)
#   mcp-comfyui              (comfy-ui-mcp-server — MCP bridge to ComfyUI)
#
# Requirements: node, npm, python3 (3.12+), git, curl  [no sudo]
# Optional:     uv (sqlite MCP), cc+make (source build of codebase-memory)
# =============================================================================

set -euo pipefail

# =============================================================================
# GLOBAL CONSTANTS
# =============================================================================

readonly SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_VERSION="3.2.0"
# Directory that contains this script — used to locate comfy_skill source.
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

readonly STACK_ROOT="${HOME}/.local/mcp-stack"
readonly STACK_BIN="${STACK_ROOT}/bin"
readonly STACK_SRC="${STACK_ROOT}/src"
readonly STACK_STATE="${STACK_ROOT}/state"
readonly STACK_LOGS="${STACK_ROOT}/logs"

# npm prefix — Node MCPs land here, isolated from the user's global npm.
readonly NODE_PREFIX="${STACK_ROOT}/node"

# Python venv for sqlite MCP (minimal, separate from ComfyUI's heavy venv).
readonly SQLITE_VENV="${STACK_ROOT}/venv-sqlite"

# ComfyUI source and dedicated venv (torch, etc. are large).
readonly COMFYUI_SRC="${STACK_SRC}/ComfyUI"
readonly COMFYUI_VENV="${STACK_ROOT}/venv-comfyui"
readonly COMFYUI_STATE="${STACK_STATE}/comfyui"
readonly COMFYUI_MODELS="${COMFYUI_STATE}/models"
readonly COMFYUI_OUTPUTS="${COMFYUI_STATE}/outputs"
readonly COMFYUI_TEMP="${COMFYUI_STATE}/temp"
readonly COMFYUI_HOST="127.0.0.1"
readonly COMFYUI_PORT="8188"

# comfy_skill — extended ComfyUI MCP skill (lives in this repo).
readonly COMFY_SKILL_SRC="${SCRIPT_DIR}"   # contains pyproject.toml + comfy_skill/

# PlantUML — local diagram renderer.
# plantuml.jar is downloaded to PLANTUML_STATE if 'plantuml' is not in PATH.
readonly PLANTUML_STATE="${STACK_STATE}/plantuml"
readonly PLANTUML_JAR="${PLANTUML_STATE}/plantuml.jar"
readonly PLANTUML_VERSION="1.2026.2"
readonly PLANTUML_JAR_URL="https://github.com/plantuml/plantuml/releases/download/v${PLANTUML_VERSION}/plantuml-${PLANTUML_VERSION}.jar"

# Output directory for rendered diagrams produced by the skill/generate-diagram.
readonly DIAGRAMS_OUTPUT="${STACK_STATE}/diagrams"

# Claude Code skills directory — skills are .md files installed here.
readonly SKILLS_DIR="${HOME}/.claude/skills"

# codebase-memory-mcp (Go binary).
readonly CODEBASE_MEMORY_SRC="${STACK_SRC}/codebase-memory-mcp"
readonly CODEBASE_MEMORY_BIN="${STACK_BIN}/codebase-memory-mcp"
readonly CODEBASE_MEMORY_STATE="${STACK_STATE}/codebase-memory"
readonly CODEBASE_MEMORY_GITHUB_URL="https://github.com/DeusData/codebase-memory-mcp"

# Per-project state directories for scope-aware MCPs.
# Global (user-scope) fallbacks live directly in these dirs.
# Per-project files use the context name as a filename stem.
readonly MEMORY_STATE_DIR="${STACK_STATE}/memory"
readonly SQLITE_STATE_DIR="${STACK_STATE}/sqlite"
readonly GLOBAL_MEMORY_FILE="${MEMORY_STATE_DIR}/global.json"
readonly GLOBAL_SQLITE_DB="${SQLITE_STATE_DIR}/global.db"

# Legacy alias kept for the sqlite wrapper arg (points at global db).
readonly SQLITE_DB_PATH="${GLOBAL_SQLITE_DB}"

# Config targets.
readonly CLAUDE_CONFIG="${HOME}/.claude.json"
readonly WINDSURF_MCP_CONFIG="${HOME}/.codeium/windsurf/mcp_settings.json"

# Marker written inside git hooks so we can detect idempotent re-installs.
readonly HOOK_MARKER_PREFIX="# mcp-stack-hook:"

# =============================================================================
# RUNTIME FLAGS (mutable)
# =============================================================================

DRY_RUN=false
REINDEX=false
WORKSPACE_ROOT=""
REPOS=()              # populated by --repo flags
SKIP_COMFYUI=false    # set true if Python 3.12+ unavailable
PYTHON312_CMD=""      # resolved python3.12+ binary
PLANTUML_CMD=""       # resolved 'plantuml' binary or wrapper command
PLANTUML_JAVA_CMD=""  # resolved 'java' binary (needed if running jar directly)
PLANTUML_AVAILABLE=false
GRAPHVIZ_AVAILABLE=false

# =============================================================================
# UTILITIES
# =============================================================================

info() { printf '\033[0;34m[INFO]\033[0m  %s\n' "$*" >&2; }
ok()   { printf '\033[0;32m[ OK ]\033[0m  %s\n' "$*" >&2; }
warn() { printf '\033[0;33m[WARN]\033[0m  %s\n' "$*" >&2; }
err()  { printf '\033[0;31m[ERR ]\033[0m  %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }
sep()  { printf '\033[0;90m%s\033[0m\n' \
    "─────────────────────────────────────────────" >&2; }

# Execute or print-only in dry-run mode.
run() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        printf '\033[0;35m[DRY-RUN]\033[0m %s\n' "$*" >&2
    else
        "$@"
    fi
}

# macOS-safe realpath via Python (avoids dependency on GNU coreutils).
portable_realpath() {
    python3 -c "import os,sys; print(os.path.realpath(sys.argv[1]))" "$1"
}

detect_arch() {
    case "$(uname -m)" in
        x86_64) echo "amd64" ;;
        arm64)  echo "arm64" ;;
        *)      uname -m ;;
    esac
}

# =============================================================================
# USAGE
# =============================================================================

usage() {
    cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION} — Local MCP + Image Stack Installer for macOS

USAGE:
  ${SCRIPT_NAME} [OPTIONS]

OPTIONS:
  --repo <path>           Add a git repo as a codebase-memory context.
                          May be specified multiple times.
  --workspace-root <path> Scan directory tree for git repos; create a
                          codebase-memory context for each one found.
  --reindex               Re-run codebase-memory indexing for all existing
                          contexts (or combined with --repo/--workspace-root).
  --dry-run               Print what would be done; make no changes.
  -h, --help              Show this help message and exit.

EXAMPLES:
  # Install everything, no repo contexts:
  ${SCRIPT_NAME}

  # Install and index two repos:
  ${SCRIPT_NAME} --repo ~/workspace/go/src/github.com/org/foo \\
                 --repo ~/workspace/go/src/github.com/org/bar

  # Install and scan entire workspace:
  ${SCRIPT_NAME} --workspace-root ~/workspace/go/src

  # Re-index all known contexts:
  ${SCRIPT_NAME} --reindex

INSTALL ROOT:    ${STACK_ROOT}
COMFYUI STATE:   ${COMFYUI_STATE}
MODEL DIRS:      ${COMFYUI_MODELS}

NOTES:
  - No sudo, no privilege escalation at any point.
  - ComfyUI requires Python 3.12+; skipped with instructions if absent.
  - ComfyUI runs on CPU (--cpu flag); GPU is used automatically if available.
  - Large models are NOT downloaded; directories and instructions are provided.
  - Idempotent: safe to run multiple times.
EOF
    exit 0
}

# =============================================================================
# ARGUMENT PARSING
# =============================================================================

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repo)
                [[ $# -ge 2 ]] || die "--repo requires a path argument."
                REPOS+=("$(portable_realpath "$2")")
                shift 2
                ;;
            --workspace-root)
                [[ $# -ge 2 ]] || die "--workspace-root requires a path argument."
                WORKSPACE_ROOT="$(portable_realpath "$2")"
                shift 2
                ;;
            --reindex) REINDEX=true; shift ;;
            --dry-run)  DRY_RUN=true;   shift ;;
            -h|--help)  usage ;;
            *) die "Unknown option: $1  (${SCRIPT_NAME} --help for usage)" ;;
        esac
    done
}

# =============================================================================
# PYTHON 3.12+ DETECTION
# =============================================================================

find_python312() {
    # Prefer an explicit python3.12 binary (Homebrew installs this).
    # Fall back to python3 if its version satisfies >= 3.12.
    local cmd
    for cmd in python3.12 python3.13 python3.14 python3; do
        command -v "${cmd}" &>/dev/null || continue
        if "${cmd}" -c "import sys; sys.exit(0 if sys.version_info>=(3,12) else 1)" \
                2>/dev/null; then
            PYTHON312_CMD="${cmd}"
            return 0
        fi
    done
    return 1
}

# =============================================================================
# DEPENDENCY CHECKS
# =============================================================================

MISSING_DEPS=""

require_cmd() {
    local cmd="$1" hint="${2:-}"
    if ! command -v "${cmd}" &>/dev/null; then
        MISSING_DEPS="${MISSING_DEPS} ${cmd}"
        warn "Missing required command: ${cmd}"
        [[ -n "${hint}" ]] && warn "  → ${hint}"
        return 1
    fi
    return 0
}

check_deps() {
    sep
    info "Checking required dependencies..."

    require_cmd node    "brew install node  OR  https://nodejs.org"
    require_cmd npm     "brew install node  OR  https://nodejs.org"
    require_cmd python3 "brew install python3  OR  https://python.org"
    require_cmd git     "brew install git"
    require_cmd curl    "brew install curl"

    # uv is optional (preferred for sqlite MCP).
    if ! command -v uv &>/dev/null; then
        warn "uv not found — will use pip+venv for sqlite MCP."
        warn "  Install: curl -LsSf https://astral.sh/uv/install.sh | sh"
    fi

    # cc + make are optional (preferred for source build of codebase-memory-mcp).
    if ! command -v make &>/dev/null || ! command -v cc &>/dev/null; then
        warn "make/cc not found — will download pre-built codebase-memory-mcp binary."
        warn "  Install: xcode-select --install"
    fi

    if [[ -n "${MISSING_DEPS}" ]]; then
        err ""
        err "Missing required tools:${MISSING_DEPS}"
        err "Install (no sudo required):"
        err "  brew install${MISSING_DEPS}"
        err ""
        err "The script does NOT install Homebrew and does NOT use sudo."
        die "Resolve missing dependencies and re-run."
    fi
    ok "Core dependencies satisfied."

    # Python 3.12+ check (for ComfyUI only; non-fatal).
    if find_python312; then
        ok "Python 3.12+ found: ${PYTHON312_CMD}"
    else
        SKIP_COMFYUI=true
        warn "Python 3.12+ not found — ComfyUI install will be skipped."
        warn "  Install: brew install python@3.12"
        warn "  Then re-run this script to add ComfyUI."
    fi
}

# =============================================================================
# GLOBAL GITIGNORE
# =============================================================================
#
# .claude/ directories contain machine-local paths (absolute paths rooted in
# $HOME) so they must never be committed. We add .claude/ to the user's global
# gitignore so it is silently excluded from every repo without needing per-repo
# .gitignore entries.
#
# We respect an existing core.excludesfile setting; if none is configured we
# default to ~/.gitignore_global and wire it up via git config.

setup_global_gitignore() {
    sep
    info "Configuring global gitignore (.claude/ exclusion)..."

    # Resolve the current global excludesfile (may be unset).
    local excludes_file
    excludes_file=$(git config --global core.excludesfile 2>/dev/null || echo "")

    if [[ -z "${excludes_file}" ]]; then
        excludes_file="${HOME}/.gitignore_global"
        if [[ "${DRY_RUN}" == "true" ]]; then
            info "[DRY-RUN] Would run: git config --global core.excludesfile ${excludes_file}"
        else
            git config --global core.excludesfile "${excludes_file}"
            info "Configured core.excludesfile: ${excludes_file}"
        fi
    fi

    # Expand a leading ~ that git config may return literally.
    excludes_file="${excludes_file/#\~/${HOME}}"

    if [[ "${DRY_RUN}" == "true" ]]; then
        info "[DRY-RUN] Would add .claude/ and .claude to ${excludes_file}"
        return
    fi

    # Touch the file so grep/cat never fail on a missing file.
    touch "${excludes_file}"

    if grep -qF '.claude' "${excludes_file}" 2>/dev/null; then
        ok ".claude already excluded in ${excludes_file}"
        return
    fi

    cat >>"${excludes_file}" <<'IGNORE'

# mcp-stack: machine-local Claude Code project settings (absolute paths inside)
.claude/
.claude
IGNORE

    ok "Added .claude/ to global gitignore: ${excludes_file}"
}

# =============================================================================
# DIRECTORY SETUP
# =============================================================================

setup_dirs() {
    sep
    info "Creating stack directory structure..."
    run mkdir -p \
        "${STACK_BIN}" \
        "${STACK_SRC}" \
        "${STACK_STATE}" \
        "${STACK_LOGS}" \
        "${CODEBASE_MEMORY_STATE}" \
        "${MEMORY_STATE_DIR}" \
        "${SQLITE_STATE_DIR}" \
        "${NODE_PREFIX}" \
        "${PLANTUML_STATE}" \
        "${DIAGRAMS_OUTPUT}" \
        "${SKILLS_DIR}"
    if [[ "${SKIP_COMFYUI}" == "false" ]]; then
        run mkdir -p \
            "${COMFYUI_STATE}" \
            "${COMFYUI_OUTPUTS}" \
            "${COMFYUI_TEMP}"
    fi
    ok "Directories ready under ${STACK_ROOT}."
}

# =============================================================================
# NODE.JS MCP SERVERS
# =============================================================================

install_npm_pkg() {
    local pkg="$1"
    local pkg_dir="${NODE_PREFIX}/lib/node_modules/${pkg}"
    if [[ -d "${pkg_dir}" ]]; then
        ok "npm package already installed: ${pkg}"
        return
    fi
    info "npm install: ${pkg}"
    run npm install \
        --prefix "${NODE_PREFIX}" \
        "${pkg}" \
        --loglevel=error --no-fund --no-audit
    ok "Installed: ${pkg}"
}

install_node_mcps() {
    sep
    info "Installing Node.js MCP servers..."
    install_npm_pkg "@modelcontextprotocol/server-filesystem"
    install_npm_pkg "@modelcontextprotocol/server-memory"
    install_npm_pkg "@modelcontextprotocol/server-sequential-thinking"
}

# =============================================================================
# SQLITE MCP (Python-based)
# =============================================================================

install_sqlite_mcp() {
    sep
    info "Installing sqlite MCP server (mcp-server-sqlite)..."
    if command -v uv &>/dev/null; then
        if uv tool list 2>/dev/null | grep -q "mcp-server-sqlite"; then
            ok "mcp-server-sqlite already installed (uv)."
        else
            run uv tool install mcp-server-sqlite
            ok "Installed: mcp-server-sqlite (via uv)."
        fi
    else
        if [[ ! -d "${SQLITE_VENV}" ]]; then
            info "Creating Python venv for sqlite MCP: ${SQLITE_VENV}"
            run python3 -m venv "${SQLITE_VENV}"
        fi
        if [[ -f "${SQLITE_VENV}/bin/mcp-server-sqlite" ]]; then
            ok "mcp-server-sqlite already installed (venv)."
        else
            run "${SQLITE_VENV}/bin/pip" install --quiet mcp-server-sqlite
            ok "Installed: mcp-server-sqlite (via venv)."
        fi
    fi
}

# =============================================================================
# CODEBASE-MEMORY MCP (C binary — DeusData/codebase-memory-mcp)
# =============================================================================
#
# Distributed as a pre-built binary, not on npm.
# Source build is preferred (fully local); pre-built release is the fallback.
#
# CLI (current release):
#   codebase-memory-mcp                           — starts MCP stdio server
#   codebase-memory-mcp cli index_repository JSON — indexes one repo

detect_codebase_memory_index_cmd() {
    # Returns the subcommand/verb used to index a repository.
    # Probes --help; falls back to the known-good current CLI.
    local bin="$1"
    local help_out
    help_out=$("${bin}" --help 2>&1 || true)
    if echo "${help_out}" | grep -qiE '\bcli\b'; then
        echo "cli"
    elif echo "${help_out}" | grep -qiE '\bindex\b'; then
        echo "index"
    else
        echo "cli"  # default — ▶ ADJUST HERE if CLI changes
    fi
}

detect_codebase_memory_data_dir_flag() {
    local bin="$1"
    local help_out
    help_out=$("${bin}" --help 2>&1 || true)
    if echo "${help_out}" | grep -qiE '\-\-data[-_]dir'; then
        echo "--data-dir"
    elif echo "${help_out}" | grep -qiE '\-\-state[-_]dir'; then
        echo "--state-dir"
    elif echo "${help_out}" | grep -qiE 'DATA_DIR'; then
        echo "env:DATA_DIR"
    elif echo "${help_out}" | grep -qiE 'CODEBASE_MEMORY_DATA'; then
        echo "env:CODEBASE_MEMORY_DATA_DIR"
    else
        echo ""
    fi
}

install_codebase_memory_from_source() {
    if [[ -d "${CODEBASE_MEMORY_SRC}/.git" ]]; then
        info "Updating codebase-memory-mcp source..."
        run git -C "${CODEBASE_MEMORY_SRC}" pull --ff-only
    else
        info "Cloning ${CODEBASE_MEMORY_GITHUB_URL} ..."
        run git clone --depth=1 "${CODEBASE_MEMORY_GITHUB_URL}.git" "${CODEBASE_MEMORY_SRC}"
    fi
    info "Building codebase-memory-mcp (make)..."
    run make -C "${CODEBASE_MEMORY_SRC}" -f Makefile.cbm cbm
    run cp "${CODEBASE_MEMORY_SRC}/build/c/codebase-memory-mcp" "${CODEBASE_MEMORY_BIN}"
    chmod +x "${CODEBASE_MEMORY_BIN}"
    ok "Built: ${CODEBASE_MEMORY_BIN}"
}

install_codebase_memory_from_release() {
    local arch os bin_name release_url http_code
    arch="$(detect_arch)"
    os="darwin"
    bin_name="codebase-memory-mcp-${os}-${arch}"
    release_url="${CODEBASE_MEMORY_GITHUB_URL}/releases/latest/download/${bin_name}"

    info "Downloading codebase-memory-mcp release binary (${arch})..."
    info "  URL: ${release_url}"

    if [[ "${DRY_RUN}" == "true" ]]; then
        info "[DRY-RUN] Would download: ${release_url} → ${CODEBASE_MEMORY_BIN}"
        return
    fi

    http_code=$(curl -fsSL -w "%{http_code}" -o "${CODEBASE_MEMORY_BIN}.tmp" \
        "${release_url}" 2>&1) || true

    if [[ "${http_code}" != "200" ]]; then
        rm -f "${CODEBASE_MEMORY_BIN}.tmp"
        err "Download failed (HTTP ${http_code}): ${release_url}"
        err "Manual options:"
        err "  1. Install Xcode CLI tools (cc + make) and re-run ${SCRIPT_NAME}  (enables source build)"
        err "  2. Download manually from ${CODEBASE_MEMORY_GITHUB_URL}/releases"
        err "     Place at: ${CODEBASE_MEMORY_BIN} and chmod +x it."
        die "Cannot continue without codebase-memory-mcp."
    fi

    mv "${CODEBASE_MEMORY_BIN}.tmp" "${CODEBASE_MEMORY_BIN}"
    chmod +x "${CODEBASE_MEMORY_BIN}"
    ok "Downloaded: ${CODEBASE_MEMORY_BIN}"
}

install_codebase_memory() {
    sep
    info "Installing codebase-memory-mcp..."
    if [[ -f "${CODEBASE_MEMORY_BIN}" ]]; then
        ok "codebase-memory-mcp already present: ${CODEBASE_MEMORY_BIN}"
        return
    fi
    if command -v make &>/dev/null && command -v cc &>/dev/null; then
        install_codebase_memory_from_source
    else
        install_codebase_memory_from_release
    fi
    if [[ "${DRY_RUN}" == "false" ]]; then
        "${CODEBASE_MEMORY_BIN}" --help &>/dev/null \
            || warn "Binary may not be functional — check ${CODEBASE_MEMORY_BIN}"
    fi
}

# =============================================================================
# COMFYUI (Python — comfyanonymous/ComfyUI)
# =============================================================================
#
# ComfyUI is a node-based image generation UI/API that runs locally.
# We bind it to 127.0.0.1 only (never 0.0.0.0) and pass --cpu for portability.
# Large models are NOT downloaded automatically; only directory structure is
# created and instructions are printed.
#
# ComfyUI extra_model_paths.yaml lets us redirect model discovery to our
# state directory without modifying the ComfyUI source tree.

create_comfyui_model_dirs() {
    local model_dirs=(
        checkpoints clip clip_vision configs controlnet
        diffusers embeddings gligen hypernetworks loras
        unet upscale_models vae
    )
    for d in "${model_dirs[@]}"; do
        run mkdir -p "${COMFYUI_MODELS}/${d}"
    done
    ok "ComfyUI model directories created under ${COMFYUI_MODELS}"
}

create_extra_model_paths_yaml() {
    # ComfyUI reads this file to discover additional model directories.
    # We write it into the ComfyUI source directory where ComfyUI looks for it.
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would write extra_model_paths.yaml → ${COMFYUI_SRC}"
        return
    }

    cat >"${COMFYUI_SRC}/extra_model_paths.yaml" <<YAML
# Auto-generated by ${SCRIPT_NAME}
# Points ComfyUI to the mcp-stack managed model directories.
# Add your model files under: ${COMFYUI_MODELS}

mcp_stack:
    base_path: ${COMFYUI_MODELS}/
    checkpoints: checkpoints/
    clip: clip/
    clip_vision: clip_vision/
    configs: configs/
    controlnet: controlnet/
    diffusers: diffusers/
    embeddings: embeddings/
    gligen: gligen/
    hypernetworks: hypernetworks/
    loras: loras/
    unet: unet/
    upscale_models: upscale_models/
    vae: vae/
YAML
    ok "Wrote extra_model_paths.yaml"
}

install_comfyui() {
    sep
    info "Installing ComfyUI (local, user-space, CPU-safe)..."

    if [[ "${SKIP_COMFYUI}" == "true" ]]; then
        warn "Skipping ComfyUI — Python 3.12+ required."
        warn "  Install: brew install python@3.12"
        warn "  Then re-run: ${SCRIPT_NAME}"
        return
    fi

    # Clone or update ComfyUI source.
    if [[ -d "${COMFYUI_SRC}/.git" ]]; then
        info "Updating ComfyUI source..."
        run git -C "${COMFYUI_SRC}" pull --ff-only
    else
        info "Cloning ComfyUI from GitHub..."
        run git clone --depth=1 \
            "https://github.com/comfyanonymous/ComfyUI.git" \
            "${COMFYUI_SRC}"
    fi

    # Create the ComfyUI venv with Python 3.12+.
    if [[ ! -d "${COMFYUI_VENV}" ]]; then
        info "Creating ComfyUI venv (${PYTHON312_CMD})..."
        run "${PYTHON312_CMD}" -m venv "${COMFYUI_VENV}"
    fi

    # Install ComfyUI dependencies.
    # Note: torch installation may take several minutes and ~2-3 GB disk space.
    # On Apple Silicon, PyTorch includes Metal Performance Shaders (MPS) support.
    # On Intel Macs, CPU inference will be used unless a compatible GPU is present.
    info "Installing ComfyUI Python dependencies (may take several minutes)..."
    run "${COMFYUI_VENV}/bin/pip" install \
        --quiet \
        --upgrade pip
    run "${COMFYUI_VENV}/bin/pip" install \
        --quiet \
        -r "${COMFYUI_SRC}/requirements.txt"
    ok "ComfyUI dependencies installed."

    create_comfyui_model_dirs
    create_extra_model_paths_yaml

    # Print model download instructions.
    cat >&2 <<MODEL_INFO

  ┌─────────────────────────────────────────────────────────────┐
  │  ComfyUI Model Download Instructions                        │
  │                                                             │
  │  ComfyUI requires at least one model checkpoint to         │
  │  generate images. Download models and place them at:       │
  │                                                             │
  │    Checkpoints: ${COMFYUI_MODELS}/checkpoints/
  │    LoRAs:       ${COMFYUI_MODELS}/loras/
  │    VAE:         ${COMFYUI_MODELS}/vae/
  │                                                             │
  │  Recommended (CPU-viable, smaller):                        │
  │    SD v1.5:  huggingface.co/stable-diffusion-v1-5          │
  │    SDXL-T:   huggingface.co/stabilityai/sdxl-turbo         │
  │                                                             │
  │  On CPU, generation is slow (minutes per image).           │
  │  Apple Silicon (MPS) is significantly faster.              │
  └─────────────────────────────────────────────────────────────┘

MODEL_INFO

    ok "ComfyUI installed: ${COMFYUI_SRC}"
}

# =============================================================================
# COMFYUI MCP BRIDGE (comfy-ui-mcp-server)
# =============================================================================
#
# comfy-ui-mcp-server (PyPI: comfy-ui-mcp-server) is a lightweight MCP stdio
# server that proxies image-generation requests to a running ComfyUI instance
# via its HTTP API at http://127.0.0.1:8188.
#
# The mcp-comfyui wrapper starts ComfyUI automatically if it is not running.

COMFYUI_MCP_BIN=""  # resolved after install

detect_comfyui_mcp_bin() {
    # Probe installed console_scripts entry points using Python.
    # Falls back to common naming conventions if metadata probe fails.
    local venv="$1"

    local ep_name
    ep_name=$(
        "${venv}/bin/python" - <<'PYEOF' 2>/dev/null || true
try:
    from importlib.metadata import distribution
    dist = distribution('comfy-ui-mcp-server')
    eps = [ep.name for ep in dist.entry_points if ep.group == 'console_scripts']
    if eps:
        print(eps[0])
except Exception:
    pass
PYEOF
    )

    if [[ -n "${ep_name}" && -f "${venv}/bin/${ep_name}" ]]; then
        echo "${venv}/bin/${ep_name}"
        return
    fi

    # Manual candidates in likely order.
    local cand
    for cand in \
        comfy-ui-mcp-server \
        comfyui-mcp-server \
        comfyui_mcp_server \
        comfy_ui_mcp_server; do
        if [[ -f "${venv}/bin/${cand}" ]]; then
            echo "${venv}/bin/${cand}"
            return
        fi
    done

    # Module fallback.
    echo "${venv}/bin/python -m comfy_ui_mcp_server"
}

install_comfyui_mcp_bridge() {
    sep
    info "Installing ComfyUI MCP bridge (comfy-ui-mcp-server)..."

    if [[ "${SKIP_COMFYUI}" == "true" ]]; then
        warn "Skipping ComfyUI MCP bridge — ComfyUI not installed."
        return
    fi

    if "${COMFYUI_VENV}/bin/pip" show comfy-ui-mcp-server &>/dev/null; then
        ok "comfy-ui-mcp-server already installed."
    else
        run "${COMFYUI_VENV}/bin/pip" install --quiet comfy-ui-mcp-server
        ok "Installed: comfy-ui-mcp-server"
    fi

    if [[ "${DRY_RUN}" == "false" ]]; then
        COMFYUI_MCP_BIN="$(detect_comfyui_mcp_bin "${COMFYUI_VENV}")"
        if [[ -z "${COMFYUI_MCP_BIN}" ]]; then
            warn "Could not detect comfy-ui-mcp-server entry point."
            warn "  Adjust COMFYUI_MCP_BIN in generate_comfyui_mcp_wrapper() manually."
        else
            ok "ComfyUI MCP bridge binary: ${COMFYUI_MCP_BIN}"
        fi
    fi
}

# =============================================================================
# WRAPPER SCRIPT GENERATION
# =============================================================================

generate_node_wrapper() {
    local name="$1" bin_name="$2"
    local wrapper="${STACK_BIN}/${name}"
    local bin_path="${NODE_PREFIX}/node_modules/.bin/${bin_name}"

    if [[ "${DRY_RUN}" == "true" ]]; then
        info "[DRY-RUN] Would generate wrapper: ${wrapper}"
        return
    fi
    if [[ ! -f "${bin_path}" ]]; then
        warn "npm bin not found: ${bin_path} (wrapper created but may not work)"
    fi
    cat >"${wrapper}" <<WRAP
#!/usr/bin/env bash
# Auto-generated MCP wrapper: ${name}
exec "${bin_path}" "\$@"
WRAP
    chmod +x "${wrapper}"
    ok "Generated wrapper: ${wrapper}"
}

generate_sqlite_wrapper() {
    local wrapper="${STACK_BIN}/mcp-sqlite"
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate wrapper: ${wrapper}"
        return
    }
    if command -v uv &>/dev/null; then
        cat >"${wrapper}" <<WRAP
#!/usr/bin/env bash
# Auto-generated MCP wrapper: mcp-sqlite (via uvx)
exec uvx mcp-server-sqlite "\$@"
WRAP
    else
        cat >"${wrapper}" <<WRAP
#!/usr/bin/env bash
# Auto-generated MCP wrapper: mcp-sqlite (via venv)
exec "${SQLITE_VENV}/bin/mcp-server-sqlite" "\$@"
WRAP
    fi
    chmod +x "${wrapper}"
    ok "Generated wrapper: ${wrapper}"
}

generate_comfyui_server_wrapper() {
    # comfyui-server: starts ComfyUI bound to localhost only.
    # Designed to be started as a background service before the MCP bridge.
    local wrapper="${STACK_BIN}/comfyui-server"

    [[ "${SKIP_COMFYUI}" == "true" ]] && return
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate wrapper: ${wrapper}"
        return
    }

    cat >"${wrapper}" <<WRAP
#!/usr/bin/env bash
# Auto-generated: starts ComfyUI bound to 127.0.0.1 only.
# CPU-safe (--cpu flag); GPU/MPS used automatically if available when omitted.
# Usage: comfyui-server [extra ComfyUI args]
set -euo pipefail

COMFYUI_SRC="${COMFYUI_SRC}"
COMFYUI_VENV="${COMFYUI_VENV}"
COMFYUI_OUTPUTS="${COMFYUI_OUTPUTS}"
COMFYUI_TEMP="${COMFYUI_TEMP}"

cd "\${COMFYUI_SRC}"
exec "\${COMFYUI_VENV}/bin/python" main.py \\
    --listen ${COMFYUI_HOST} \\
    --port ${COMFYUI_PORT} \\
    --cpu \\
    --output-directory "\${COMFYUI_OUTPUTS}" \\
    --temp-directory "\${COMFYUI_TEMP}" \\
    "\$@"
WRAP
    chmod +x "${wrapper}"
    ok "Generated wrapper: ${wrapper}"
}

generate_comfyui_mcp_wrapper() {
    # mcp-comfyui: the MCP stdio server registered with Claude/Windsurf.
    # On first call it starts ComfyUI in the background if not running,
    # waits for it to become ready, then exec's the MCP bridge.
    local wrapper="${STACK_BIN}/mcp-comfyui"
    local effective_mcp_bin="${COMFYUI_MCP_BIN:-${COMFYUI_VENV}/bin/comfy-ui-mcp-server}"

    [[ "${SKIP_COMFYUI}" == "true" ]] && return
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate wrapper: ${wrapper}"
        return
    }

    cat >"${wrapper}" <<WRAP
#!/usr/bin/env bash
# Auto-generated MCP wrapper: mcp-comfyui
# Ensures ComfyUI is running at ${COMFYUI_HOST}:${COMFYUI_PORT},
# then starts the MCP stdio bridge.
set -euo pipefail

COMFYUI_URL="\${COMFYUI_URL:-http://${COMFYUI_HOST}:${COMFYUI_PORT}}"
COMFYUI_LOG="${STACK_LOGS}/comfyui.log"
COMFYUI_SERVER_BIN="${STACK_BIN}/comfyui-server"
# ▶ ADJUST the MCP bridge binary path here if it changes:
COMFYUI_MCP_BIN="${effective_mcp_bin}"

comfyui_ready() {
    curl -sf "\${COMFYUI_URL}/system_stats" >/dev/null 2>&1
}

if ! comfyui_ready; then
    echo "[mcp-comfyui] ComfyUI not running — starting in background..." >&2
    "\${COMFYUI_SERVER_BIN}" </dev/null >>"\${COMFYUI_LOG}" 2>&1 &
    COMFYUI_BG_PID=\$!

    TIMEOUT=120
    ELAPSED=0
    while ! comfyui_ready; do
        if [[ \${ELAPSED} -ge \${TIMEOUT} ]]; then
            echo "[mcp-comfyui] ERROR: ComfyUI did not start within \${TIMEOUT}s." >&2
            echo "[mcp-comfyui] Log: \${COMFYUI_LOG}" >&2
            exit 1
        fi
        sleep 2
        ELAPSED=\$((ELAPSED + 2))
    done
    echo "[mcp-comfyui] ComfyUI ready." >&2
fi

exec env COMFYUI_URL="\${COMFYUI_URL}" "\${COMFYUI_MCP_BIN}" "\$@"
WRAP
    chmod +x "${wrapper}"
    ok "Generated wrapper: ${wrapper}"
}

# =============================================================================
# COMFY_SKILL (extended ComfyUI MCP skill — this repo)
# =============================================================================
#
# comfy_skill is a Python package in the mcp-addons repo that extends the
# basic comfy-ui-mcp-server with:
#   - Five workflow families (txt2img, img2img, inpaint, upscale, product_render)
#   - Natural-language parameter extraction
#   - Automatic workflow routing
#   - Local file output with metadata
#
# It is installed as an editable package into the existing ComfyUI venv so it
# shares all ComfyUI/MCP dependencies without adding a new venv.

install_comfy_skill() {
    sep
    info "Installing comfy_skill (extended ComfyUI MCP skill)..."

    if [[ "${SKIP_COMFYUI}" == "true" ]]; then
        warn "Skipping comfy_skill — ComfyUI venv not available."
        return
    fi

    if [[ ! -f "${COMFY_SKILL_SRC}/pyproject.toml" ]]; then
        warn "comfy_skill source not found at ${COMFY_SKILL_SRC}/pyproject.toml"
        warn "  Ensure mcp-addons repo is present and complete."
        return
    fi

    if "${COMFYUI_VENV}/bin/pip" show comfy-skill &>/dev/null; then
        ok "comfy-skill already installed — reinstalling to pick up changes..."
    fi

    run "${COMFYUI_VENV}/bin/pip" install --quiet -e "${COMFY_SKILL_SRC}"
    ok "Installed: comfy-skill (editable, from ${COMFY_SKILL_SRC})"
}

# =============================================================================
# CHECKPOINT DOWNLOAD MENU
# =============================================================================
#
# Presents an interactive numbered menu of popular model checkpoints.
# Skipped if: ComfyUI not installed, a checkpoint already exists, or
# stdin is not a terminal (non-interactive / CI environments).

select_and_download_checkpoint() {
    [[ "${SKIP_COMFYUI}" == "true" ]] && return

    # Skip if a checkpoint already exists.
    local existing
    existing=$(find "${COMFYUI_MODELS}/checkpoints" -maxdepth 1 \
        \( -name "*.safetensors" -o -name "*.ckpt" \) 2>/dev/null | head -1)
    if [[ -n "${existing}" ]]; then
        ok "Checkpoint already present — skipping model download menu."
        ok "  Found: $(basename "${existing}")"
        return
    fi

    # Skip in non-interactive environments.
    if [[ ! -t 0 ]] && [[ "${DRY_RUN}" == "false" ]]; then
        warn "Non-interactive shell — skipping checkpoint download menu."
        warn "  Download a checkpoint manually to: ${COMFYUI_MODELS}/checkpoints/"
        return
    fi

    sep
    info "No model checkpoints found. Select one to download (or skip):"
    printf '\n' >&2

    # Menu entries: "display_name|filename|url|approx_size|note"
    local -a entries=(
        "SD v1.5 (CPU-viable, 4.3 GB)|v1-5-pruned-emaonly.safetensors|https://huggingface.co/Comfy-Org/stable-diffusion-v1-5/resolve/main/official_sd_v1-5.safetensors|4.3 GB|Best for CPU; widest LoRA/extension support"
        "SDXL Turbo fp16 (fast few-step, 6.7 GB)|sd_xl_turbo_1.0_fp16.safetensors|https://huggingface.co/stabilityai/sdxl-turbo/resolve/main/sd_xl_turbo_1.0_fp16.safetensors|6.7 GB|1-4 step generation; Apple Silicon recommended"
        "SDXL Base 1.0 (high quality, 6.9 GB)|sd_xl_base_1.0.safetensors|https://huggingface.co/stabilityai/stable-diffusion-xl-base-1.0/resolve/main/sd_xl_base_1.0.safetensors|6.9 GB|Best quality; GPU/Apple Silicon recommended"
        "None — I will download a model manually|||"
    )

    local i=1
    for entry in "${entries[@]}"; do
        local name size note
        name="$(echo "${entry}" | cut -d'|' -f1)"
        note="$(echo "${entry}" | cut -d'|' -f5)"
        if [[ -n "${note}" ]]; then
            printf '  %d) %s\n     %s\n\n' "${i}" "${name}" "${note}" >&2
        else
            printf '  %d) %s\n\n' "${i}" "${name}" >&2
        fi
        i=$((i+1))
    done

    local choice
    while true; do
        printf 'Enter choice [1-%d]: ' "${#entries[@]}" >&2
        if [[ "${DRY_RUN}" == "true" ]]; then
            printf '1 (dry-run — selecting option 1 for demonstration)\n' >&2
            choice=1
            break
        fi
        read -r choice </dev/tty
        if [[ "${choice}" =~ ^[0-9]+$ ]] \
            && [[ "${choice}" -ge 1 ]] \
            && [[ "${choice}" -le "${#entries[@]}" ]]; then
            break
        fi
        warn "Invalid choice. Enter a number between 1 and ${#entries[@]}."
    done

    local selected="${entries[$((choice-1))]}"
    local filename url
    filename="$(echo "${selected}" | cut -d'|' -f2)"
    url="$(echo "${selected}" | cut -d'|' -f3)"

    if [[ -z "${url}" ]]; then
        info "Skipping model download."
        info "  Add a checkpoint later to: ${COMFYUI_MODELS}/checkpoints/"
        return
    fi

    local dest="${COMFYUI_MODELS}/checkpoints/${filename}"
    info "Downloading: ${filename}"
    info "  Source: ${url}"
    info "  Destination: ${dest}"
    info "  This may take several minutes depending on your connection speed."

    if [[ "${DRY_RUN}" == "true" ]]; then
        info "[DRY-RUN] Would run: curl -L --progress-bar -o '${dest}' '${url}'"
        return
    fi

    curl -L --progress-bar -o "${dest}.tmp" "${url}" \
        && mv "${dest}.tmp" "${dest}" \
        || { rm -f "${dest}.tmp"; die "Download failed: ${url}"; }

    ok "Downloaded: ${dest}"
}

generate_comfy_skill_wrapper() {
    # mcp-comfyui-skill: richer MCP server (workflow routing, 5 workflow families).
    # Starts ComfyUI in the background if not running, then exec's the skill server.
    local wrapper="${STACK_BIN}/mcp-comfyui-skill"

    [[ "${SKIP_COMFYUI}" == "true" ]] && return
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate wrapper: ${wrapper}"
        return
    }

    cat >"${wrapper}" <<WRAP
#!/usr/bin/env bash
# Auto-generated MCP wrapper: mcp-comfyui-skill
# Ensures ComfyUI is running at ${COMFYUI_HOST}:${COMFYUI_PORT},
# then starts the comfy_skill extended MCP server.

COMFYUI_URL="\${COMFYUI_URL:-http://${COMFYUI_HOST}:${COMFYUI_PORT}}"
COMFYUI_OUTPUT_DIR="\${COMFYUI_OUTPUT_DIR:-${COMFYUI_OUTPUTS}}"
COMFYUI_LOG="${STACK_LOGS}/comfyui.log"
COMFYUI_SERVER_BIN="${STACK_BIN}/comfyui-server"
COMFY_SKILL_BIN="${COMFYUI_VENV}/bin/comfy-skill"

comfyui_ready() {
    curl -sf "\${COMFYUI_URL}/system_stats" >/dev/null 2>&1
}

if ! comfyui_ready; then
    echo "[mcp-comfyui-skill] ComfyUI not running — starting in background..." >&2
    "\${COMFYUI_SERVER_BIN}" </dev/null >>"\${COMFYUI_LOG}" 2>&1 &
    COMFYUI_BG_PID=\$!
    TIMEOUT=60
    ELAPSED=0
    while ! comfyui_ready; do
        sleep 1; ELAPSED=\$((ELAPSED+1))
        if [[ \${ELAPSED} -ge \${TIMEOUT} ]]; then
            echo "[mcp-comfyui-skill] ERROR: ComfyUI did not start within \${TIMEOUT}s." >&2
            echo "[mcp-comfyui-skill] Log: \${COMFYUI_LOG}" >&2
            exit 1
        fi
    done
    echo "[mcp-comfyui-skill] ComfyUI ready." >&2
fi

exec env \
    COMFYUI_URL="\${COMFYUI_URL}" \
    COMFYUI_OUTPUT_DIR="\${COMFYUI_OUTPUT_DIR}" \
    "\${COMFY_SKILL_BIN}" "\$@"
WRAP
    chmod +x "${wrapper}"
    ok "Generated wrapper: ${wrapper}"
}

# =============================================================================
# PLANTUML + GRAPHVIZ — Local diagram rendering
# =============================================================================
#
# PlantUML renders .puml source files to PNG/SVG locally.
# Graphviz (dot) is required for class/component/deployment diagrams;
# sequence/activity/state diagrams work without it.
#
# Install priority:
#   1. plantuml/dot already in PATH → use them (no-op)
#   2. brew install plantuml graphviz (no sudo on /opt/homebrew)
#   3. Fallback: download plantuml.jar; warn about missing graphviz
#
# Java is required to run plantuml.jar.  We detect the system JVM; JDK 11+
# is required by PlantUML 1.2023+.

find_java() {
    # Populate PLANTUML_JAVA_CMD with a usable java >= 11.
    local candidates=(
        "java"
        "/Library/Java/JavaVirtualMachines/jdk-18.0.2.jdk/Contents/Home/bin/java"
        "/Library/Java/JavaVirtualMachines/jdk-17.jdk/Contents/Home/bin/java"
        "/Library/Java/JavaVirtualMachines/jdk-11.jdk/Contents/Home/bin/java"
        "/opt/homebrew/opt/openjdk/bin/java"
        "/opt/homebrew/opt/openjdk@17/bin/java"
        "/opt/homebrew/opt/openjdk@11/bin/java"
        "/usr/libexec/java_home"
    )

    local cmd
    for cmd in "${candidates[@]}"; do
        command -v "${cmd}" &>/dev/null || [[ -x "${cmd}" ]] || continue
        local ver
        ver=$("${cmd}" -version 2>&1 | head -1 | grep -oE '[0-9]+' | head -1)
        if [[ -n "${ver}" && "${ver}" -ge 11 ]]; then
            PLANTUML_JAVA_CMD="${cmd}"
            return 0
        fi
    done

    # macOS java_home helper
    if command -v /usr/libexec/java_home &>/dev/null; then
        local home
        home="$(/usr/libexec/java_home 2>/dev/null || true)"
        if [[ -n "${home}" && -x "${home}/bin/java" ]]; then
            PLANTUML_JAVA_CMD="${home}/bin/java"
            return 0
        fi
    fi

    return 1
}

install_graphviz() {
    if command -v dot &>/dev/null; then
        GRAPHVIZ_AVAILABLE=true
        ok "Graphviz (dot) already available: $(command -v dot)"
        return
    fi

    if command -v brew &>/dev/null; then
        info "Installing Graphviz via Homebrew..."
        if run brew install --quiet graphviz 2>/dev/null; then
            GRAPHVIZ_AVAILABLE=true
            ok "Graphviz installed via Homebrew."
            return
        fi
        warn "Homebrew graphviz install failed."
    fi

    warn "Graphviz (dot) not found — class/component/deployment diagrams may not render."
    warn "  Install: brew install graphviz"
    GRAPHVIZ_AVAILABLE=false
}

install_plantuml() {
    sep
    info "Installing PlantUML (local diagram renderer)..."

    # 1. Already a plantuml binary in PATH?
    if command -v plantuml &>/dev/null; then
        PLANTUML_CMD="$(command -v plantuml)"
        PLANTUML_AVAILABLE=true
        ok "PlantUML already installed: ${PLANTUML_CMD}"
        return
    fi

    # 2. Our jar wrapper already in STACK_BIN?
    if [[ -f "${STACK_BIN}/plantuml-render" && -f "${PLANTUML_JAR}" ]]; then
        ok "PlantUML jar already present: ${PLANTUML_JAR}"
        PLANTUML_AVAILABLE=true
        return
    fi

    # 3. Try Homebrew (handles java/graphviz deps cleanly, no sudo needed).
    if command -v brew &>/dev/null; then
        info "Attempting: brew install plantuml graphviz..."
        if run brew install --quiet plantuml graphviz 2>/dev/null; then
            if command -v plantuml &>/dev/null; then
                PLANTUML_CMD="$(command -v plantuml)"
                PLANTUML_AVAILABLE=true
                GRAPHVIZ_AVAILABLE=true
                ok "PlantUML installed via Homebrew: ${PLANTUML_CMD}"
                return
            fi
        fi
        warn "Homebrew install failed — falling back to jar download."
    fi

    # 4. Fallback: download plantuml.jar with curl.
    if [[ ! -f "${PLANTUML_JAR}" ]]; then
        if ! find_java; then
            warn "No suitable Java (>= 11) found — cannot use PlantUML jar."
            warn "  Install: brew install openjdk  OR  download from https://adoptium.net"
            warn "  Then re-run this script."
            PLANTUML_AVAILABLE=false
            return
        fi

        info "Downloading plantuml-${PLANTUML_VERSION}.jar..."
        if run curl -fsSL --progress-bar \
                -o "${PLANTUML_JAR}" \
                "${PLANTUML_JAR_URL}"; then
            ok "Downloaded: ${PLANTUML_JAR}"
        else
            warn "Failed to download plantuml.jar from ${PLANTUML_JAR_URL}"
            warn "  Check your connection or install manually."
            PLANTUML_AVAILABLE=false
            return
        fi
    else
        ok "PlantUML jar already present: ${PLANTUML_JAR}"
    fi

    find_java || {
        warn "Java not found — plantuml.jar cannot be used."
        PLANTUML_AVAILABLE=false
        return
    }

    PLANTUML_AVAILABLE=true
    ok "PlantUML (jar mode) ready.  Java: ${PLANTUML_JAVA_CMD}"
}

generate_plantuml_render_wrapper() {
    # plantuml-render: unified wrapper that works whether PlantUML was installed
    # via brew (binary) or downloaded as a jar.
    local wrapper="${STACK_BIN}/plantuml-render"

    [[ "${PLANTUML_AVAILABLE}" == "false" ]] && {
        warn "Skipping plantuml-render wrapper — PlantUML not available."
        return
    }
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate: ${wrapper}"
        return
    }

    # Determine effective command to embed in the wrapper.
    local effective_cmd
    if [[ -n "${PLANTUML_CMD}" ]]; then
        # Installed binary (brew).
        effective_cmd="${PLANTUML_CMD}"
        cat >"${wrapper}" <<WRAP
#!/usr/bin/env bash
# plantuml-render — render a .puml file to PNG or SVG using local PlantUML.
# Usage: plantuml-render [-tsvg] <file.puml> [<file2.puml> ...]
#        plantuml-render -tpng diagram.puml
#        cat diagram.puml | plantuml-render -pipe -tpng > diagram.png
PLANTUML_BIN="${effective_cmd}"
exec "\${PLANTUML_BIN}" "\$@"
WRAP
    else
        # Jar mode.
        cat >"${wrapper}" <<WRAP
#!/usr/bin/env bash
# plantuml-render — render a .puml file to PNG or SVG using local PlantUML jar.
# Usage: plantuml-render [-tsvg] <file.puml> [<file2.puml> ...]
#        plantuml-render -tpng diagram.puml
#        cat diagram.puml | plantuml-render -pipe -tpng > diagram.png
JAVA_CMD="${PLANTUML_JAVA_CMD}"
PLANTUML_JAR="${PLANTUML_JAR}"
exec "\${JAVA_CMD}" -jar "\${PLANTUML_JAR}" "\$@"
WRAP
    fi

    chmod +x "${wrapper}"
    ok "Generated wrapper: ${wrapper}"
}

generate_diagram_command() {
    # generate-diagram: renders a .puml file and saves output to DIAGRAMS_OUTPUT.
    # Usage:
    #   generate-diagram <file.puml>              → renders to DIAGRAMS_OUTPUT as PNG
    #   generate-diagram -svg <file.puml>         → renders as SVG
    #   generate-diagram --text "@startuml\n..."  → renders inline PlantUML text
    local cmd="${STACK_BIN}/generate-diagram"

    [[ "${PLANTUML_AVAILABLE}" == "false" ]] && {
        warn "Skipping generate-diagram — PlantUML not available."
        return
    }
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate: ${cmd}"
        return
    }

    cat >"${cmd}" <<WRAP
#!/usr/bin/env bash
# generate-diagram — render PlantUML source to PNG/SVG in the diagrams output dir.
#
# Usage:
#   generate-diagram <file.puml>          Render file.puml → PNG in DIAGRAMS_OUTPUT
#   generate-diagram -svg <file.puml>     Render as SVG instead
#   generate-diagram --text <puml_text>   Render inline PlantUML text → PNG
#   generate-diagram --help
#
# Output directory: ${DIAGRAMS_OUTPUT}
# PlantUML renderer: ${STACK_BIN}/plantuml-render

set -euo pipefail

RENDER="${STACK_BIN}/plantuml-render"
OUT_DIR="${DIAGRAMS_OUTPUT}"
FORMAT="-tpng"
INPUT_FILE=""
INLINE_TEXT=""

usage() {
    sed -n '2,10p' "\$0"
    exit 0
}

while [[ \$# -gt 0 ]]; do
    case "\$1" in
        --help|-h) usage ;;
        -svg|--svg) FORMAT="-tsvg"; shift ;;
        --text) INLINE_TEXT="\${2:-}"; shift 2 ;;
        -*) echo "Unknown flag: \$1" >&2; exit 1 ;;
        *) INPUT_FILE="\$1"; shift ;;
    esac
done

mkdir -p "\${OUT_DIR}"

if [[ -n "\${INLINE_TEXT}" ]]; then
    TMP="\$(mktemp "\${OUT_DIR}/diagram_XXXXXX.puml")"
    printf '%s\n' "\${INLINE_TEXT}" >"\${TMP}"
    INPUT_FILE="\${TMP}"
fi

if [[ -z "\${INPUT_FILE}" ]]; then
    echo "[generate-diagram] ERROR: no input file or --text provided." >&2
    exit 1
fi

if [[ ! -f "\${INPUT_FILE}" ]]; then
    echo "[generate-diagram] ERROR: file not found: \${INPUT_FILE}" >&2
    exit 1
fi

# Copy to output dir so rendered output lands there.
BASE="\$(basename "\${INPUT_FILE}" .puml)"
DEST_PUML="\${OUT_DIR}/\${BASE}.puml"

if [[ "\$(realpath "\${INPUT_FILE}")" != "\$(realpath "\${DEST_PUML}" 2>/dev/null || echo '')" ]]; then
    cp "\${INPUT_FILE}" "\${DEST_PUML}"
fi

echo "[generate-diagram] Rendering \${DEST_PUML} (\${FORMAT}) → \${OUT_DIR}/" >&2
"\${RENDER}" "\${FORMAT}" -o "\${OUT_DIR}" "\${DEST_PUML}"

EXT="\${FORMAT/-t/}"
RENDERED="\${OUT_DIR}/\${BASE}.\${EXT}"
if [[ -f "\${RENDERED}" ]]; then
    echo "[generate-diagram] Output: \${RENDERED}"
else
    echo "[generate-diagram] WARNING: expected output not found: \${RENDERED}" >&2
fi
WRAP

    chmod +x "${cmd}"
    ok "Generated command: ${cmd}"
}

install_diagram_skill() {
    sep
    info "Installing diagram-generator skill to ${SKILLS_DIR}/diagram-generator/ ..."

    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would write: ${SKILLS_DIR}/diagram-generator/SKILL.md"
        return
    }

    run mkdir -p "${SKILLS_DIR}/diagram-generator"
    # Remove legacy flat file if present
    [[ -f "${SKILLS_DIR}/diagram-generator.md" ]] && rm -f "${SKILLS_DIR}/diagram-generator.md"

    cat >"${SKILLS_DIR}/diagram-generator/SKILL.md" <<'SKILL'
# diagram-generator

Generate PlantUML diagrams from natural language requests, save the source file
locally, and render it to PNG or SVG using local PlantUML.

## When to use this skill

Invoke `/diagram-generator` when asked to:
- Create a UML diagram (class, sequence, component, activity, state, deployment)
- Visualise an architecture, workflow, data flow, or system interaction
- Document relationships between modules, services, or processes
- Produce a diagram from code or a written description

## Step-by-step behaviour

1. **Classify the request** — determine the most appropriate diagram type from
   the table below.  When in doubt, prefer sequence for flows, class for
   structure, component for architecture.

2. **Generate valid PlantUML** — write clean, renderable PlantUML text.
   Follow the quality guidelines below.

3. **Save the .puml source** — write the PlantUML text to a local file:
   - Suggested path: `~/.local/mcp-stack/state/diagrams/<name>.puml`
   - Use a descriptive `<name>` derived from the subject (snake_case)

4. **Render locally** — call the local renderer:
   ```
   generate-diagram <name>.puml
   generate-diagram -svg <name>.puml   # for SVG output
   ```
   The renderer is at `~/.local/mcp-stack/bin/generate-diagram`.
   It saves rendered output to `~/.local/mcp-stack/state/diagrams/`.

5. **Report back** — tell the user:
   - Path to the `.puml` source
   - Path to the rendered image (`.png` or `.svg`)
   - Diagram type used

## Diagram type selection

| Request keywords                               | Diagram type   |
|------------------------------------------------|----------------|
| flow, workflow, interaction, request/response  | sequence       |
| class, object, inheritance, attributes, method | class          |
| component, module, service, architecture, MCP  | component      |
| step, process, activity, decision, branch      | activity       |
| state, transition, FSM, lifecycle              | state          |
| deploy, infrastructure, node, server, network  | deployment     |
| package, namespace, subsystem                  | package        |

If multiple types fit, pick the one that will be most readable for the scope.

## PlantUML syntax reference

### Sequence diagram
```plantuml
@startuml sequence_example
title MCP Tool Request Flow

actor User
participant "Claude Code" as CC
participant "MCP Server" as MCP
participant "Local Tool" as Tool

User -> CC: natural language request
CC -> MCP: list_tools()
MCP --> CC: [tool list]
CC -> MCP: call_tool(name, args)
MCP -> Tool: execute
Tool --> MCP: result
MCP --> CC: ToolResult
CC --> User: response
@enduml
```

### Class diagram
```plantuml
@startuml class_example
title ComfySkill Package Structure

class ComfySkillConfig {
  + comfyui_url: str
  + default_checkpoint: str
  + default_steps: int
  + output_path(filename): str
}

class Executor {
  + run_generation(config, workflow, params): dict
  - upload_image(config, path): str
  - queue_prompt(config, wf, id): str
  - wait_for_completion(config, id, cid): void
}

class Router {
  + select_workflow(params): str
}

class Parser {
  + parse_request(text, explicit): dict
}

ComfySkillConfig --> Executor
Router --> Executor
Parser --> Executor
@enduml
```

### Component diagram
```plantuml
@startuml component_example
title Local MCP Stack Architecture

package "Claude Code" {
  [Claude Agent]
  [MCP Client]
}

package "MCP Stack (~/.local/mcp-stack)" {
  [mcp-memory]
  [mcp-sqlite]
  [mcp-sequential-thinking]
  [mcp-filesystem]
  [mcp-comfyui-skill]
  [plantuml-render]
}

database "State" {
  [memory.json]
  [global.db]
  [diagrams/]
  [comfyui/outputs/]
}

[Claude Agent] --> [MCP Client]
[MCP Client] --> [mcp-memory]
[MCP Client] --> [mcp-sqlite]
[MCP Client] --> [mcp-comfyui-skill]
[MCP Client] --> [plantuml-render]
[mcp-memory] --> [memory.json]
[mcp-sqlite] --> [global.db]
[plantuml-render] --> [diagrams/]
[mcp-comfyui-skill] --> [comfyui/outputs/]
@enduml
```

### Activity diagram
```plantuml
@startuml activity_example
title install-mcp-stack.sh Flow

start
:check_deps;
if (all deps present?) then (yes)
  :setup_dirs;
  :install_node_mcps;
  :install_sqlite_mcp;
  :install_codebase_memory;
  if (Python 3.12+ found?) then (yes)
    :install_comfyui;
    :install_comfy_skill;
  else (no)
    :warn — skip ComfyUI;
  endif
  :install_plantuml;
  :generate_all_wrappers;
  :configure_claude_code;
  :configure_windsurf;
  :smoke_test_plantuml;
  :print_summary;
else (no)
  :die — missing deps;
endif
stop
@enduml
```

### State diagram
```plantuml
@startuml state_example
title ComfyUI Prompt Lifecycle

[*] --> Queued : POST /prompt
Queued --> Executing : worker picks up
Executing --> Executing : processing nodes
Executing --> Complete : node=null signal
Executing --> Failed : execution_error
Complete --> [*] : fetch output via GET /history
Failed --> [*] : log error
@enduml
```

### Deployment diagram
```plantuml
@startuml deployment_example
title Local AI Stack Deployment

node "macOS Workstation" {
  node "Claude Code Process" {
    component "Claude Agent"
    component "MCP Client"
  }

  node "MCP Servers (stdio)" {
    component "mcp-memory"
    component "mcp-comfyui-skill"
    component "plantuml-render"
  }

  node "ComfyUI Process (port 8188)" {
    component "ComfyUI API"
    component "Stable Diffusion"
    database "Models"
  }

  node "File System" {
    database "~/.local/mcp-stack/state"
  }
}

[MCP Client] --> [mcp-memory] : stdio
[MCP Client] --> [mcp-comfyui-skill] : stdio
[mcp-comfyui-skill] --> [ComfyUI API] : HTTP :8188
[plantuml-render] --> [~/.local/mcp-stack/state] : write diagrams/
@enduml
```

## Quality guidelines

- Keep diagrams focused: one concern per diagram, max ~20 nodes
- Use `title` to label every diagram
- Use `note` for clarifying remarks on complex nodes
- Prefer short, descriptive names (no spaces — use underscores or CamelCase)
- Align arrows so the main flow reads top-to-bottom or left-to-right
- For sequence diagrams, group related messages with `group` or `box`
- For large class diagrams, show only the most important relationships
- Avoid nesting more than 3 levels deep in component/deployment diagrams
- Test that the diagram compiles before reporting success

## Error handling

- If `generate-diagram` is not available, write the .puml file and ask the
  user to render it with: `plantuml-render diagram.puml`
- If graphviz is missing, sequence/activity/state diagrams still render;
  class/component/deployment may fail — tell the user to run:
  `brew install graphviz`
- If java is missing, PlantUML jar cannot run; tell the user:
  `brew install openjdk` or install via https://adoptium.net

## Output locations

- PlantUML source: `~/.local/mcp-stack/state/diagrams/<name>.puml`
- Rendered PNG:    `~/.local/mcp-stack/state/diagrams/<name>.png`
- Rendered SVG:    `~/.local/mcp-stack/state/diagrams/<name>.svg`

Use absolute paths when reporting output locations.
SKILL

    ok "Installed skill: ${SKILLS_DIR}/diagram-generator/SKILL.md"
    info "Invoke with: /diagram-generator"
}

install_generate_image_skill() {
    sep
    info "Installing generate-image skill to ${SKILLS_DIR}/generate-image/ ..."

    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would write: ${SKILLS_DIR}/generate-image/SKILL.md"
        return
    }

    run mkdir -p "${SKILLS_DIR}/generate-image"

    cat >"${SKILLS_DIR}/generate-image/SKILL.md" <<'SKILL'
# generate-image

Generate images using the local ComfyUI MCP skill (`mcp-comfyui-skill`).
Supports five workflow families with automatic routing from natural language.

## When to use this skill

Invoke `/generate-image` when asked to:
- Generate an image from a text prompt (txt2img)
- Transform or restyle an existing image (img2img)
- Fill in or remove part of an image using a mask (inpaint)
- Upscale or add detail to an existing image (upscale)
- Create a product photography or hardware mockup render (product_render)

## Step-by-step behaviour

1. **Identify the workflow** — use the routing rules below to determine which
   workflow applies, or use the explicit `workflow` parameter if the user
   specifies one.

2. **Call the MCP tool** — invoke `mcp-comfyui-skill generate_image` with the
   resolved parameters.

3. **Report back** — show the returned image inline and report the output path.

## Workflow routing rules (priority order)

| Condition | Selected workflow |
|---|---|
| Explicit `workflow` param | that workflow |
| Prompt contains: `upscale`, `hires`, `highres`, `refine` | `upscale` |
| Prompt contains: `product`, `render`, `mockup`, `studio`, `catalog`, `front panel` | `product_render` |
| `input_image` + `mask_image` both supplied | `inpaint` |
| `input_image` supplied (no mask) | `img2img` |
| Default | `txt2img` |

## Workflows

### txt2img
Text-to-image. No input image required.

Parameters: `prompt`, `negative_prompt`, `width`, `height`, `steps`, `cfg`, `seed`, `checkpoint`

Example:
```
/generate-image a photoreal black bass pedal with six knobs, no branding
```

### img2img
Restyle or transform an existing image.

Required: `input_image` (absolute local path)
Key param: `denoise` — transformation strength (default 0.6; lower = closer to original)

Example:
```
/generate-image enhance colors and add studio lighting | input_image=/path/photo.png denoise=0.5
```

### inpaint
Regenerate a masked region of an image.
White pixels in the mask are regenerated; black pixels are preserved.

Required: `input_image`, `mask_image` (absolute local paths)
Key param: `denoise` (default 0.5)

Example:
```
/generate-image remove the logo | input_image=/path/panel.png mask_image=/path/mask.png
```

### upscale
Upscale an image and add detail via a second-pass KSampler (denoise=0.4).

Required: `input_image`
Optional: `width`/`height` to set target resolution (default: 2× source)

Example:
```
/generate-image Upscale this image | input_image=/path/draft.png
```

### product_render
Optimised for product photography and hardware mockups.
Defaults: 1024×1024, 35 steps, CFG 6.0, dpmpp_2m/karras.
Positive prefix: "product photography, studio lighting, centered composition, clean background, high detail"

Example:
```
/generate-image studio mockup of a rack unit with brushed aluminum front panel and blue VU meters
```

## Parameters reference

| Parameter | Type | Description |
|---|---|---|
| `prompt` | string | Image description (required) |
| `negative_prompt` | string | What to avoid |
| `workflow` | string | Explicit workflow override |
| `input_image` | string | Absolute path to source image |
| `mask_image` | string | Absolute path to inpaint mask |
| `width` | int | Output width in pixels |
| `height` | int | Output height in pixels |
| `steps` | int | KSampler steps |
| `cfg` | float | Classifier-free guidance scale |
| `denoise` | float | Denoising strength (img2img/inpaint/upscale) |
| `seed` | int | RNG seed (-1 for random) |
| `checkpoint` | string | Checkpoint filename override |

## Output

The tool returns:
- The generated image inline (base64, displayed directly by Claude)
- The local file path: `~/.local/mcp-stack/state/comfyui/outputs/<filename>`

## Prerequisites

- ComfyUI running (or the wrapper will start it automatically)
- At least one checkpoint in `~/.local/mcp-stack/state/comfyui/models/checkpoints/`
- Default checkpoint: `v1-5-pruned-emaonly.safetensors`
SKILL

    ok "Installed skill: ${SKILLS_DIR}/generate-image/SKILL.md"
    info "Invoke with: /generate-image"
}

smoke_test_plantuml() {
    sep
    info "Smoke-testing PlantUML renderer..."

    [[ "${PLANTUML_AVAILABLE}" == "false" ]] && {
        warn "Skipping smoke test — PlantUML not available."
        return
    }
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would smoke-test PlantUML."
        return
    }
    [[ ! -x "${STACK_BIN}/plantuml-render" ]] && {
        warn "plantuml-render not found — skipping smoke test."
        return
    }

    local test_puml="${DIAGRAMS_OUTPUT}/smoke_test.puml"
    local test_png="${DIAGRAMS_OUTPUT}/smoke_test.png"

    cat >"${test_puml}" <<'PUML'
@startuml
title MCP Stack — Smoke Test
actor User
participant "Claude Code" as CC
participant "MCP Server" as MCP
User -> CC: /diagram-generator
CC -> MCP: call generate-diagram
MCP --> CC: diagram rendered
CC --> User: .puml + .png paths
@enduml
PUML

    if "${STACK_BIN}/plantuml-render" -tpng -o "${DIAGRAMS_OUTPUT}" "${test_puml}" \
            >/dev/null 2>&1; then
        if [[ -f "${test_png}" ]]; then
            ok "PlantUML smoke test passed: ${test_png}"
        else
            warn "PlantUML ran but output file not found at: ${test_png}"
        fi
    else
        warn "PlantUML smoke test failed — check ${DIAGRAMS_OUTPUT}/smoke_test.puml"
        warn "  Manual test: plantuml-render -tpng ${test_puml}"
    fi
}

generate_all_wrappers() {
    sep
    info "Generating wrapper scripts in ${STACK_BIN} ..."
    generate_node_wrapper "mcp-filesystem"          "mcp-server-filesystem"
    generate_node_wrapper "mcp-memory"              "mcp-server-memory"
    generate_node_wrapper "mcp-sequential-thinking" "mcp-server-sequential-thinking"
    generate_sqlite_wrapper
    generate_comfyui_server_wrapper
    generate_comfyui_mcp_wrapper
    generate_comfy_skill_wrapper
    generate_plantuml_render_wrapper
    generate_diagram_command
}

# =============================================================================
# SHARED update-codebase HELPER
# =============================================================================
#
# This helper is called by git hooks and per-repo update scripts.
# It implements:
#   - Atomic mkdir-based per-repo locking (portable, no flock required)
#   - Stale lock detection (if previous PID is gone, clean up and proceed)
#   - Incremental update via codebase-memory-mcp cli index_repository
#   - Logging to STACK_LOGS/update-<context>.log
#
# Usage: update-codebase <context-name> <repo-path>
# Always exits 0 (safe for git hooks even in background mode).

generate_update_codebase_helper() {
    local helper="${STACK_BIN}/update-codebase"
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate: ${helper}"
        return
    }

    cat >"${helper}" <<'HELPER'
#!/usr/bin/env bash
# update-codebase — updates the codebase-memory index for one repository.
# Called by git hooks (post-commit, post-merge, post-checkout) and update
# scripts. Implements portable per-repo locking via atomic mkdir.
#
# Usage: update-codebase <context-name> <repo-path>
# Always exits 0 so git operations are never blocked.

CONTEXT_NAME="${1:-}"
REPO_PATH="${2:-}"

if [[ -z "${CONTEXT_NAME}" || -z "${REPO_PATH}" ]]; then
    echo "[update-codebase] ERROR: missing arguments." >&2
    exit 0  # never block git
fi

CODEBASE_MEMORY_BIN="CODEBASE_MEMORY_BIN_PLACEHOLDER"
STACK_BIN="STACK_BIN_PLACEHOLDER"
STACK_LOGS="STACK_LOGS_PLACEHOLDER"
CODEBASE_MEMORY_STATE="CODEBASE_MEMORY_STATE_PLACEHOLDER"

LOG="${STACK_LOGS}/update-${CONTEXT_NAME}.log"
STATE_DIR="${CODEBASE_MEMORY_STATE}/${CONTEXT_NAME}"
LOCK_DIR="${STATE_DIR}/update.lock"
PID_FILE="${LOCK_DIR}/pid"

# Ensure state dir exists.
mkdir -p "${STATE_DIR}" 2>/dev/null || true

# ── PROJECT-SCOPE CHECK ───────────────────────────────────────────────────────
# Ensure .claude/settings.json exists in the repo with project-scoped MCP
# entries. This repairs missing configs after a fresh clone, branch switch, or
# rebase. Runs silently in background context — any failure is non-fatal.
"${STACK_BIN}/ensure-project-mcp-config" "${CONTEXT_NAME}" "${REPO_PATH}" \
    >>"${LOG}" 2>&1 || true

# ── LOCKING ──────────────────────────────────────────────────────────────────
# Atomic mkdir: only one process succeeds; others skip gracefully.
acquire_lock() {
    if mkdir "${LOCK_DIR}" 2>/dev/null; then
        printf '%s\n' "$$" >"${PID_FILE}"
        return 0
    fi
    # Lock exists — check if holding process is still alive.
    local lock_pid
    lock_pid=$(cat "${PID_FILE}" 2>/dev/null || echo "")
    if [[ -n "${lock_pid}" ]] && ! kill -0 "${lock_pid}" 2>/dev/null; then
        # Stale lock — clean up and retry once.
        rm -rf "${LOCK_DIR}" 2>/dev/null || true
        if mkdir "${LOCK_DIR}" 2>/dev/null; then
            printf '%s\n' "$$" >"${PID_FILE}"
            return 0
        fi
    fi
    return 1
}

release_lock() {
    rm -rf "${LOCK_DIR}" 2>/dev/null || true
}

if ! acquire_lock; then
    # Another update is in progress — skip silently.
    exit 0
fi
trap "release_lock" EXIT INT TERM

# ── INCREMENTAL UPDATE ────────────────────────────────────────────────────────
# Build the JSON argument (Python ensures correct escaping for any path).
REPO_JSON=$(python3 -c \
    "import json,sys; print(json.dumps({'repo_path': sys.argv[1]}))" \
    "${REPO_PATH}" 2>/dev/null) || REPO_JSON="{\"repo_path\":\"${REPO_PATH}\"}"

{
    printf '[%s] update-codebase: %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "${CONTEXT_NAME}"
    printf '  repo: %s\n' "${REPO_PATH}"
} >>"${LOG}" 2>&1

# ▶ ADJUST THIS BLOCK if the codebase-memory-mcp CLI changes.
# Current CLI: codebase-memory-mcp cli index_repository '{"repo_path":"..."}'
# This performs an incremental update if the tool supports it.
if "${CODEBASE_MEMORY_BIN}" cli index_repository "${REPO_JSON}" >>"${LOG}" 2>&1; then
    printf '  [OK] index updated\n' >>"${LOG}"
else
    printf '  [WARN] index_repository exited non-zero — see log: %s\n' "${LOG}" >>"${LOG}"
fi

exit 0
HELPER

    # Substitute the actual paths into the helper (not expandable in heredoc
    # with single-quotes, so we do a targeted sed replacement).
    sed -i '' \
        -e "s|CODEBASE_MEMORY_BIN_PLACEHOLDER|${CODEBASE_MEMORY_BIN}|g" \
        -e "s|STACK_BIN_PLACEHOLDER|${STACK_BIN}|g" \
        -e "s|STACK_LOGS_PLACEHOLDER|${STACK_LOGS}|g" \
        -e "s|CODEBASE_MEMORY_STATE_PLACEHOLDER|${CODEBASE_MEMORY_STATE}|g" \
        "${helper}"

    chmod +x "${helper}"
    ok "Generated: ${helper}"
}

# =============================================================================
# CONTEXT NAME UTILITIES
# =============================================================================

sanitize_context_name() {
    # Derives a deterministic, human-readable context name.
    #
    # If --workspace-root is set and the repo is under it, uses the relative
    # path from the workspace root for the cleanest names.
    # Falls back to the last 4 path components.
    #
    # Example (workspace_root = ~/workspace/go/src):
    #   ~/workspace/go/src/github.com/org/repo → codebase-memory-github-com-org-repo
    local repo_path="$1" rel_path

    if [[ -n "${WORKSPACE_ROOT}" && "${repo_path}" == "${WORKSPACE_ROOT}"/* ]]; then
        rel_path="${repo_path#${WORKSPACE_ROOT}/}"
    else
        rel_path=$(printf '%s' "${repo_path}" | rev | cut -d'/' -f1-4 | rev)
    fi

    local sanitized
    sanitized=$(printf '%s' "${rel_path}" \
        | tr '[:upper:]' '[:lower:]' \
        | tr -cs 'a-z0-9' '-' \
        | sed 's/--*/-/g' \
        | sed 's/^-//' \
        | sed 's/-$//')

    printf '%s' "codebase-memory-${sanitized}"
}

is_git_repo() {
    local path="$1"
    [[ -d "${path}" ]] && git -C "${path}" rev-parse --git-dir &>/dev/null
}

discover_repos() {
    # Finds all git repositories under a given root directory.
    # Uses find with -maxdepth to avoid runaway scanning.
    # macOS-safe: no GNU-only find options used.
    local root="$1"
    [[ -d "${root}" ]] || die "Workspace root does not exist: ${root}"

    info "Scanning for git repositories under: ${root}"

    local tmpfile
    tmpfile=$(mktemp /tmp/mcp-repos.XXXXXX)

    find "${root}" \
        -maxdepth 8 \
        -type d \
        -name '.git' \
        2>/dev/null \
        | while IFS= read -r gitdir; do
            printf '%s\n' "$(dirname "${gitdir}")"
          done \
        | sort -u >"${tmpfile}"

    local count
    count=$(wc -l <"${tmpfile}" | tr -d ' ')
    info "Found ${count} git repo(s)."
    cat "${tmpfile}"
    rm -f "${tmpfile}"
}

# =============================================================================
# CODEBASE-MEMORY CONTEXT: INITIAL INDEX
# =============================================================================
#
# ▶ ALL CLI CONSTRUCTION IS ISOLATED HERE.
# If the codebase-memory-mcp CLI changes, adjust run_codebase_memory_index()
# and ONLY that function.

run_codebase_memory_index() {
    local context_name="$1" repo_path="$2" state_dir="$3"

    [[ -f "${CODEBASE_MEMORY_BIN}" ]] \
        || die "codebase-memory-mcp not found: ${CODEBASE_MEMORY_BIN}"

    local index_cmd data_dir_flag repo_json log_file
    index_cmd=$(detect_codebase_memory_index_cmd "${CODEBASE_MEMORY_BIN}")
    data_dir_flag=$(detect_codebase_memory_data_dir_flag "${CODEBASE_MEMORY_BIN}")
    repo_json=$(python3 -c \
        "import json,sys; print(json.dumps({'repo_path': sys.argv[1]}))" \
        "${repo_path}")
    log_file="${STACK_LOGS}/index-${context_name}.log"

    info "Indexing '${context_name}'..."

    if [[ "${DRY_RUN}" == "true" ]]; then
        info "[DRY-RUN] Would index: ${repo_path}"
        return
    fi

    # Apply data-dir override if supported.
    local env_prefix="" extra_args=""
    if [[ "${data_dir_flag}" == env:* ]]; then
        local env_var="${data_dir_flag#env:}"
        env_prefix="${env_var}=${state_dir}"
    elif [[ -n "${data_dir_flag}" ]]; then
        extra_args="${data_dir_flag} ${state_dir}"
    fi

    local exit_code=0
    if [[ "${index_cmd}" == "cli" ]]; then
        # ▶ Current CLI: codebase-memory-mcp cli index_repository '{"repo_path":"..."}'
        if [[ -n "${env_prefix}" ]]; then
            env "${env_prefix}" \
                "${CODEBASE_MEMORY_BIN}" cli index_repository "${repo_json}" \
                >> "${log_file}" 2>&1 || exit_code=$?
        else
            "${CODEBASE_MEMORY_BIN}" cli index_repository "${repo_json}" \
                ${extra_args} \
                >> "${log_file}" 2>&1 || exit_code=$?
        fi
    else
        if [[ -n "${env_prefix}" ]]; then
            env "${env_prefix}" \
                "${CODEBASE_MEMORY_BIN}" "${index_cmd}" --path "${repo_path}" \
                >> "${log_file}" 2>&1 || exit_code=$?
        else
            "${CODEBASE_MEMORY_BIN}" "${index_cmd}" --path "${repo_path}" \
                ${extra_args} \
                >> "${log_file}" 2>&1 || exit_code=$?
        fi
    fi

    if [[ "${exit_code}" -ne 0 ]]; then
        warn "Index exited ${exit_code} for '${context_name}'. Log: ${log_file}"
    else
        ok "Indexed: ${context_name}"
    fi
}

# =============================================================================
# PER-REPO LAUNCHER AND UPDATE SCRIPTS
# =============================================================================

generate_codebase_memory_launcher() {
    # Per-repo launcher: starts the codebase-memory-mcp MCP stdio server.
    local context_name="$1" repo_path="$2" state_dir="$3"
    local launcher="${STACK_BIN}/launch-${context_name}"

    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate launcher: ${launcher}"
        return
    }

    local data_dir_flag env_line="" extra_args=""
    data_dir_flag=$(detect_codebase_memory_data_dir_flag "${CODEBASE_MEMORY_BIN}" 2>/dev/null || echo "")
    if [[ "${data_dir_flag}" == env:* ]]; then
        local env_var="${data_dir_flag#env:}"
        env_line="export ${env_var}=\"${state_dir}\""
    elif [[ -n "${data_dir_flag}" ]]; then
        extra_args="${data_dir_flag} \"${state_dir}\""
    fi

    cat >"${launcher}" <<LAUNCHER
#!/usr/bin/env bash
# Auto-generated launcher: ${context_name}
# Repo:    ${repo_path}
# State:   ${state_dir}
set -euo pipefail
${env_line}
# ▶ ADJUST below if the codebase-memory-mcp serve CLI changes.
exec "${CODEBASE_MEMORY_BIN}" ${extra_args} "\$@"
LAUNCHER
    chmod +x "${launcher}"
    ok "Generated launcher: ${launcher}"
}

generate_per_repo_update_script() {
    # Explicit per-repo update script (incremental, with full-reindex fallback).
    local context_name="$1" repo_path="$2" state_dir="$3"
    local update_script="${STACK_BIN}/update-${context_name}"

    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate update script: ${update_script}"
        return
    }

    local index_cmd
    index_cmd=$(detect_codebase_memory_index_cmd "${CODEBASE_MEMORY_BIN}" 2>/dev/null || echo "cli")

    cat >"${update_script}" <<UPDATE
#!/usr/bin/env bash
# Auto-generated update script: ${context_name}
# Repo:  ${repo_path}
# State: ${state_dir}
#
# Usage:
#   update-${context_name}           — incremental update
#   update-${context_name} --full    — force full reindex
set -euo pipefail

CONTEXT_NAME="${context_name}"
REPO_PATH="${repo_path}"
STATE_DIR="${state_dir}"
BIN="${CODEBASE_MEMORY_BIN}"
LOG="${STACK_LOGS}/update-${context_name}.log"

FULL=false
[[ "\${1:-}" == "--full" ]] && FULL=true

REPO_JSON=\$(python3 -c \\
    "import json,sys; print(json.dumps({'repo_path': sys.argv[1]}))" \\
    "\${REPO_PATH}")

if [[ "\${FULL}" == "true" ]]; then
    echo "[update] Full reindex: \${CONTEXT_NAME}"
    # ▶ ADJUST the full-reindex command here if CLI changes.
    "\${BIN}" ${index_cmd} index_repository "\${REPO_JSON}" 2>&1 | tee -a "\${LOG}"
else
    echo "[update] Incremental update: \${CONTEXT_NAME}"
    # Incremental is the same command; codebase-memory-mcp tracks state internally.
    # If the tool gains a dedicated --incremental flag in future, add it here.
    "\${BIN}" ${index_cmd} index_repository "\${REPO_JSON}" 2>&1 | tee -a "\${LOG}"
fi

echo "[update] Done: \${CONTEXT_NAME}"
UPDATE
    chmod +x "${update_script}"
    ok "Generated update script: ${update_script}"
}

# =============================================================================
# GIT HOOK INSTALLATION
# =============================================================================
#
# Installs three hooks per repository: post-commit, post-merge, post-checkout.
# All hooks:
#   - Are non-blocking (background process via &)
#   - Always exit 0 (git operations are never blocked)
#   - Call ~/.local/mcp-stack/bin/update-codebase in background
#
# Existing hooks are respected:
#   - If a hook has our marker, it is left unchanged (idempotent).
#   - If a hook exists without our marker, it is renamed to
#     <hook>.pre-mcp-stack and a new chaining hook is created.

install_one_git_hook() {
    local repo_path="$1" hook_type="$2" context_name="$3"
    local hooks_dir="${repo_path}/.git/hooks"
    local hook_file="${hooks_dir}/${hook_type}"
    local marker="${HOOK_MARKER_PREFIX} ${context_name}"

    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would install ${hook_type} hook in ${repo_path}"
        return
    }

    mkdir -p "${hooks_dir}"

    # Idempotent check.
    if [[ -f "${hook_file}" ]] && grep -qF "${marker}" "${hook_file}"; then
        ok "Hook already installed: ${hook_type} (${context_name})"
        return
    fi

    # Build the hook body snippet.
    # post-checkout receives ($1=prev, $2=new, $3=is_branch_checkout);
    # skip file-level checkouts (is_branch_checkout==0).
    local guard_line=""
    if [[ "${hook_type}" == "post-checkout" ]]; then
        guard_line='[ "$3" = "1" ] || exit 0'
    fi

    local hook_snippet
    hook_snippet=$(cat <<SNIPPET

${marker}
${guard_line}
"${STACK_BIN}/update-codebase" "${context_name}" "${repo_path}" </dev/null >/dev/null 2>&1 &
SNIPPET
    )

    if [[ -f "${hook_file}" ]]; then
        # Preserve existing hook: rename it and create a chaining wrapper.
        local backup="${hook_file}.pre-mcp-stack"
        cp "${hook_file}" "${backup}"
        chmod +x "${backup}"

        cat >"${hook_file}" <<HOOK
#!/usr/bin/env bash
# Chaining hook — calls original then runs mcp-stack update in background.
${marker}

# Run original hook and capture its exit code.
"${backup}" "\$@"
_orig_exit=\$?

# Non-blocking background update (never blocks git).
${guard_line}
"${STACK_BIN}/update-codebase" "${context_name}" "${repo_path}" </dev/null >/dev/null 2>&1 &

exit \${_orig_exit}
HOOK
    else
        # Fresh hook.
        cat >"${hook_file}" <<HOOK
#!/usr/bin/env bash
# Auto-generated by ${SCRIPT_NAME} — ${hook_type}
${marker}

# Non-blocking background update (never blocks git).
${hook_snippet}
exit 0
HOOK
    fi

    chmod +x "${hook_file}"
    ok "Installed git hook: ${hook_type} → ${repo_path}/.git/hooks/"
}

install_git_hooks_for_repo() {
    local repo_path="$1" context_name="$2"
    info "Installing git hooks: ${context_name}"
    install_one_git_hook "${repo_path}" "post-commit"   "${context_name}"
    install_one_git_hook "${repo_path}" "post-merge"    "${context_name}"
    install_one_git_hook "${repo_path}" "post-checkout" "${context_name}"
    # post-rewrite fires after `git commit --amend` and `git rebase`.
    # $1 = "amend" | "rebase"; we update on both without filtering.
    install_one_git_hook "${repo_path}" "post-rewrite"  "${context_name}"
}

# =============================================================================
# GLOBAL UPDATE SCRIPTS
# =============================================================================

generate_update_all_codebases() {
    local all_script="${STACK_BIN}/update-all-codebases"
    info "Generating: ${all_script}"
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate: ${all_script}"
        return
    }

    cat >"${all_script}" <<'ALL'
#!/usr/bin/env bash
# Auto-generated: updates all known codebase-memory contexts.
# Supports incremental (default) and full reindex (--full flag).
# Run after significant changes, or schedule via cron.
set -euo pipefail

FULL_FLAG=""
[[ "${1:-}" == "--full" ]] && FULL_FLAG="--full"

STACK_BIN="$(dirname "$(python3 -c "import os,sys; print(os.path.realpath(sys.argv[1]))" "$0")")"

SCRIPTS=()
while IFS= read -r s; do
    SCRIPTS+=("${s}")
done < <(ls "${STACK_BIN}"/update-codebase-memory-* 2>/dev/null || true)

if [[ ${#SCRIPTS[@]} -eq 0 ]]; then
    echo "No codebase-memory contexts found."
    echo "Run the installer with --repo or --workspace-root to create contexts."
    exit 0
fi

echo "Updating ${#SCRIPTS[@]} context(s)${FULL_FLAG:+ (full reindex)}..."
for script in "${SCRIPTS[@]}"; do
    echo ""
    bash "${script}" ${FULL_FLAG} || echo "[WARN] Failed: ${script}"
done
echo ""
echo "Done."
ALL
    chmod +x "${all_script}"
    ok "Generated: ${all_script}"
}

# =============================================================================
# PROJECT-SCOPE MCP CONFIG HELPERS
# =============================================================================
#
# ensure-project-mcp-config writes (or idempotently updates) the file:
#   <repo>/.claude/settings.json
#
# with three project-scoped entries:
#   codebase-memory-<context>  — the repo's own launcher
#   mcp-memory                 — memory server with a per-repo state file
#   mcp-sqlite                 — sqlite server with a per-repo database
#
# When Claude Code opens a project it merges .claude/settings.json on top of
# the user-scope ~/.claude.json, so these entries shadow the global fallbacks
# for mcp-memory and mcp-sqlite automatically.
#
# .claude/ is in the global gitignore (see setup_global_gitignore), so the
# file is never committed — the paths inside are machine-local by design.
#
# The helper is a standalone script so it can be called safely from:
#   - git hooks (background, after lock is acquired)
#   - the installer (during init_codebase_memory_context)
#   - manually by the user

generate_ensure_project_mcp_config_helper() {
    local helper="${STACK_BIN}/ensure-project-mcp-config"
    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would generate: ${helper}"
        return
    }

    cat >"${helper}" <<'HELPER'
#!/usr/bin/env bash
# ensure-project-mcp-config
# Idempotently writes project-scoped MCP entries into <repo>/.claude/settings.json
#
# Usage: ensure-project-mcp-config <context-name> <repo-path>
# Safe to run multiple times. Never overwrites existing entries.

CONTEXT_NAME="${1:-}"
REPO_PATH="${2:-}"

[[ -z "${CONTEXT_NAME}" || -z "${REPO_PATH}" ]] && exit 0
[[ -d "${REPO_PATH}" ]] || exit 0

STACK_BIN="STACK_BIN_PLACEHOLDER"
STACK_STATE="STACK_STATE_PLACEHOLDER"

CLAUDE_DIR="${REPO_PATH}/.claude"
SETTINGS_FILE="${CLAUDE_DIR}/settings.json"
LAUNCHER="${STACK_BIN}/launch-${CONTEXT_NAME}"
MEMORY_BIN="${STACK_BIN}/mcp-memory"
SQLITE_BIN="${STACK_BIN}/mcp-sqlite"
MEMORY_FILE="${STACK_STATE}/memory/${CONTEXT_NAME}.json"
SQLITE_DB="${STACK_STATE}/sqlite/${CONTEXT_NAME}.db"

# Ensure parent state dirs exist (safe even if already present).
mkdir -p "${STACK_STATE}/memory" "${STACK_STATE}/sqlite" "${CLAUDE_DIR}" 2>/dev/null || true

python3 - \
    "${SETTINGS_FILE}" \
    "${CONTEXT_NAME}" \
    "${LAUNCHER}" \
    "${MEMORY_BIN}" "${MEMORY_FILE}" \
    "${SQLITE_BIN}" "${SQLITE_DB}" <<'PYEOF'
import json, sys, os

settings_file  = sys.argv[1]
context_name   = sys.argv[2]
launcher       = sys.argv[3]
memory_bin     = sys.argv[4]
memory_file    = sys.argv[5]
sqlite_bin     = sys.argv[6]
sqlite_db      = sys.argv[7]

# Load or create config.
if os.path.exists(settings_file):
    try:
        with open(settings_file) as fh:
            config = json.load(fh)
    except (json.JSONDecodeError, OSError):
        config = {}
else:
    config = {}

if "mcpServers" not in config or not isinstance(config.get("mcpServers"), dict):
    config["mcpServers"] = {}

servers = config["mcpServers"]
changed = False

# codebase-memory: project-specific launcher (one per repo).
if context_name not in servers:
    servers[context_name] = {"command": launcher, "args": []}
    changed = True

# mcp-memory: per-repo memory file via MEMORY_FILE_PATH env var.
# This shadows the global mcp-memory entry from ~/.claude.json.
if "mcp-memory" not in servers:
    servers["mcp-memory"] = {
        "command": memory_bin,
        "args": [],
        "env": {"MEMORY_FILE_PATH": memory_file}
    }
    changed = True

# mcp-sqlite: per-repo database file.
# Shadows the global mcp-sqlite entry from ~/.claude.json.
if "mcp-sqlite" not in servers:
    servers["mcp-sqlite"] = {
        "command": sqlite_bin,
        "args": ["--db-path", sqlite_db]
    }
    changed = True

if changed:
    with open(settings_file, "w") as fh:
        json.dump(config, fh, indent=2)
        fh.write("\n")
    print(f"[ensure-project-mcp-config] updated {settings_file}", file=sys.stderr)
else:
    print(f"[ensure-project-mcp-config] already current: {settings_file}", file=sys.stderr)
PYEOF
HELPER

    sed -i '' \
        -e "s|STACK_BIN_PLACEHOLDER|${STACK_BIN}|g" \
        -e "s|STACK_STATE_PLACEHOLDER|${STACK_STATE}|g" \
        "${helper}"

    chmod +x "${helper}"
    ok "Generated: ${helper}"
}

# generate_project_mcp_config: called during context init to immediately write
# the project-scoped config for a newly registered repo.
generate_project_mcp_config() {
    local context_name="$1" repo_path="$2"

    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would write ${repo_path}/.claude/settings.json"
        return
    }

    mkdir -p "${repo_path}/.claude"
    "${STACK_BIN}/ensure-project-mcp-config" "${context_name}" "${repo_path}"
    ok "Project-scope config: ${repo_path}/.claude/settings.json"
}

# =============================================================================
# FULL CONTEXT INITIALIZATION
# =============================================================================

init_codebase_memory_context() {
    local repo_path="$1"

    if ! is_git_repo "${repo_path}"; then
        warn "Skipping non-git path: ${repo_path}"
        return
    fi

    local context_name state_dir
    context_name="$(sanitize_context_name "${repo_path}")"
    state_dir="${CODEBASE_MEMORY_STATE}/${context_name}"

    sep
    info "Initializing context: ${context_name}"
    info "  repo:  ${repo_path}"
    info "  state: ${state_dir}"

    run mkdir -p "${state_dir}"

    generate_codebase_memory_launcher   "${context_name}" "${repo_path}" "${state_dir}"
    generate_per_repo_update_script     "${context_name}" "${repo_path}" "${state_dir}"
    install_git_hooks_for_repo          "${repo_path}" "${context_name}"
    # Write project-scoped .claude/settings.json into the repo.
    # Must run after the launcher is generated (ensure-project-mcp-config
    # references the launcher path).
    generate_project_mcp_config         "${context_name}" "${repo_path}"
    run_codebase_memory_index           "${context_name}" "${repo_path}" "${state_dir}"
}

# =============================================================================
# JSON CONFIG HELPERS
# =============================================================================

merge_mcp_entry() {
    # Idempotently adds one MCP server entry to a JSON config file.
    # Uses Python stdlib json — no jq required.
    local config_file="$1" server_name="$2" entry_json="$3"

    [[ "${DRY_RUN}" == "true" ]] && {
        info "[DRY-RUN] Would write MCP entry '${server_name}' → ${config_file}"
        return
    }

    python3 - "${config_file}" "${server_name}" "${entry_json}" <<'PYEOF'
import json, sys, os

config_file  = sys.argv[1]
server_name  = sys.argv[2]
entry        = json.loads(sys.argv[3])

if os.path.exists(config_file):
    try:
        with open(config_file) as fh:
            config = json.load(fh)
    except (json.JSONDecodeError, OSError):
        config = {}
else:
    os.makedirs(os.path.dirname(os.path.abspath(config_file)), exist_ok=True)
    config = {}

if "mcpServers" not in config or not isinstance(config.get("mcpServers"), dict):
    config["mcpServers"] = {}

if server_name in config["mcpServers"]:
    print(f"  [skip] '{server_name}' already in {config_file}", file=sys.stderr)
    sys.exit(0)

config["mcpServers"][server_name] = entry

with open(config_file, "w") as fh:
    json.dump(config, fh, indent=2)
    fh.write("\n")

print(f"  [added] '{server_name}' → {config_file}", file=sys.stderr)
PYEOF
}

make_mcp_entry() {
    # Builds a JSON MCP server entry from a command and optional args.
    local command="$1"
    shift
    python3 -c "
import json, sys
cmd  = sys.argv[1]
args = sys.argv[2:]
print(json.dumps({'command': cmd, 'args': args}))
" "${command}" "$@"
}

make_mcp_entry_with_env() {
    # Like make_mcp_entry but also includes an env map (for ComfyUI URL etc.)
    local command="$1" env_json="$2"
    shift 2
    python3 -c "
import json, sys
cmd      = sys.argv[1]
env      = json.loads(sys.argv[2])
args     = sys.argv[3:]
print(json.dumps({'command': cmd, 'args': args, 'env': env}))
" "${command}" "${env_json}" "$@"
}

# =============================================================================
# CLAUDE CODE CONFIGURATION
# =============================================================================

register_via_claude_cli() {
    # Tries claude mcp add --scope user (preferred).
    local name="$1" command="$2"
    shift 2
    local args=()
    while [[ $# -gt 0 ]]; do args+=("$1"); shift; done

    command -v claude &>/dev/null || return 1
    claude mcp add --help 2>&1 | grep -q '\-\-scope' || return 1

    if [[ "${DRY_RUN}" == "true" ]]; then
        info "[DRY-RUN] Would run: claude mcp add --scope user ${name} -- ${command} ${args[*]+"${args[*]}"}"
        return 0
    fi

    claude mcp add --scope user "${name}" -- "${command}" \
        "${args[@]+"${args[@]}"}" 2>/dev/null && return 0 || return 1
}

configure_claude_code() {
    sep
    info "Configuring Claude Code MCP servers..."
    local entry

    entry=$(make_mcp_entry "${STACK_BIN}/mcp-filesystem" "${HOME}")
    register_via_claude_cli "mcp-filesystem" "${STACK_BIN}/mcp-filesystem" "${HOME}" \
        || merge_mcp_entry "${CLAUDE_CONFIG}" "mcp-filesystem" "${entry}"

    # mcp-memory: global fallback uses a shared state file.
    # Per-project .claude/settings.json overrides this with a repo-specific file.
    # @modelcontextprotocol/server-memory reads MEMORY_FILE_PATH from env.
    entry=$(make_mcp_entry_with_env "${STACK_BIN}/mcp-memory" \
        "{\"MEMORY_FILE_PATH\":\"${GLOBAL_MEMORY_FILE}\"}")
    register_via_claude_cli "mcp-memory" "${STACK_BIN}/mcp-memory" \
        || merge_mcp_entry "${CLAUDE_CONFIG}" "mcp-memory" "${entry}"

    entry=$(make_mcp_entry "${STACK_BIN}/mcp-sequential-thinking")
    register_via_claude_cli "mcp-sequential-thinking" "${STACK_BIN}/mcp-sequential-thinking" \
        || merge_mcp_entry "${CLAUDE_CONFIG}" "mcp-sequential-thinking" "${entry}"

    # mcp-sqlite: global fallback uses a shared database.
    # Per-project .claude/settings.json overrides this with a repo-specific db.
    entry=$(make_mcp_entry "${STACK_BIN}/mcp-sqlite" "--db-path" "${GLOBAL_SQLITE_DB}")
    register_via_claude_cli "mcp-sqlite" "${STACK_BIN}/mcp-sqlite" "--db-path" "${GLOBAL_SQLITE_DB}" \
        || merge_mcp_entry "${CLAUDE_CONFIG}" "mcp-sqlite" "${entry}"

    if [[ "${SKIP_COMFYUI}" == "false" ]]; then
        entry=$(make_mcp_entry_with_env \
            "${STACK_BIN}/mcp-comfyui" \
            "{\"COMFYUI_URL\":\"http://${COMFYUI_HOST}:${COMFYUI_PORT}\"}")
        register_via_claude_cli "mcp-comfyui" "${STACK_BIN}/mcp-comfyui" \
            || merge_mcp_entry "${CLAUDE_CONFIG}" "mcp-comfyui" "${entry}"

        # comfy_skill: extended skill with workflow routing and 5 workflow families.
        if [[ -f "${STACK_BIN}/mcp-comfyui-skill" ]]; then
            entry=$(make_mcp_entry_with_env \
                "${STACK_BIN}/mcp-comfyui-skill" \
                "{\"COMFYUI_URL\":\"http://${COMFYUI_HOST}:${COMFYUI_PORT}\",\"COMFYUI_OUTPUT_DIR\":\"${COMFYUI_OUTPUTS}\"}")
            register_via_claude_cli "mcp-comfyui-skill" "${STACK_BIN}/mcp-comfyui-skill" \
                || merge_mcp_entry "${CLAUDE_CONFIG}" "mcp-comfyui-skill" "${entry}"
        fi
    fi

    ok "Claude Code MCP configuration complete."
}

# =============================================================================
# WINDSURF CONFIGURATION
# =============================================================================

configure_windsurf() {
    sep
    info "Configuring Windsurf MCP servers..."
    run mkdir -p "$(dirname "${WINDSURF_MCP_CONFIG}")"

    local entry

    entry=$(make_mcp_entry "${STACK_BIN}/mcp-filesystem" "${HOME}")
    merge_mcp_entry "${WINDSURF_MCP_CONFIG}" "mcp-filesystem" "${entry}"

    # Windsurf does not currently support project-scoped MCP config, so global
    # entries always use the shared state files here.
    entry=$(make_mcp_entry_with_env "${STACK_BIN}/mcp-memory" \
        "{\"MEMORY_FILE_PATH\":\"${GLOBAL_MEMORY_FILE}\"}")
    merge_mcp_entry "${WINDSURF_MCP_CONFIG}" "mcp-memory" "${entry}"

    entry=$(make_mcp_entry "${STACK_BIN}/mcp-sequential-thinking")
    merge_mcp_entry "${WINDSURF_MCP_CONFIG}" "mcp-sequential-thinking" "${entry}"

    entry=$(make_mcp_entry "${STACK_BIN}/mcp-sqlite" "--db-path" "${GLOBAL_SQLITE_DB}")
    merge_mcp_entry "${WINDSURF_MCP_CONFIG}" "mcp-sqlite" "${entry}"

    if [[ "${SKIP_COMFYUI}" == "false" ]]; then
        entry=$(make_mcp_entry_with_env \
            "${STACK_BIN}/mcp-comfyui" \
            "{\"COMFYUI_URL\":\"http://${COMFYUI_HOST}:${COMFYUI_PORT}\"}")
        merge_mcp_entry "${WINDSURF_MCP_CONFIG}" "mcp-comfyui" "${entry}"

        if [[ -f "${STACK_BIN}/mcp-comfyui-skill" ]]; then
            entry=$(make_mcp_entry_with_env \
                "${STACK_BIN}/mcp-comfyui-skill" \
                "{\"COMFYUI_URL\":\"http://${COMFYUI_HOST}:${COMFYUI_PORT}\",\"COMFYUI_OUTPUT_DIR\":\"${COMFYUI_OUTPUTS}\"}")
            merge_mcp_entry "${WINDSURF_MCP_CONFIG}" "mcp-comfyui-skill" "${entry}"
        fi
    fi

    ok "Windsurf MCP configuration complete."
}

register_codebase_memory_server() {
    local context_name="$1"
    local launcher="${STACK_BIN}/launch-${context_name}"
    local entry
    entry=$(make_mcp_entry "${launcher}")

    register_via_claude_cli "${context_name}" "${launcher}" \
        || merge_mcp_entry "${CLAUDE_CONFIG}" "${context_name}" "${entry}"

    run mkdir -p "$(dirname "${WINDSURF_MCP_CONFIG}")"
    merge_mcp_entry "${WINDSURF_MCP_CONFIG}" "${context_name}" "${entry}"
}

# =============================================================================
# UPDATE ALL (standalone --reindex mode)
# =============================================================================

update_all_existing() {
    sep
    info "Re-indexing all known codebase-memory contexts..."
    local found=false script

    while IFS= read -r script; do
        [[ -f "${script}" ]] || continue
        info "Running: $(basename "${script}")"
        run bash "${script}" || warn "Failed: ${script}"
        found=true
    done < <(ls "${STACK_BIN}"/update-codebase-memory-* 2>/dev/null || true)

    if [[ "${found}" == "false" ]]; then
        warn "No update scripts found in ${STACK_BIN}."
        warn "Create contexts first with --repo or --workspace-root."
    fi
}

# =============================================================================
# SUMMARY
# =============================================================================

print_summary() {
    local contexts=()
    local s
    while IFS= read -r s; do
        [[ -f "${s}" ]] && contexts+=("$(basename "${s#"${STACK_BIN}/launch-"}")")
    done < <(ls "${STACK_BIN}"/launch-codebase-memory-* 2>/dev/null || true)

    printf '\n'
    printf '══════════════════════════════════════════════════════════\n'
    printf '  MCP Stack — Installation Summary\n'
    printf '══════════════════════════════════════════════════════════\n'
    printf '  Stack root:    %s\n' "${STACK_ROOT}"
    printf '  Bin dir:       %s\n' "${STACK_BIN}"
    printf '  State dir:     %s\n' "${STACK_STATE}"
    printf '  Logs:          %s\n' "${STACK_LOGS}"
    printf '\n'
    printf '  Config targets:\n'
    printf '    Claude Code (global):  %s\n' "${CLAUDE_CONFIG}"
    printf '    Claude Code (project): <repo>/.claude/settings.json\n'
    printf '    Windsurf (global):     %s\n' "${WINDSURF_MCP_CONFIG}"
    printf '\n'
    printf '  Installed MCP servers:\n'
    printf '    ✓ mcp-filesystem          (user-scope)\n'
    printf '    ✓ mcp-memory              (global: %s)\n' "${GLOBAL_MEMORY_FILE}"
    printf '                              (project: state/memory/<context>.json)\n'
    printf '    ✓ mcp-sequential-thinking (user-scope)\n'
    printf '    ✓ mcp-sqlite              (global: %s)\n' "${GLOBAL_SQLITE_DB}"
    printf '                              (project: state/sqlite/<context>.db)\n'

    if [[ "${SKIP_COMFYUI}" == "false" ]]; then
        printf '    ✓ mcp-comfyui       (ComfyUI basic bridge at %s:%s)\n' \
            "${COMFYUI_HOST}" "${COMFYUI_PORT}"
        printf '    ✓ mcp-comfyui-skill (extended: 5 workflows, routing, param extraction)\n'
        printf '\n'
        printf '  ComfyUI:\n'
        printf '    Source:   %s\n' "${COMFYUI_SRC}"
        printf '    Models:   %s\n' "${COMFYUI_MODELS}"
        printf '    Outputs:  %s\n' "${COMFYUI_OUTPUTS}"
        printf '    Start:    %s/comfyui-server\n' "${STACK_BIN}"
        printf '\n'
        printf '  comfy_skill workflows: txt2img img2img inpaint upscale product_render\n'
        printf '  comfy_skill source:    %s/comfy_skill/\n' "${SCRIPT_DIR}"
        printf '  skill:                 %s/generate-image/SKILL.md\n' "${SKILLS_DIR}"
        printf '    Invoke with:         /generate-image\n'
    else
        printf '    ✗ mcp-comfyui       (skipped — Python 3.12+ required)\n'
        printf '    ✗ mcp-comfyui-skill (skipped — Python 3.12+ required)\n'
        printf '      To add: brew install python@3.12 && %s\n' "${SCRIPT_NAME}"
    fi

    if [[ ${#contexts[@]} -gt 0 ]]; then
        printf '\n'
        printf '  Codebase-memory contexts (%d):\n' "${#contexts[@]}"
        local ctx
        for ctx in "${contexts[@]}"; do
            printf '    ✓ %s\n' "${ctx}"
        done
        printf '\n'
        printf '  Update all contexts:\n'
        printf '    %s/update-all-codebases\n' "${STACK_BIN}"
        printf '    %s/update-all-codebases --full  (force full reindex)\n' "${STACK_BIN}"
    else
        printf '\n'
        printf '  No codebase-memory contexts initialized.\n'
        printf '  Add them with:\n'
        printf '    %s --repo /path/to/repo\n' "${SCRIPT_NAME}"
        printf '    %s --workspace-root ~/workspace/go/src\n' "${SCRIPT_NAME}"
    fi

    printf '\n'
    printf '  PlantUML (local diagram rendering):\n'
    if [[ "${PLANTUML_AVAILABLE}" == "true" ]]; then
        if [[ -n "${PLANTUML_CMD}" ]]; then
            printf '    ✓ plantuml binary:    %s\n' "${PLANTUML_CMD}"
        else
            printf '    ✓ plantuml.jar:       %s\n' "${PLANTUML_JAR}"
            printf '      java:               %s\n' "${PLANTUML_JAVA_CMD}"
        fi
        if [[ "${GRAPHVIZ_AVAILABLE}" == "true" ]]; then
            printf '    ✓ graphviz (dot):     %s\n' "$(command -v dot 2>/dev/null || echo 'detected')"
        else
            printf '    ✗ graphviz (dot):     not found (class/component diagrams limited)\n'
            printf '      Install: brew install graphviz\n'
        fi
        printf '    ✓ renderer:           %s/plantuml-render\n' "${STACK_BIN}"
        printf '    ✓ generate-diagram:   %s/generate-diagram\n' "${STACK_BIN}"
        printf '    ✓ diagram outputs:    %s\n' "${DIAGRAMS_OUTPUT}"
        local smoke_png="${DIAGRAMS_OUTPUT}/smoke_test.png"
        [[ -f "${smoke_png}" ]] && printf '    ✓ smoke test:         %s\n' "${smoke_png}"
        printf '    ✓ skill:              %s/diagram-generator/SKILL.md\n' "${SKILLS_DIR}"
        printf '      Invoke with:        /diagram-generator\n'
    else
        printf '    ✗ PlantUML not available.\n'
        printf '      Install: brew install plantuml graphviz\n'
        printf '      Then re-run: %s\n' "${SCRIPT_NAME}"
    fi
    printf '\n'
    printf '  ► Restart Claude Code and Windsurf to load the new MCP servers.\n'
    printf '══════════════════════════════════════════════════════════\n\n'
}

# =============================================================================
# MAIN
# =============================================================================

main() {
    parse_args "$@"

    printf '\n'
    sep
    info "MCP Stack Installer v${SCRIPT_VERSION}"
    info "Stack root: ${STACK_ROOT}"
    [[ "${DRY_RUN}" == "true" ]] && warn "DRY-RUN mode — no changes will be made."
    sep
    printf '\n'

    # Standalone --reindex mode: refresh existing contexts without reinstalling.
    if [[ "${REINDEX}" == "true" ]] \
        && [[ ${#REPOS[@]} -eq 0 ]] \
        && [[ -z "${WORKSPACE_ROOT}" ]]; then
        update_all_existing
        exit 0
    fi

    check_deps
    setup_global_gitignore
    setup_dirs

    install_node_mcps
    install_sqlite_mcp
    install_codebase_memory
    install_comfyui
    install_comfyui_mcp_bridge
    install_comfy_skill
    select_and_download_checkpoint
    install_graphviz
    install_plantuml

    generate_all_wrappers
    generate_update_codebase_helper
    generate_ensure_project_mcp_config_helper
    generate_update_all_codebases

    configure_claude_code
    configure_windsurf
    install_diagram_skill
    install_generate_image_skill
    smoke_test_plantuml

    # Collect repos: explicit --repo flags + workspace root discovery.
    local all_repos=()
    local r
    for r in "${REPOS[@]+"${REPOS[@]}"}"; do
        all_repos+=("${r}")
    done

    if [[ -n "${WORKSPACE_ROOT}" ]]; then
        while IFS= read -r repo; do
            [[ -n "${repo}" ]] && all_repos+=("${repo}")
        done < <(discover_repos "${WORKSPACE_ROOT}")
    fi

    if [[ ${#all_repos[@]} -gt 0 ]]; then
        sep
        info "Initializing ${#all_repos[@]} codebase-memory context(s)..."
        local repo ctx_name
        for repo in "${all_repos[@]}"; do
            init_codebase_memory_context "${repo}"
            if [[ "${DRY_RUN}" == "false" ]]; then
                ctx_name="$(sanitize_context_name "${repo}")"
                register_codebase_memory_server "${ctx_name}"
            fi
        done
    else
        sep
        info "No repos specified — stack installed without codebase-memory contexts."
        info "Add them later: ${SCRIPT_NAME} --repo /path/to/repo"
    fi

    # If --reindex was combined with --repo/--workspace-root, also update now.
    if [[ "${REINDEX}" == "true" ]] && [[ ${#all_repos[@]} -gt 0 ]]; then
        local repo ctx_name state_dir
        for repo in "${all_repos[@]}"; do
            ctx_name="$(sanitize_context_name "${repo}")"
            state_dir="${CODEBASE_MEMORY_STATE}/${ctx_name}"
            run_codebase_memory_index "${ctx_name}" "${repo}" "${state_dir}"
        done
    fi

    print_summary
}

main "$@"
