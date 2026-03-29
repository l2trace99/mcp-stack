"""
Configuration for comfy_skill.

All values are overridable via environment variables so the installation
is not tied to a specific machine path or ComfyUI endpoint.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path


def _env(key: str, default: str) -> str:
    return os.environ.get(key, default)


# Default output directory: the mcp-stack ComfyUI outputs folder.
# Falls back to ~/Pictures/comfyui if the stack directory doesn't exist.
_DEFAULT_OUTPUT = str(
    Path.home() / ".local" / "mcp-stack" / "state" / "comfyui" / "outputs"
)

# Default ComfyUI source, used to locate the default output dir when ComfyUI
# is running with its own --output-directory flag.
_DEFAULT_COMFYUI_OUTPUT = _env(
    "COMFYUI_OUTPUT_DIR",
    _DEFAULT_OUTPUT,
)


@dataclass
class ComfySkillConfig:
    # ComfyUI HTTP endpoint.  May be overridden by COMFYUI_URL env var.
    comfyui_url: str = field(
        default_factory=lambda: _env("COMFYUI_URL", "http://127.0.0.1:8188")
    )

    # Default model checkpoint filename (as it appears in ComfyUI's model list).
    default_checkpoint: str = field(
        default_factory=lambda: _env(
            "COMFYUI_CHECKPOINT", "v1-5-pruned-emaonly.safetensors"
        )
    )

    # Generation defaults.
    default_width: int = 1024
    default_height: int = 1024
    default_steps: int = 30
    default_cfg: float = 7.0
    default_sampler: str = field(
        default_factory=lambda: _env("COMFYUI_SAMPLER", "euler_ancestral")
    )
    default_scheduler: str = field(
        default_factory=lambda: _env("COMFYUI_SCHEDULER", "karras")
    )
    default_workflow: str = "txt2img"
    default_output_prefix: str = "comfyui_gen"

    # Directory where ComfyUI writes its SaveImage output files.
    # This is passed to comfyui-server as --output-directory.
    comfyui_output_dir: str = field(default_factory=lambda: _DEFAULT_COMFYUI_OUTPUT)

    # Timeout (seconds) waiting for a prompt to complete.
    execution_timeout: int = field(
        default_factory=lambda: int(_env("COMFYUI_TIMEOUT", "300"))
    )

    # Default negative prompt used when the caller supplies none.
    default_negative_prompt: str = (
        "blurry, low quality, distorted, malformed, watermark, "
        "text artifacts, bad composition, out of frame, cropped"
    )

    def output_path(self, filename: str, subfolder: str = "") -> str:
        """Resolve the full local path for a ComfyUI output file."""
        base = Path(self.comfyui_output_dir)
        if subfolder:
            base = base / subfolder
        return str(base / filename)


# Module-level singleton — callers import this.
CONFIG = ComfySkillConfig()
