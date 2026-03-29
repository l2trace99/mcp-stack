"""
ComfyUI API executor for comfy_skill.

Handles:
  - Loading workflow JSON templates
  - Injecting parameters via the node map
  - Uploading input images
  - Queueing prompts
  - Waiting for completion (WebSocket with polling fallback)
  - Retrieving output image paths and bytes
"""

from __future__ import annotations

import asyncio
import copy
import json
import logging
import os
import uuid
from pathlib import Path
from typing import Any

import aiohttp
import websockets
import websockets.exceptions

from .config import ComfySkillConfig
from ._maps import NODE_MAPS

log = logging.getLogger("comfy_skill.executor")

# Directory that contains the workflow JSON templates.
_WORKFLOWS_DIR = Path(__file__).parent / "workflows"

# ---------------------------------------------------------------------------
# Workflow loading
# ---------------------------------------------------------------------------


def load_workflow(name: str) -> dict[str, Any]:
    """
    Load a workflow JSON template by name.

    Args:
        name: workflow name without extension (e.g. "txt2img").

    Returns:
        Parsed workflow dict.

    Raises:
        FileNotFoundError: if the template file does not exist.
        ValueError:        if the name is not in the known workflow set.
    """
    from .router import WORKFLOW_NAMES

    if name not in WORKFLOW_NAMES:
        raise ValueError(
            f"Unknown workflow '{name}'. "
            f"Valid: {', '.join(sorted(WORKFLOW_NAMES))}"
        )

    path = _WORKFLOWS_DIR / f"{name}.json"
    if not path.exists():
        raise FileNotFoundError(
            f"Workflow template not found: {path}\n"
            f"Expected a file at {path}"
        )

    with path.open() as fh:
        return json.load(fh)


# ---------------------------------------------------------------------------
# Parameter injection
# ---------------------------------------------------------------------------


def inject_params(
    workflow: dict[str, Any],
    workflow_name: str,
    params: dict[str, Any],
) -> dict[str, Any]:
    """
    Deep-copy *workflow* and set values according to the node map for
    *workflow_name* and the provided *params*.

    Unknown or absent params are silently skipped so callers can pass the full
    merged params dict without filtering.

    Returns:
        New workflow dict with parameters injected.
    """
    wf = copy.deepcopy(workflow)
    node_map = NODE_MAPS.get(workflow_name, {})

    for param_name, path in node_map.items():
        if param_name not in params:
            continue

        node_id = path[0]
        keys = path[1:]
        value = params[param_name]

        if node_id not in wf:
            log.warning(
                "Node '%s' not found in workflow '%s' (param '%s') — skipping.",
                node_id,
                workflow_name,
                param_name,
            )
            continue

        # Navigate to the parent container and set the leaf key.
        target = wf[node_id]
        for key in keys[:-1]:
            target = target[key]
        target[keys[-1]] = value

    return wf


# ---------------------------------------------------------------------------
# Image upload
# ---------------------------------------------------------------------------


async def upload_image(config: ComfySkillConfig, local_path: str) -> str:
    """
    Upload a local image file to ComfyUI's input folder.

    Args:
        config:     skill config (provides comfyui_url).
        local_path: absolute path to a local image file.

    Returns:
        Server-side filename to use in LoadImage nodes.

    Raises:
        FileNotFoundError: if *local_path* does not exist.
        RuntimeError:      if the upload fails.
    """
    p = Path(local_path)
    if not p.exists():
        raise FileNotFoundError(f"Input image not found: {local_path}")

    url = f"{config.comfyui_url}/upload/image"
    form = aiohttp.FormData()
    form.add_field(
        "image",
        open(local_path, "rb"),
        filename=p.name,
        content_type="image/png",
    )

    async with aiohttp.ClientSession() as session:
        async with session.post(url, data=form) as resp:
            if resp.status != 200:
                text = await resp.text()
                raise RuntimeError(
                    f"Failed to upload '{p.name}' to ComfyUI: "
                    f"HTTP {resp.status} — {text}"
                )
            data = await resp.json()
            name = data.get("name", p.name)
            log.debug("Uploaded '%s' → ComfyUI input name '%s'", local_path, name)
            return name


# ---------------------------------------------------------------------------
# Prompt queueing
# ---------------------------------------------------------------------------


