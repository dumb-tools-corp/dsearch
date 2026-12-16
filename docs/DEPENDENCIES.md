# Dependencies

`dsearch` is designed to be self-contained so other apps can depend on it with minimal host setup.

## Build-Time Requirements

| Dependency | Purpose |
|---|---|
| **V compiler** (`v`) | Compiles `src/` |
| **C/C++17 toolchain** (`gcc`, `g++`, `ar`, `make`) | Compiles `cpp/ml_ffi.cpp`, `cpp/pdf_ffi.cpp`, and vendored SQLite3 |
| **ONNX Runtime** (`libonnxruntime.a` or `libonnxruntime.so`) | Local neural inference (statically linked when `libonnxruntime.a` is present) |
| **libzstd** & **liblzma** (`zstd`, `xz` dev headers) | Native OpenZIM (`.zim`) archive decompression |
| **curl** & **unzip** / **tar** | Used once by `make fetch-deps` |

## Bundled / Vendored (`make fetch-deps`)

Fetched automatically into `third_party/` (not committed to git):

| Library | Purpose |
|---|---|
| **PDFium** (`bblanchon/pdfium-binaries`) | In-process PDF text extraction, page rendering, and embedded image extraction (replaces Poppler CLI tools) |
| **SQLite3 amalgamation** | Embedded database with FTS5 enabled |
| **stb** (`stb_image.h`, `stb_image_write.h`) | Image decoding for CLIP/OCR and PNG encoding for PDF pages/figures |

## Optional Runtime Tools

`dsearch` works without any of these, enabling extra features when found in `PATH`:

| Tool | Purpose |
|---|---|
| **[`rawstroke`](https://github.com/oarabilekoore/rawstroke)** | Extracts text and renders pages from handwritten notes (`.scrvn`, `.xopp`, `.rnote`, `.svgz`, `.excalidraw`) |
| **Poppler** (`pdfinfo`, `pdftotext`, `pdftoppm`, `pdfimages`) | Fallback PDF backend only if `libpdfium` is not installed |
| **`wl-copy`**, **`cliphist`**, **`hyprctl`**, **`wtype`**, **`notify-send`** | Wayland/Hyprland `dsearch ocr` clipboard workflow |
