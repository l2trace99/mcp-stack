"""
Natural-language parameter extractor for comfy_skill.

Parses a free-text prompt and extracts generation parameters.
Everything not matched by a specific pattern becomes part of the
positive prompt text.

No external NLP libraries required — pure regex.
"""

from __future__ import annotations

import re
from typing import Any

# ---------------------------------------------------------------------------
# Compiled patterns (order matters inside _STRIP_PATTERNS)
# ---------------------------------------------------------------------------

# Resolution: "1536x1024", "512 x 768", "1024×1024"
_RE_RESOLUTION = re.compile(
    r"\b(\d{3,4})\s*[x×]\s*(\d{3,4})\b", re.IGNORECASE
)

# Seed: "seed 12345", "seed=12345", "--seed 12345"
_RE_SEED = re.compile(
    r"(?:--)?seed[=:\s]+(\d+)\b", re.IGNORECASE
)

# Steps: "30 steps", "steps=30", "--steps 30"
_RE_STEPS = re.compile(
    r"(?:--)?steps?[=:\s]+(\d+)\b|(\d+)\s+steps?\b", re.IGNORECASE
)

# CFG / guidance scale: "cfg 7", "cfg=7.5", "guidance 7.5"
_RE_CFG = re.compile(
    r"(?:--)?(?:cfg|guidance(?:_scale)?)[=:\s]+([\d.]+)\b", re.IGNORECASE
)

# Denoise / denoising strength: "denoise 0.45", "denoise=0.45", "denoising 0.6"
_RE_DENOISE = re.compile(
    r"(?:--)?denois(?:e|ing(?:_strength)?)[=:\s]+([\d.]+)\b", re.IGNORECASE
)

# Sampler: "sampler euler_ancestral", "use euler", "--sampler dpm++"
_RE_SAMPLER = re.compile(
    r"(?:--)?sampler[=:\s]+([\w+]+)\b", re.IGNORECASE
)

# Scheduler: "scheduler karras", "--scheduler normal"
_RE_SCHEDULER = re.compile(
    r"(?:--)?scheduler[=:\s]+(\w+)\b", re.IGNORECASE
)

# Checkpoint/model: "use SDXL", "model=v1-5-...", "checkpoint dreamshaper"
_RE_CHECKPOINT = re.compile(
    r"(?:use\s+|(?:--)?(?:model|checkpoint)[=:\s]+)([\w.\-]+(?:\.safetensors|\.ckpt|\.pt)?)\b",
    re.IGNORECASE,
)

# Output prefix: "output_prefix my_render", "prefix=my_render"
_RE_OUTPUT_PREFIX = re.compile(
    r"(?:--)?(?:output_prefix|prefix)[=:\s]+([\w.\-]+)\b", re.IGNORECASE
)

# All patterns that consume text from the prompt (in extraction order).
# Each entry: (compiled_regex, handler_name)
_EXTRACTORS: list[tuple[re.Pattern, str]] = [
    (_RE_RESOLUTION, "resolution"),
    (_RE_SEED, "seed"),
    (_RE_STEPS, "steps"),
    (_RE_CFG, "cfg"),
    (_RE_DENOISE, "denoise"),
    (_RE_SAMPLER, "sampler"),
    (_RE_SCHEDULER, "scheduler"),
    (_RE_CHECKPOINT, "checkpoint"),
    (_RE_OUTPUT_PREFIX, "output_prefix"),
]


def _extract(text: str) -> tuple[dict[str, Any], str]:
    """
    Extract all recognised parameters from *text*.

    Returns:
        params: extracted parameter dict (may be partial)
        remainder: text with matched segments removed (becomes positive prompt)
    """
    params: dict[str, Any] = {}
    remainder = text

    for pattern, name in _EXTRACTORS:
        m = pattern.search(remainder)
        if m is None:
            continue

        if name == "resolution":
            params["width"] = int(m.group(1))
            params["height"] = int(m.group(2))
        elif name == "seed":
            params["seed"] = int(m.group(1))
        elif name == "steps":
            # Two capture groups — one is always None
            val = m.group(1) or m.group(2)
            params["steps"] = int(val)
        elif name == "cfg":
            params["cfg"] = float(m.group(1))
        elif name == "denoise":
            params["denoise"] = float(m.group(1))
        elif name == "sampler":
            params["sampler"] = m.group(1)
        elif name == "scheduler":
            params["scheduler"] = m.group(1)
        elif name == "checkpoint":
            params["checkpoint"] = m.group(1)
        elif name == "output_prefix":
            params["output_prefix"] = m.group(1)

        # Remove matched text from remainder to avoid it polluting the prompt.
        remainder = remainder[: m.start()] + remainder[m.end() :]

    # Collapse multiple spaces / commas left behind by removals.
    remainder = re.sub(r"[,\s]+", " ", remainder).strip().strip(",").strip()

    return params, remainder


def parse_request(
    user_text: str,
    *,
    explicit_params: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """
    Parse a natural-language generation request into a parameter dict.

    Args:
        user_text:       The raw user prompt or instruction string.
        explicit_params: Already-structured parameters from the MCP tool call
                         (these take precedence over anything extracted from text).

    Returns:
        Merged dict with all recognised fields populated.  Missing optional
        fields are absent (callers fill in defaults from config).
    """
    explicit_params = explicit_params or {}

    extracted, positive_prompt = _extract(user_text)

    # explicit_params win over extracted values.
    merged: dict[str, Any] = {**extracted, **explicit_params}

    # Positive prompt: use explicit value if provided, otherwise the remainder.
    if "positive_prompt" not in merged and positive_prompt:
        merged["positive_prompt"] = positive_prompt

    return merged
