#!/usr/bin/env bash
set -euo pipefail

# Fetches portable prebuilt/vendored C dependencies into third_party/ so dsearch
# can be built with minimal system dependencies on Linux, macOS, and Windows.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TP="$ROOT_DIR/third_party"
mkdir -p "$TP/pdfium" "$TP/sqlite" "$TP/stb"

OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) PARCH="x64" ;;
  aarch64|arm64) PARCH="arm64" ;;
  *) echo "Unsupported arch: $ARCH"; exit 1 ;;
esac
case "$OS" in
  linux) POS="linux" ;;
  darwin) POS="mac" ;;
  mingw*|msys*|cygwin*) POS="win" ;;
  *) echo "Unsupported OS: $OS"; exit 1 ;;
esac

# 1. PDFium prebuilt binary (replaces pdftotext, pdfinfo, pdftoppm, pdfimages!)
if [[ ! -f "$TP/pdfium/lib/libpdfium.so" && ! -f "$TP/pdfium/lib/libpdfium.dylib" && ! -f "$TP/pdfium/bin/pdfium.dll" ]]; then
  URL="https://github.com/bblanchon/pdfium-binaries/releases/latest/download/pdfium-${POS}-${PARCH}.tgz"
  echo "Fetching PDFium (${POS}-${PARCH})..."
  curl -fL --retry 3 "$URL" | tar -xz -C "$TP/pdfium"
else
  echo "PDFium already present in $TP/pdfium"
fi

# 2. SQLite3 amalgamation (compiled statically with FTS5 enabled)
if [[ ! -f "$TP/sqlite/sqlite3.c" ]]; then
  SQLITE_URL="https://www.sqlite.org/2025/sqlite-amalgamation-3490100.zip"
  echo "Fetching SQLite3 amalgamation..."
  TMPZ="$(mktemp)"
  curl -fL --retry 3 "$SQLITE_URL" -o "$TMPZ"
  unzip -joq "$TMPZ" "*/sqlite3.c" "*/sqlite3.h" -d "$TP/sqlite"
  rm -f "$TMPZ"
else
  echo "SQLite3 amalgamation already present in $TP/sqlite"
fi

# 3. stb single-header image libs (fallback if /usr/include/stb is absent)
for hdr in stb_image.h stb_image_write.h; do
  if [[ ! -f "$TP/stb/$hdr" ]]; then
    echo "Fetching $hdr..."
    curl -fL --retry 3 "https://raw.githubusercontent.com/nothings/stb/master/$hdr" -o "$TP/stb/$hdr"
  fi
done

echo "Done! Vendored dependencies ready under $TP"
