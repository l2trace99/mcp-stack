# comfy_skill — Example Prompts

All examples below are valid MCP tool calls to `generate_image`.
Pass the text as the `prompt` argument.  Inline parameter hints are parsed
automatically; anything not recognised becomes the positive prompt.

---

## txt2img (default, no input image)

```
"Generate a photoreal black bass pedal with six knobs and no branding"
```

```
"A front panel render of an amplifier with brushed aluminum slider caps, studio lighting"
```

```
"Use SDXL and generate a 1536x1024 high-detail render of a vintage synthesizer"
```

```
"Dark forest at golden hour, fog, cinematic lighting, steps=40 cfg=6.5"
```

---

## product_render (auto-routed by keywords)

These trigger the `product_render` preset automatically:

```
"Product render of a black rack unit with six rotary encoders and an OLED display"
```

```
"Studio mockup of a white wireless speaker, clean white background, product photography"
```

```
"Front panel of a hardware effects unit, brushed aluminum, orange LED indicators, catalog photography"
```

Explicit override:

```json
{
  "prompt": "Black enclosure with six knobs",
  "workflow": "product_render",
  "width": 1024,
  "height": 1024,
  "steps": 40
}
```

---

## img2img (supply input_image)

```json
{
  "prompt": "Transform into a pencil sketch style, high contrast",
  "input_image": "/Users/me/Pictures/photo.png",
  "denoise": 0.55
}
```

```json
{
  "prompt": "Enhance colors and add studio lighting",
  "input_image": "/path/to/render.png",
  "denoise": 0.45,
  "seed": 12345
}
```

---

## inpaint (input_image + mask_image)

```json
{
  "prompt": "Remove the logo and replace with brushed metal texture",
  "input_image": "/path/to/panel.png",
  "mask_image": "/path/to/panel_mask.png"
}
```

```json
{
  "prompt": "Inpaint the center panel and add a clean LED bargraph display",
  "input_image": "/path/to/source.png",
  "mask_image": "/path/to/mask.png",
  "denoise": 0.7,
  "steps": 35
}
```

---

## upscale (keywords or explicit)

Auto-routed by keyword:

```json
{
  "prompt": "Upscale this image to a cleaner high-detail version",
  "input_image": "/path/to/render.png"
}
```

```json
{
  "prompt": "Hires fix — add more detail without changing composition",
  "input_image": "/path/to/draft.png",
  "width": 2048,
  "height": 2048,
  "denoise": 0.35
}
```

---

## Inline parameter hints

These are parsed directly from the prompt string:

| Hint example                    | Parsed as            |
|---------------------------------|----------------------|
| `1536x1024`                     | width=1536 height=1024 |
| `seed 42` / `seed=42`           | seed=42              |
| `30 steps` / `steps=30`         | steps=30             |
| `cfg 7.5` / `cfg=7.5`           | cfg=7.5              |
| `denoise 0.45`                  | denoise=0.45         |
| `sampler euler_ancestral`       | sampler=euler_ancestral |
| `scheduler karras`              | scheduler=karras     |
| `use SDXL` / `checkpoint=...`   | checkpoint name      |

---

## list_workflows tool

```
list_workflows  (no arguments)
```

Returns descriptions of all five workflow families and their routing rules.

---

## list_models tool

```
list_models  (no arguments)
```

Queries the running ComfyUI instance for available checkpoint files.
