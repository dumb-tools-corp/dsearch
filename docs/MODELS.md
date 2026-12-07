# Local model setup

dsearch reads model locations and resource settings from `~/.config/dsearch/config.toml`. Set `paths.models_dir` to override the default `~/.local/share/dsearch/models` directory. See [Configuration](CONFIGURATION.md).

Install the current Rust OCR models with:

```sh
make models
```

This downloads:
- PP-OCRv6 Tiny detector and recognizer ONNX exports plus their configuration
  for fast printed PDFs & screenshots (~6 MB combined, Apache-2.0).
- PP-OCRv5 Mobile detector and recognizer ONNX exports for higher-accuracy
  handwritten/canvas note OCR (~20 MB combined, Apache-2.0).
- Texo Distill FP16 GGUF for mathematical formula recognition (~39 MB,
  AGPL-3.0-only).

Expected layout:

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
  texo-distill-f16.gguf
  embeddings/        # MiniLM text + CLIP image/text encoders
```

The Rust PP-OCR adapter loads both stages from their directories. Texo loads
only when a formula OCR request is made. The model files are not bundled into
the dsearch binary and no network access is performed during inference.

## Current support boundary

- Printed text: PP-OCRv6 Tiny through the pure-Rust `pure-onnx-ocr` pipeline.
- Handwritten notes (`.scrvn`, `.xopp`, `.rnote`, `.svgz`): rendered to clean
  white-background, black-ink, ruling-free PNGs (`scrvn2write render --ocr`)
  and OCR'd with PP-OCRv5 Mobile (`models.ocr_handwriting`, automatic fallback
  to `models.ocr_printed` if not installed), paired with SQLite FTS5
  `trigram` typo-tolerant page search.
- Formula crops: Texo Rust recognizer, output as LaTeX.
- Handwritten formula recognition: Texo's published evaluation includes
  handwritten mathematical expressions. This does not make it a general
  handwritten-prose recognizer.
- PDF page OCR uses one-pass text extraction and renders only scanned pages that require OCR.
- Text semantic retrieval uses MiniLM; shared CLIP vectors support image-to-text and image-to-image retrieval.
- Hybrid search fuses lexical, document-vector, and visual-vector candidates with reciprocal-rank fusion.

Model weights retain their upstream licences. PP-OCR is Apache-2.0; Texo is
AGPL-3.0-only. dsearch itself is AGPL-3.0-only.

## Optional semantic embeddings and image captions

Semantic indexing is opt-in so a normal dsearch sync does not download models or
spend CPU time unexpectedly.

Set `indexing.embeddings_enabled = true` in dsearch configuration, or run `dsearch config set indexing.embeddings_enabled true`, to enable:
- Quantized all-MiniLM-L6-v2 for document text vectors (384 dimensions).
- CLIP ViT-B/32 text and vision encoders for a shared image/text space (512 dimensions).

Both run locally through FastEmbed/ONNX Runtime with a maximum of two inference
threads. Models are cached below `$DSEARCH_MODELS_DIR/embeddings/fastembed`.
Run `dsearch index embed` once to backfill an existing index. Future syncs automatically maintain vectors while the setting remains enabled. Use `dsearch query "..." --semantic` to combine lexical, document-vector and
cross-modal image retrieval with reciprocal-rank fusion. Use `dsearch query --image ./query.png` for image-to-image retrieval. First use downloads the
selected model files; subsequent inference is offline.

For free-form image descriptions, build with the optional Rust-native Candle SmolVLM
backend and enable it explicitly with `indexing.images.captions = true` in dsearch configuration:

```sh
cargo build --release --features image-captioning
FFAI_CACHE="$DSEARCH_MODELS_DIR/argus/cache" dsearch index sync-images
```

The manifest is included in dsearch and copied into
`$DSEARCH_MODELS_DIR/argus` on first use. Fetch the checkpoint into the same
local model tree before enabling captions:

```sh
cargo install ffai-cli
FFAI_CACHE="$DSEARCH_MODELS_DIR/argus/cache" ffai models --fetch smolvlm-256m-instruct
```

Captioning is disabled by default because its working memory is substantially
larger than OCR or embedding inference. The model is loaded only inside the
image-sync process. CLIP vectors remain the primary visual retrieval signal;
generated captions are optional searchable metadata, not a replacement for
embeddings. `dsearch doctor` reports model availability, SQLite integrity,
queue state, embedding counts, recent worker latency/RSS, and active resource
ceilings.


OCR thread count, image batch size, image size thresholds, PDF page limits, scanned-page OCR and optional image captions are configured in the central TOML file. The old environment variables remain supported as temporary overrides for compatibility; new setups should prefer the config file.
