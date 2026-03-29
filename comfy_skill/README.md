# comfy_skill — Extended ComfyUI MCP Skill

## What was found during existing MCP detection

The `install-mcp-stack.sh` installs `comfy-ui-mcp-server 0.1.0` (PyPI) into
the shared ComfyUI venv at `~/.local/mcp-stack/venv-comfyui`.  That server
exposes **one tool** (`generate_image`) with five parameters (prompt,
negative_prompt, seed, width, height), a hardcoded txt2img workflow using
`v1-5-pruned-emaonly.safetensors`, and no natural-language routing, model
selection, img2img, inpaint, upscale, or product_render support.

## Architecture decision

**Option A — Extension layer.**

`comfy_skill` is a separate Python package installed into the same
`venv-comfyui`.  It provides a richer MCP server (`mcp-comfyui-skill`) that
replaces the basic one for feature-rich generation.  The original
`mcp-comfyui` wrapper remains unchanged.

Both servers are registered with Claude Code and Windsurf.  Use
`mcp-comfyui-skill` (this package) for all production generation.

---

## Setup

### 1. Prerequisites

- Python 3.12+
- ComfyUI installed (managed by `install-mcp-stack.sh`)
- At least one checkpoint in `~/.local/mcp-stack/state/comfyui/models/checkpoints/`

### 2. Install via install-mcp-stack.sh (recommended)

Re-run the installer — it now includes a `install_comfy_skill` step:

```bash
bash ~/workspace/mcp-addons/install-mcp-stack.sh
```

This will:
1. `pip install -e ~/workspace/mcp-addons` into `venv-comfyui`
2. Generate the `mcp-comfyui-skill` wrapper in `~/.local/mcp-stack/bin/`
3. Register `mcp-comfyui-skill` with Claude Code and Windsurf

### 3. Manual install (if needed)

```bash
VENV=~/.local/mcp-stack/venv-comfyui
"$VENV/bin/pip" install -e ~/workspace/mcp-addons
```

---

## Configuration

All settings have defaults.  Override via environment variables:

| Variable                | Default                                  | Description                        |
|-------------------------|------------------------------------------|------------------------------------|
| `COMFYUI_URL`           | `http://127.0.0.1:8188`                  | ComfyUI API endpoint               |
| `COMFYUI_CHECKPOINT`    | `v1-5-pruned-emaonly.safetensors`        | Default checkpoint filename        |
| `COMFYUI_OUTPUT_DIR`    | `~/.local/mcp-stack/state/comfyui/outputs` | Where ComfyUI writes SaveImage files |
| `COMFYUI_SAMPLER`       | `euler_ancestral`                        | Default KSampler sampler           |
| `COMFYUI_SCHEDULER`     | `karras`                                 | Default KSampler scheduler         |
| `COMFYUI_TIMEOUT`       | `300`                                    | Prompt completion timeout (seconds)|

Set env vars in the wrapper script at `~/.local/mcp-stack/bin/mcp-comfyui-skill`
or via your shell profile.

---

## How workflow routing works

When you call `generate_image` without specifying `workflow`, the router
selects the best workflow based on these rules (priority order):

1. **Explicit `workflow` parameter** — always wins.
2. **Upscale keywords** in prompt (`upscale`, `hires`, `highres`, `refine`) → `upscale`
3. **Product/render keywords** (`product`, `render`, `mockup`, `studio`, `catalog`, `front panel`) → `product_render`
4. **`input_image` + `mask_image` supplied** → `inpaint`
5. **`input_image` supplied** (no mask) → `img2img`
6. **Default** → `txt2img`

---

## Workflows

### txt2img
Default. No input image.  Full resolution control, all sampler parameters.

### img2img
Requires `input_image` (absolute local path).
`denoise` controls transformation strength (default 0.6).

### inpaint
Requires `input_image` + `mask_image`.
White pixels in the mask are regenerated; black pixels are preserved.
Default denoise: 0.5.

### upscale
Requires `input_image`.  Scales the image (default 2×) then runs a
second-pass KSampler at denoise=0.4 to add detail without changing composition.
Override target resolution with `width`/`height`.

### product_render
No input image.  Tuned defaults for product photography and hardware mockups:
- 1024×1024 default resolution
- 35 steps, CFG 6.0, dpmpp_2m/karras
- Positive prompt prefix: "product photography, studio lighting, centered composition, clean background, high detail"
- Extended negative prompt

---

## Example prompts

See [`examples/prompts.md`](examples/prompts.md) for a full gallery.

Quick reference:

```
# txt2img
"Generate a photoreal black bass pedal with six knobs and no branding"

# product_render (auto-routed)
"Studio mockup of a rack unit with brushed aluminum front panel and blue VU meters"

# img2img
generate_image(prompt="enhance colors and add studio lighting", input_image="/path/photo.png", denoise=0.5)

# inpaint
generate_image(prompt="remove the logo", input_image="/path/panel.png", mask_image="/path/mask.png")

# upscale
generate_image(prompt="Upscale this image", input_image="/path/draft.png")

# explicit params inline
"Use SDXL and generate a 1536x1024 product render of a rack unit, steps=40, cfg=6"
```

---

## Adding new workflow templates

1. Create `comfy_skill/workflows/my_workflow.json` — a valid ComfyUI prompt API JSON.
2. Add the workflow name to `router.WORKFLOW_NAMES` (in `router.py`).
3. Add a node map entry in `comfy_skill/_maps.py` under `NODE_MAPS["my_workflow"]`.
4. Optionally add a description to `server.WORKFLOW_DESCRIPTIONS`.
5. Optionally add routing keywords to `router.py`.
6. Add a denoise default to `server.WORKFLOW_DENOISE_DEFAULTS`.

---

## Changing default parameters

Edit `comfy_skill/config.py` or set the environment variables listed in the
Configuration table above.  To change per-workflow defaults (steps, CFG,
sampler), edit the relevant JSON template in `comfy_skill/workflows/`.

To remap parameters to different node IDs after editing a workflow, update the
corresponding entry in `comfy_skill/_maps.py`.

---

## ComfyUI output directory

The `SaveImage` node writes files to ComfyUI's `--output-directory`
(default: `~/.local/mcp-stack/state/comfyui/outputs`).  The `generate_image`
tool returns both:
- the local file path (for scripts / file management)
- the image as inline base64 (so Claude can display it directly)

---

## Troubleshooting

| Error | Cause | Fix |
|-------|-------|-----|
| `ComfyUI is not reachable` | ComfyUI not running | Run `comfyui-server` |
| `ComfyUI workflow error: ... invalid checkpoint` | Checkpoint not installed | Download the file to `~/.local/mcp-stack/state/comfyui/models/checkpoints/` |
| `No output images` | Workflow executed but SaveImage produced nothing | Check ComfyUI console logs |
| `Failed to upload image` | Input path doesn't exist | Verify the path is absolute and the file exists |
| `Unknown workflow` | Typo in explicit workflow name | Use one of: txt2img, img2img, inpaint, upscale, product_render |