async def queue_prompt(
    config: ComfySkillConfig,
    workflow: dict[str, Any],
    client_id: str,
) -> str:
    """
    Submit a workflow to ComfyUI's prompt queue.

    Returns:
        The prompt_id assigned by ComfyUI.

    Raises:
        RuntimeError: on HTTP error or if ComfyUI reports a workflow error.
    """
    url = f"{config.comfyui_url}/prompt"
    payload = {"prompt": workflow, "client_id": client_id}

    async with aiohttp.ClientSession() as session:
        async with session.post(url, json=payload) as resp:
            if resp.status != 200:
                text = await resp.text()
                raise RuntimeError(
                    f"ComfyUI rejected the prompt: HTTP {resp.status} — {text}"
                )
            data = await resp.json()

            if "error" in data:
                detail = data["error"]
                node_errors = data.get("node_errors", {})
                if node_errors:
                    detail += f"; node errors: {node_errors}"
                raise RuntimeError(f"ComfyUI workflow error: {detail}")

            prompt_id = data.get("prompt_id")
            if not prompt_id:
                raise RuntimeError(
                    f"ComfyUI did not return a prompt_id. Response: {data}"
                )
            log.debug("Queued prompt id=%s", prompt_id)
            return prompt_id


# ---------------------------------------------------------------------------
# Completion waiting
# ---------------------------------------------------------------------------


async def _wait_via_websocket(
    config: ComfySkillConfig,
    prompt_id: str,
    client_id: str,
    timeout: int,
) -> None:
    """Wait for prompt completion using the ComfyUI WebSocket."""
    ws_url = (
        config.comfyui_url
        .replace("https://", "wss://")
        .replace("http://", "ws://")
    )
    uri = f"{ws_url}/ws?clientId={client_id}"
    deadline = asyncio.get_event_loop().time() + timeout

    async with websockets.connect(uri) as ws:
        while True:
            remaining = deadline - asyncio.get_event_loop().time()
            if remaining <= 0:
                raise TimeoutError(
                    f"Prompt {prompt_id} timed out after {timeout}s."
                )
            try:
                raw = await asyncio.wait_for(ws.recv(), timeout=min(remaining, 10.0))
            except asyncio.TimeoutError:
                continue

            if not isinstance(raw, str):
                continue

            try:
                msg = json.loads(raw)
            except json.JSONDecodeError:
                continue

            msg_type = msg.get("type", "")
            msg_data = msg.get("data", {})

            if msg_type == "execution_error" and msg_data.get("prompt_id") == prompt_id:
                exc = msg_data.get("exception_message", "unknown execution error")
                raise RuntimeError(f"ComfyUI execution error: {exc}")

            if (
                msg_type == "executing"
                and msg_data.get("prompt_id") == prompt_id
                and msg_data.get("node") is None
            ):
                log.debug("Prompt %s complete (WebSocket signal).", prompt_id)
                return


async def _wait_via_polling(
    config: ComfySkillConfig,
    prompt_id: str,
    timeout: int,
) -> None:
    """Fallback: poll GET /history/{prompt_id} until the prompt appears."""
    url = f"{config.comfyui_url}/history/{prompt_id}"
    deadline = asyncio.get_event_loop().time() + timeout

    async with aiohttp.ClientSession() as session:
        while asyncio.get_event_loop().time() < deadline:
            try:
                async with session.get(url) as resp:
                    if resp.status == 200:
                        data = await resp.json()
                        if prompt_id in data:
                            log.debug("Prompt %s complete (polling).", prompt_id)
                            return
            except aiohttp.ClientError:
                pass
            await asyncio.sleep(2.0)

    raise TimeoutError(f"Prompt {prompt_id} timed out after {timeout}s.")


async def wait_for_completion(
    config: ComfySkillConfig,
    prompt_id: str,
    client_id: str,
) -> None:
    """
    Wait for a ComfyUI prompt to complete.

    Tries WebSocket first; falls back to polling on connection failure.
    """
    try:
        await _wait_via_websocket(
            config, prompt_id, client_id, config.execution_timeout
        )
    except (
        OSError,
        websockets.exceptions.WebSocketException,
        websockets.exceptions.InvalidURI,
    ) as exc:
        log.warning(
            "WebSocket unavailable (%s); falling back to HTTP polling.", exc
        )
        await _wait_via_polling(config, prompt_id, config.execution_timeout)


# ---------------------------------------------------------------------------
# Output retrieval
# ---------------------------------------------------------------------------


