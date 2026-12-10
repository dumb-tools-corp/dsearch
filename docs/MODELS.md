# Local model setup

`dsearch` reads model locations and resource settings from `~/.config/dsearch/config.toml`. Set `paths.models_dir` (or `DSEARCH_MODELS_DIR`) to override the default `~/.local/share/dsearch/models` directory. See [Configuration](CONFIGURATION.md).

Install the OCR models with:

```sh
make models
```

This runs `scripts/install-models.sh`, downloading:
- **PP-OCRv6 Tiny** detector and recognizer ONNX exports plus their YAML dictionaries for fast printed PDFs & screenshots (~6 MB combined, Apache-2.0).
- **PP-OCRv5 Mobile** detector and recognizer ONNX exports for higher-accuracy handwritten/canvas note OCR (~20 MB combined, Apache-2.0).
- **Texo Distill FP16 GGUF** (`texo-distill-f16.gguf`, ~39 MB, AGPL-3.0-only; reserved for mathematical formula OCR — see support boundary below).

## Expected directory layout

```text
models/
  ppocr/
    det/inference.onnx
    det/inference.yml
    rec/inference.onnx
    rec/inference.yml
  ppocr-handwriting/
    det/inference.onnx
    det/inference.yml
    rec/inference.onnx
    rec/inference.yml
  embeddings/
    fastembed/
      text-minilm/            # quantized all-MiniLM-L6-v2 ONNX + tokenizer.json
      clip-vit-b32-text/      # CLIP ViT-B/32 text encoder ONNX + tokenizer.json
      clip-vit-b32-image/     # CLIP ViT-B/32 vision encoder ONNX
```

Model files are not bundled into the `dsearch` binary, and no network access is performed during inference.

## Runtime & ONNX linking

All ML inference runs locally inside the **C++17 ONNX Runtime FFI bridge** (`cpp/ml_ffi.cpp`):
- At build time, `Makefile` detects a cached static `libonnxruntime.a` (`~/.cache/ort.pyke.io/dfbin/x86_64-unknown-linux-gnu/*/libonnxruntime.a`) and bundles it with `cpp/ml_ffi.o` into the thin archive `cpp/libdsearch_ml.a` (`-DDSEARCH_HAVE_ORT_STATIC=1`).
- If no static archive is present, `cpp/ml_ffi.cpp` dynamically loads `libonnxruntime.so` via `dlopen` from the system library paths.
- ONNX Runtime sessions run CPU-only with `DisableCpuMemArena` enabled to prevent long-lived RSS retention, thread counts capped by `models.inference_threads` / `resources.max_inference_threads`, and automatic unloading after `resources.model_idle_timeout_seconds` (default `300` seconds).

## Current support boundary

- **Printed text:** PP-OCRv6 Tiny (`models.ocr_printed`, default `ppocr`) via the C++17 ONNX Runtime bridge.
- **Handwritten notes (`.scrvn`, `.xopp`, `.rnote`, `.svgz`):** rendered to clean white-background, black-ink, ruling-free PNGs (`scrvn2write render --ocr`) and OCR'd with PP-OCRv5 Mobile (`models.ocr_handwriting`, automatic fallback to `models.ocr_printed` if not installed), paired with SQLite FTS5 `trigram` typo-tolerant page search.
- **PDF pages:** one-pass Poppler text extraction; only scanned/image-only pages are rendered and sent through PP-OCR.
- **Formula OCR (`--math`):** Texo GGUF formula inference is not yet wired into the V/C++17 ONNX bridge (`dsearch ocr ... --math` currently returns an error).
- **Text semantic retrieval:** quantized `all-MiniLM-L6-v2` (384 dimensions, WordPiece tokenizer, `1200`-char overlapping chunks).
- **Multimodal image retrieval:** shared `CLIP ViT-B/32` text and vision encoders (512 dimensions, BPE tokenizer + `stb_image.h` preprocessing) supporting text-to-image and image-to-image retrieval.
- **Hybrid ranking:** fuses lexical, document-vector, and visual-vector candidates using reciprocal-rank fusion (RRF).

Model weights retain their upstream licences (PP-OCR is Apache-2.0; Texo is AGPL-3.0-only). `dsearch` itself is AGPL-3.0-only.

## Enabling semantic embeddings

Semantic indexing is opt-in so a normal sync does not spend CPU time on embedding inference unless desired.

Enable embeddings in `config.toml` or via CLI:

```sh
dsearch config set indexing.embeddings_enabled true
```

Then backfill an existing index once:

```sh
dsearch index embed
```

Future syncs and the daemon will automatically maintain embeddings for changed files while `indexing.embeddings_enabled = true`.

Query with semantic retrieval:

```sh
dsearch search "thermodynamics entropy" --semantic --explain
dsearch query "diagram" --semantic --limit 5
dsearch query --image ./query.png
```

Check model availability, database integrity, and embedding coverage at any time with:

```sh
dsearch doctor
```
