"""
Workflow router for comfy_skill.

Selects the appropriate ComfyUI workflow family from the request context.

Priority order:
  1. Explicit ``workflow`` parameter — always wins.
  2. "upscale / hires / highres / refine" keywords in prompt → upscale
  3. "product / render / mockup / studio / catalog / front panel" → product_render
  4. input_image + mask_image supplied → inpaint
  5. input_image supplied (no mask) → img2img
  6. Default → txt2img
"""

from __future__ import annotations

import re
from typing import Any

WORKFLOW_NAMES = frozenset(
    ["txt2img", "img2img", "inpaint", "upscale", "product_render"]
)

_UPSCALE_RE = re.compile(
    r"\b(upscale|hires|high[_\-]?res|highres|refine|upres)\b", re.IGNORECASE
)

_PRODUCT_RE = re.compile(
    r"\b(product|render|mockup|studio|catalog|front\s+panel|panel\s+render|rack\s+unit)\b",
    re.IGNORECASE,
)


def select_workflow(params: dict[str, Any]) -> str:
    """
    Return the workflow name to use for *params*.

    Args:
        params: merged parameter dict (may include 'workflow', 'positive_prompt',
                'input_image', 'mask_image').

    Returns:
        One of: 'txt2img', 'img2img', 'inpaint', 'upscale', 'product_render'.

    Raises:
        ValueError: if an explicit workflow name is not recognised.
    """
    # 1. Explicit override.
    explicit = params.get("workflow", "").strip().lower()
    if explicit:
        if explicit not in WORKFLOW_NAMES:
            raise ValueError(
                f"Unknown workflow '{explicit}'. "
                f"Valid options: {', '.join(sorted(WORKFLOW_NAMES))}"
            )
        return explicit

    prompt = params.get("positive_prompt", "")

    # 2. Upscale keywords.
    if _UPSCALE_RE.search(prompt):
        return "upscale"

    # 3. Product / render keywords.
    if _PRODUCT_RE.search(prompt):
        return "product_render"

    # 4. Inpaint: both image and mask provided.
    if params.get("input_image") and params.get("mask_image"):
        return "inpaint"

    # 5. img2img: image provided, no mask.
    if params.get("input_image"):
        return "img2img"

    # 6. Default.
    return "txt2img"