async def get_output_info(
    config: ComfySkillConfig,
    prompt_id: str,
) -> list[dict[str, str]]:
    """
    Return the list of output image descriptors from the ComfyUI history API.

    Each descriptor has keys: filename, subfolder, type.
    """
    url = f"{config.comfyui_url}/history/{prompt_id}"
    async with aiohttp.ClientSession() as session:
        async with session.get(url) as resp:
            if resp.status != 200:
                raise RuntimeError(
                    f"Failed to retrieve history for prompt {prompt_id}: "
                    f"HTTP {resp.status}"
                )
            data = await resp.json()

    history = data.get(prompt_id, {})
    outputs = history.get("outputs", {})
    images: list[dict[str, str]] = []
    for _node_id, node_output in outputs.items():
        for img in node_output.get("images", []):
            images.append(img)
    return images


async def fetch_image_bytes(
    config: ComfySkillConfig,
    filename: str,
    subfolder: str = "",
    img_type: str = "output",
) -> bytes:
    """Download image bytes from ComfyUI's /view endpoint."""
    url = f"{config.comfyui_url}/view"
    params = {"filename": filename, "subfolder": subfolder, "type": img_type}
    async with aiohttp.ClientSession() as session:
        async with session.get(url, params=params) as resp:
            if resp.status != 200:
                raise RuntimeError(
                    f"Failed to fetch image '{filename}': HTTP {resp.status}"
                )
            return await resp.read()


# ---------------------------------------------------------------------------
# Reachability check
# ---------------------------------------------------------------------------


async def assert_reachable(config: ComfySkillConfig) -> None:
    """
    Verify ComfyUI is reachable before submitting a prompt.

    Raises RuntimeError with an actionable message if not.
    """
    url = f"{config.comfyui_url}/system_stats"
    try:
        async with aiohttp.ClientSession() as session:
            async with session.get(
                url, timeout=aiohttp.ClientTimeout(total=5)
            ) as resp:
                if resp.status != 200:
                    raise RuntimeError(
                        f"ComfyUI at {config.comfyui_url} returned "
                        f"HTTP {resp.status} on /system_stats."
                    )
    except aiohttp.ClientConnectorError:
        raise RuntimeError(
            f"ComfyUI is not reachable at {config.comfyui_url}.\n"
            "Start it with:  comfyui-server\n"
            "Then retry."
        )
    except aiohttp.ClientError as exc:
        raise RuntimeError(
            f"Could not connect to ComfyUI at {config.comfyui_url}: {exc}"
        )


# ---------------------------------------------------------------------------
# High-level entry point
# ---------------------------------------------------------------------------


async def run_generation(
    config: ComfySkillConfig,
    *,
    workflow_name: str,
    params: dict[str, Any],
) -> dict[str, Any]:
    """
    Full generation pipeline:
      1. Check ComfyUI is reachable.
      2. Upload any input images.
      3. Load and inject parameters into the workflow template.
      4. Queue the prompt.
      5. Wait for completion.
      6. Retrieve output image info and bytes.
      7. Return result metadata dict.

    Args:
        config:        skill config.
        workflow_name: one of the WORKFLOW_NAMES.
        params:        fully-merged parameter dict (see server.py).

    Returns:
        dict with keys:
            output_path   — local absolute path to the first output image
            output_images — list of all output image descriptors
            workflow      — workflow name used
            model         — checkpoint used
            seed          — seed value
            steps         — steps
            cfg           — cfg scale
            image_bytes   — raw PNG bytes of first output image
    """
    await assert_reachable(config)

    # Upload input images (img2img, inpaint, upscale).
    for img_param in ("input_image", "mask_image"):
        local_path = params.get(img_param)
        if local_path and not local_path.startswith("__comfy_uploaded__:"):
            server_name = await upload_image(config, local_path)
            params = {**params, img_param: server_name}

    workflow = load_workflow(workflow_name)
    workflow = inject_params(workflow, workflow_name, params)

    client_id = str(uuid.uuid4())
    prompt_id = await queue_prompt(config, workflow, client_id)
    await wait_for_completion(config, prompt_id, client_id)

    images_info = await get_output_info(config, prompt_id)
    if not images_info:
        raise RuntimeError(
            "ComfyUI execution completed but produced no output images. "
            "Check the ComfyUI console/log for errors."
        )

    first = images_info[0]
    img_bytes = await fetch_image_bytes(
        config,
        first["filename"],
        first.get("subfolder", ""),
        first.get("type", "output"),
    )

    output_path = config.output_path(first["filename"], first.get("subfolder", ""))

    return {
        "output_path": output_path,
        "output_images": images_info,
        "workflow": workflow_name,
        "model": params.get("checkpoint", config.default_checkpoint),
        "seed": params.get("seed", "random"),
        "steps": params.get("steps", config.default_steps),
        "cfg": params.get("cfg", config.default_cfg),
        "image_bytes": img_bytes,
        "prompt_id": prompt_id,
    }
