"""
comfy_skill MCP server entry point.

Exposes three MCP tools:
  generate_image  — full workflow routing, parameter extraction, local file output
  list_workflows  — describe available workflow families
  list_models     — query ComfyUI for available checkpoints

Run with:
    python -m comfy_skill.server
or via the mcp-comfyui-skill wrapper script.
"""

from __future__ import annotations

import asyncio
import base64
import logging
import os
import random
from typing import Any

import aiohttp
from mcp.server import Server
from mcp.server.stdio import stdio_server
from mcp.types import (
    CallToolResult,
    EmbeddedResource,
    ImageContent,
    TextContent,
    Tool,
)

from .config import CONFIG, ComfySkillConfig
from .executor import run_generation
from .parser import parse_request
from .router import WORKFLOW_NAMES, select_workflow

logging.basicConfig(level=logging.WARNING)
log = logging.getLogger("comfy_skill.server")

# ---------------------------------------------------------------------------
# Workflow metadata (used by list_workflows)
# ---------------------------------------------------------------------------

WORKFLOW_DESCRIPTIONS: dict[str, str] = {
    "txt2img": (
        "Text-to-image generation. Default when no input image is supplied. "
        "Supports checkpoint, resolution, seed, steps, CFG, sampler, scheduler."
    ),
    "img2img": (
        "Image-to-image transformation. Requires an input_image path. "
        "Use denoise to control how much the original is preserved (0=unchanged, 1=fully regenerated). "
        "Default denoise: 0.6."
    ),
    "inpaint": (
        "Inpainting: fill or replace a masked region. "
        "Requires input_image and mask_image paths. "
        "White areas in the mask are regenerated. Default denoise: 0.5."
    ),
    "upscale": (
        "Hires-fix / upscale. Loads an image, scales it (default 2×), then runs "
        "a second-pass KSampler at low denoise (0.4) to add detail without "
        "distorting the composition. Requires input_image."
    ),
    "product_render": (
        "Optimised preset for product photography, UI mockups, hardware renders, "
        "and front-panel illustrations. Tuned defaults: centered composition, "
        "studio lighting, clean background, high detail. 1024×1024 by default."
    ),
}

# ---------------------------------------------------------------------------
# Per-workflow denoise defaults
# ---------------------------------------------------------------------------

WORKFLOW_DENOISE_DEFAULTS: dict[str, float] = {
    "txt2img": 1.0,
    "img2img": 0.6,
    "inpaint": 0.5,
    "upscale": 0.4,
    "product_render": 1.0,
}

# ---------------------------------------------------------------------------
# Parameter merging helpers
# ---------------------------------------------------------------------------


def _require_input_image(workflow: str, params: dict[str, Any]) -> None:
    """Raise ValueError with a helpful message if input_image is missing."""
    if not params.get("input_image"):
        raise ValueError(
            f"Workflow '{workflow}' requires an 'input_image' parameter "
            "(local path to the source image)."
        )


def _require_mask_image(params: dict[str, Any]) -> None:
    if not params.get("mask_image"):
        raise ValueError(
            "Workflow 'inpaint' requires a 'mask_image' parameter "
            "(local path to the mask PNG — white = area to regenerate)."
        )


def _merge_params(
    config: ComfySkillConfig,
    workflow_name: str,
    raw: dict[str, Any],
) -> dict[str, Any]:
    """
    Apply per-workflow defaults on top of config defaults, then overlay raw.
    """
    denoise_default = WORKFLOW_DENOISE_DEFAULTS.get(workflow_name, 1.0)

    # Build layered defaults.
    merged: dict[str, Any] = {
        "checkpoint": config.default_checkpoint,
        "positive_prompt": "",
        "negative_prompt": config.default_negative_prompt,
        "width": config.default_width,
        "height": config.default_height,
        "seed": random.randint(0, 2**32 - 1),
        "steps": config.default_steps,
        "cfg": config.default_cfg,
        "sampler": config.default_sampler,
        "scheduler": config.default_scheduler,
        "denoise": denoise_default,
        "output_prefix": config.default_output_prefix,
    }

    # product_render: prepend style tokens to positive prompt.
    if workflow_name == "product_render" and raw.get("positive_prompt"):
        raw = {
            **raw,
            "positive_prompt": (
                "product photography, studio lighting, centered composition, "
                "clean background, high detail, "
                + raw["positive_prompt"]
            ),
        }

    # Overlay caller values.
    for key, val in raw.items():
        if val is not None:
            merged[key] = val

    return merged


# ---------------------------------------------------------------------------
# Model listing
# ---------------------------------------------------------------------------


