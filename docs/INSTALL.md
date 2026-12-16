# Installation

## 1. Clone and Fetch Vendored Dependencies

`make fetch-deps` downloads prebuilt **PDFium**, the **SQLite3 amalgamation**, and **stb** headers into `third_party/` so you don't need Poppler or system stb headers installed:

```sh
git clone https://github.com/dumb-tools-corp/dsearch.git
cd dsearch
make fetch-deps
```

## 2. Build & Install

```sh
make install     # builds release binary -> ~/.local/bin/dsearch (+ libpdfium.so)
```

To also install and start the Linux `systemd --user` background daemon (file watcher + warm query socket):

```sh
make service
```

Make sure `~/.local/bin` is in your `PATH`.

## 3. Download Local Models

Models are stored outside the binary under `~/.local/share/dsearch/models`:

```sh
dsearch models download core     # MiniLM text embeddings + printed & handwriting OCR
dsearch models download clip     # CLIP ViT-B/32 for image & diagram search
dsearch models download caption  # optional lightweight image captioner
dsearch models status            # check what is installed
```

## 4. Configure & Verify

```sh
dsearch config init              # creates ~/.config/dsearch/config.toml
dsearch doctor                   # checks dependencies, PDFium, models, and database
dsearch sync                     # initial index of configured folders
```

## Uninstall

```sh
make uninstall
```
