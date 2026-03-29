"""
Node maps for comfy_skill workflow templates.

Each map entry has the form:
    "logical_param_name": (node_id, *path_to_field)

``path_to_field`` is a sequence of dict keys that lead from the workflow node
root to the target value.  For example ("inputs", "text") means
``workflow[node_id]["inputs"]["text"]``.

To adapt these after editing a workflow JSON (e.g. because you changed a node
ID or re-wired a connection), only edit this file — no other code needs
touching.
"""

from __future__ import annotations

# ---------------------------------------------------------------------------
# Node maps
# ---------------------------------------------------------------------------

# fmt: off
NODE_MAPS: dict[str, dict[str, tuple]] = {

    # ── txt2img ──────────────────────────────────────────────────────────────
    "txt2img": {
        "checkpoint":      ("1", "inputs", "ckpt_name"),
        "positive_prompt": ("2", "inputs", "text"),
        "negative_prompt": ("3", "inputs", "text"),
        "width":           ("5", "inputs", "width"),
        "height":          ("5", "inputs", "height"),
        "seed":            ("4", "inputs", "seed"),
        "steps":           ("4", "inputs", "steps"),
        "cfg":             ("4", "inputs", "cfg"),
        "sampler":         ("4", "inputs", "sampler_name"),
        "scheduler":       ("4", "inputs", "scheduler"),
        "denoise":         ("4", "inputs", "denoise"),
        "output_prefix":   ("9", "inputs", "filename_prefix"),
    },

    # ── img2img ──────────────────────────────────────────────────────────────
    # Node 10 = LoadImage;  Node 11 = VAEEncode
    "img2img": {
        "checkpoint":      ("1", "inputs", "ckpt_name"),
        "positive_prompt": ("2", "inputs", "text"),
        "negative_prompt": ("3", "inputs", "text"),
        "input_image":     ("10", "inputs", "image"),   # injected as uploaded filename
        "seed":            ("4", "inputs", "seed"),
        "steps":           ("4", "inputs", "steps"),
        "cfg":             ("4", "inputs", "cfg"),
        "sampler":         ("4", "inputs", "sampler_name"),
        "scheduler":       ("4", "inputs", "scheduler"),
        "denoise":         ("4", "inputs", "denoise"),
        "output_prefix":   ("9", "inputs", "filename_prefix"),
    },

    # ── inpaint ───────────────────────────────────────────────────────────────
    # Node 10 = LoadImage (source);  Node 12 = LoadImage (mask)
    # Node 13 = ImageToMask;  Node 11 = VAEEncode;  Node 14 = SetLatentNoiseMask
    "inpaint": {
        "checkpoint":      ("1", "inputs", "ckpt_name"),
        "positive_prompt": ("2", "inputs", "text"),
        "negative_prompt": ("3", "inputs", "text"),
        "input_image":     ("10", "inputs", "image"),
        "mask_image":      ("12", "inputs", "image"),
        "seed":            ("4", "inputs", "seed"),
        "steps":           ("4", "inputs", "steps"),
        "cfg":             ("4", "inputs", "cfg"),
        "sampler":         ("4", "inputs", "sampler_name"),
        "scheduler":       ("4", "inputs", "scheduler"),
        "denoise":         ("4", "inputs", "denoise"),
        "output_prefix":   ("9", "inputs", "filename_prefix"),
    },

    # ── upscale ───────────────────────────────────────────────────────────────
    # Node 10 = LoadImage;  Node 11 = ImageScale
    # Node 12 = VAEEncode;  Node 4 = KSampler (hires-fix second pass)
    "upscale": {
        "checkpoint":      ("1", "inputs", "ckpt_name"),
        "positive_prompt": ("2", "inputs", "text"),
        "negative_prompt": ("3", "inputs", "text"),
        "input_image":     ("10", "inputs", "image"),
        "width":           ("11", "inputs", "width"),
        "height":          ("11", "inputs", "height"),
        "seed":            ("4", "inputs", "seed"),
        "steps":           ("4", "inputs", "steps"),
        "cfg":             ("4", "inputs", "cfg"),
        "sampler":         ("4", "inputs", "sampler_name"),
        "scheduler":       ("4", "inputs", "scheduler"),
        "denoise":         ("4", "inputs", "denoise"),
        "output_prefix":   ("9", "inputs", "filename_prefix"),
    },

    # ── product_render ────────────────────────────────────────────────────────
    # Identical structure to txt2img; different defaults are set by the executor.
    "product_render": {
        "checkpoint":      ("1", "inputs", "ckpt_name"),
        "positive_prompt": ("2", "inputs", "text"),
        "negative_prompt": ("3", "inputs", "text"),
        "width":           ("5", "inputs", "width"),
        "height":          ("5", "inputs", "height"),
        "seed":            ("4", "inputs", "seed"),
        "steps":           ("4", "inputs", "steps"),
        "cfg":             ("4", "inputs", "cfg"),
        "sampler":         ("4", "inputs", "sampler_name"),
        "scheduler":       ("4", "inputs", "scheduler"),
        "denoise":         ("4", "inputs", "denoise"),
        "output_prefix":   ("9", "inputs", "filename_prefix"),
    },
}
# fmt: on