async def _list_checkpoints(config: ComfySkillConfig) -> list[str]:
    """Query ComfyUI for available checkpoint filenames."""
    url = f"{config.comfyui_url}/object_info/CheckpointLoaderSimple"
    try:
        async with aiohttp.ClientSession() as session:
            async with session.get(
                url, timeout=aiohttp.ClientTimeout(total=5)
            ) as resp:
                if resp.status != 200:
                    return []
                data = await resp.json()
                ckpt_info = (
                    data.get("CheckpointLoaderSimple", {})
                    .get("input", {})
                    .get("required", {})
                    .get("ckpt_name", [[], {}])
                )
                names = ckpt_info[0] if ckpt_info else []
                return sorted(names)
    except Exception as exc:
        log.warning("Could not list checkpoints: %s", exc)
        return []


# ---------------------------------------------------------------------------
# MCP server setup
# ---------------------------------------------------------------------------


def _build_server(config: ComfySkillConfig) -> Server:
    app = Server("comfy-skill")

    # ── Tool definitions ──────────────────────────────────────────────────

    @app.list_tools()
    async def list_tools() -> list[Tool]:
        return [
            Tool(
                name="generate_image",
                description=(
                    "Generate an image with ComfyUI. "
                    "Automatically selects the best workflow (txt2img, img2img, inpaint, "
                    "upscale, product_render) based on the request. "
                    "All parameters are optional except 'prompt'."
                ),
                inputSchema={
                    "type": "object",
                    "properties": {
                        "prompt": {
                            "type": "string",
                            "description": (
                                "Natural-language description of what to generate. "
                                "May include inline parameter hints such as "
                                "'1536x1024', 'seed 12345', 'steps=40', 'denoise 0.45', "
                                "'use euler_ancestral', 'cfg=7.5'."
                            ),
                        },
                        "workflow": {
                            "type": "string",
                            "enum": sorted(WORKFLOW_NAMES),
                            "description": (
                                "Override automatic workflow selection. "
                                "Options: txt2img, img2img, inpaint, upscale, product_render."
                            ),
                        },
                        "model": {
                            "type": "string",
                            "description": (
                                "Checkpoint filename as it appears in ComfyUI "
                                "(e.g. 'v1-5-pruned-emaonly.safetensors', 'sd_xl_base_1.0.safetensors'). "
                                "Use list_models to see what is installed."
                            ),
                        },
                        "negative_prompt": {
                            "type": "string",
                            "description": "What to avoid in the image. A strong default is applied if omitted.",
                        },
                        "width": {"type": "integer", "description": "Image width in pixels.", "default": 1024},
                        "height": {"type": "integer", "description": "Image height in pixels.", "default": 1024},
                        "seed": {"type": "integer", "description": "Generation seed. Random if omitted."},
                        "steps": {"type": "integer", "description": "KSampler steps.", "default": 30},
                        "cfg": {"type": "number", "description": "CFG guidance scale.", "default": 7.0},
                        "sampler": {"type": "string", "description": "KSampler sampler name.", "default": "euler_ancestral"},
                        "scheduler": {"type": "string", "description": "KSampler scheduler.", "default": "karras"},
                        "denoise": {
                            "type": "number",
                            "description": (
                                "Denoising strength (0.0–1.0). "
                                "Default varies by workflow: txt2img=1.0, img2img=0.6, inpaint=0.5, upscale=0.4."
                            ),
                        },
                        "input_image": {
                            "type": "string",
                            "description": "Absolute local path to source image (required for img2img, inpaint, upscale).",
                        },
                        "mask_image": {
                            "type": "string",
                            "description": "Absolute local path to mask image (required for inpaint). White = regenerate.",
                        },
                        "output_prefix": {
                            "type": "string",
                            "description": "Filename prefix for the saved image.",
                            "default": "comfyui_gen",
                        },
                    },
                    "required": ["prompt"],
                },
            ),
            Tool(
                name="list_workflows",
                description="List available ComfyUI workflow families with descriptions and routing rules.",
                inputSchema={"type": "object", "properties": {}},
            ),
            Tool(
                name="list_models",
                description="Query the running ComfyUI instance for available checkpoint model files.",
                inputSchema={"type": "object", "properties": {}},
            ),
        ]

    # ── Tool handlers ─────────────────────────────────────────────────────

    @app.call_tool()
    async def call_tool(
        name: str,
        arguments: dict[str, Any],
    ) -> list[TextContent | ImageContent | EmbeddedResource]:

        # ── list_workflows ────────────────────────────────────────────────
        if name == "list_workflows":
            lines = ["# Available ComfyUI Workflows\n"]
            lines.append("**Routing rules** (applied when 'workflow' is not specified):\n")
            lines.append("1. Upscale / hires / highres / refine keywords → `upscale`")
            lines.append("2. Product / render / mockup / studio / catalog / front panel → `product_render`")
            lines.append("3. input_image + mask_image → `inpaint`")
            lines.append("4. input_image (no mask) → `img2img`")
            lines.append("5. Default → `txt2img`\n")
            for wf, desc in WORKFLOW_DESCRIPTIONS.items():
                lines.append(f"## `{wf}`\n{desc}\n")
            return [TextContent(type="text", text="\n".join(lines))]

        # ── list_models ───────────────────────────────────────────────────
        if name == "list_models":
            checkpoints = await _list_checkpoints(config)
            if not checkpoints:
                return [
                    TextContent(
                        type="text",
                        text=(
                            "Could not retrieve model list from ComfyUI "
                            f"at {config.comfyui_url}.\n"
                            "Make sure ComfyUI is running, then retry."
                        ),
                    )
                ]
            lines = [f"# Available Checkpoints ({len(checkpoints)})\n"]
            for ckpt in checkpoints:
                lines.append(f"- `{ckpt}`")
            lines.append(
                f"\nDefault checkpoint: `{config.default_checkpoint}`\n"
                "Override with COMFYUI_CHECKPOINT env var or pass 'model' to generate_image."
            )
            return [TextContent(type="text", text="\n".join(lines))]

        # ── generate_image ────────────────────────────────────────────────
        if name == "generate_image":
            user_prompt = arguments.get("prompt", "")

            # Map MCP tool argument names to internal names.
            explicit: dict[str, Any] = {}
            _arg_map = {
                "model": "checkpoint",
                "negative_prompt": "negative_prompt",
                "width": "width",
                "height": "height",
                "seed": "seed",
                "steps": "steps",
                "cfg": "cfg",
                "sampler": "sampler",
                "scheduler": "scheduler",
                "denoise": "denoise",
                "input_image": "input_image",
                "mask_image": "mask_image",
                "output_prefix": "output_prefix",
                "workflow": "workflow",
            }
            for arg_key, param_key in _arg_map.items():
                val = arguments.get(arg_key)
                if val is not None:
                    explicit[param_key] = val

            # Extract remaining params from natural language.
            parsed = parse_request(user_prompt, explicit_params=explicit)

            # Ensure positive_prompt is set.
            if not parsed.get("positive_prompt") and user_prompt:
                parsed["positive_prompt"] = user_prompt

            # Select workflow.
            try:
                workflow_name = select_workflow(parsed)
            except ValueError as exc:
                return [TextContent(type="text", text=f"Error: {exc}")]

            # Validate required inputs.
            try:
                if workflow_name in ("img2img", "upscale"):
                    _require_input_image(workflow_name, parsed)
                if workflow_name == "inpaint":
                    _require_input_image(workflow_name, parsed)
                    _require_mask_image(parsed)
            except ValueError as exc:
                return [TextContent(type="text", text=f"Error: {exc}")]

            # Apply per-workflow defaults.
            final_params = _merge_params(config, workflow_name, parsed)

            # Run generation.
            try:
                result = await run_generation(
                    config,
                    workflow_name=workflow_name,
                    params=final_params,
                )
            except (RuntimeError, TimeoutError, FileNotFoundError) as exc:
                return [
                    TextContent(type="text", text=f"Generation failed: {exc}")
                ]

            # Build response.
            image_bytes: bytes = result["image_bytes"]
            b64 = base64.b64encode(image_bytes).decode("utf-8")

            summary = (
                f"**Generated image**\n"
                f"- Workflow:  `{result['workflow']}`\n"
                f"- Model:     `{result['model']}`\n"
                f"- Seed:      `{result['seed']}`\n"
                f"- Steps:     `{result['steps']}`\n"
                f"- CFG:       `{result['cfg']}`\n"
                f"- Output:    `{result['output_path']}`\n"
            )

            return [
                TextContent(type="text", text=summary),
                ImageContent(
                    type="image",
                    data=b64,
                    mimeType="image/png",
                ),
            ]

        raise ValueError(f"Unknown tool: {name}")

    return app


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------


async def _main() -> None:
    config = CONFIG
    app = _build_server(config)
    async with stdio_server() as (read_stream, write_stream):
        await app.run(
            read_stream,
            write_stream,
            app.create_initialization_options(),
        )


def main() -> None:
    asyncio.run(_main())


if __name__ == "__main__":
    main()
