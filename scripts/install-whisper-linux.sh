#!/usr/bin/env bash
# Install on-device Whisper tiny (whisper.cpp) next to the Linux Privet app.
# ~85 MB: whisper-cli + libs + ggml-tiny.bin
set -euo pipefail

INSTALL_DIR="${PRIVET_INSTALL_DIR:-$HOME/Apps/privet}"
WHISPER_DIR="${PRIVET_WHISPER_DIR:-$INSTALL_DIR/whisper}"
TAG="${PRIVET_WHISPER_TAG:-b5907}"
MODEL_URL="${PRIVET_WHISPER_MODEL_URL:-https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin}"
BIN_URL="https://github.com/ggml-org/whisper.cpp/releases/download/${TAG}/whisper-bin-ubuntu-x64.tar.gz"

mkdir -p "$WHISPER_DIR"
STAGE="$(mktemp -d /tmp/privet-whisper-install.XXXXXX)"
cleanup() { rm -rf "$STAGE"; }
trap cleanup EXIT

need_bin=0
need_model=0
[[ -x "$WHISPER_DIR/whisper-cli" ]] || need_bin=1
# libs must sit beside the binary
[[ -e "$WHISPER_DIR/libwhisper.so" || -e "$WHISPER_DIR/libwhisper.so.1" ]] || need_bin=1
if [[ -f "$WHISPER_DIR/ggml-tiny.bin" ]]; then
  sz=$(stat -c%s "$WHISPER_DIR/ggml-tiny.bin" 2>/dev/null || echo 0)
  # tiny is ~75 MiB; reject HTML error pages
  if [[ "$sz" -lt 50000000 ]]; then need_model=1; fi
else
  need_model=1
fi

if [[ "$need_bin" -eq 1 ]]; then
  echo "Downloading whisper.cpp $TAG (ubuntu-x64)…"
  curl -fsSL -o "$STAGE/whisper-bin.tar.gz" "$BIN_URL"
  tar -xzf "$STAGE/whisper-bin.tar.gz" -C "$STAGE"
  src="$(find "$STAGE" -type d -name 'whisper-bin-ubuntu-x64' | head -1)"
  if [[ -z "$src" ]]; then
    echo "whisper archive layout unexpected" >&2
    exit 1
  fi
  # Keep model if present; refresh binaries/libs.
  find "$WHISPER_DIR" -maxdepth 1 -type f ! -name 'ggml-*.bin' -delete 2>/dev/null || true
  cp -a "$src"/. "$WHISPER_DIR/"
  chmod +x "$WHISPER_DIR/whisper-cli" 2>/dev/null || true
fi

if [[ "$need_model" -eq 1 ]]; then
  echo "Downloading ggml-tiny.bin…"
  curl -fL -o "$WHISPER_DIR/ggml-tiny.bin.partial" "$MODEL_URL"
  mv "$WHISPER_DIR/ggml-tiny.bin.partial" "$WHISPER_DIR/ggml-tiny.bin"
fi

echo "Whisper tiny ready → $WHISPER_DIR"
ls -lh "$WHISPER_DIR/whisper-cli" "$WHISPER_DIR/ggml-tiny.bin"
