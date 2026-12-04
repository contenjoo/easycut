#!/bin/bash
# Stage the offline media engines, multilingual speech model and link importer in an app bundle.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RESOURCES="${1:?usage: prepare_media_tools.sh APP_CONTENTS_RESOURCES}"
CACHE="$ROOT/.build/media-tools"
YTDLP_VERSION=2026.11.23
MODEL_REVISION=5359861c739e955e79d9a303bcbc70fb988958b1

for name in ffmpeg ffprobe whisper-cli; do
  tool="$ROOT/vendor/bin/$name"
  if [[ ! -x "$tool" ]]; then
    echo "Missing required executable $tool. Run scripts/build_deps.sh before packaging." >&2
    exit 1
  fi
  lipo "$tool" -verify_arch arm64
  if otool -L "$tool" | awk 'NR > 1 { print $1 }' | grep -Ev '^(/usr/lib/|/System/Library/)' >&2; then
    echo "$name requires a library outside macOS. Use the standalone build from scripts/build_deps.sh." >&2
    exit 1
  fi
done
mkdir -p "$CACHE" "$RESOURCES/bin" "$RESOURCES/models" "$RESOURCES/licenses"
STAGING=$(mktemp -d "$CACHE/stage.XXXXXX")
trap 'rm -rf "$STAGING"' EXIT

verify() {
  [[ -f "$1" ]] && [[ "$(shasum -a 256 "$1" | cut -d ' ' -f 1)" = "$2" ]]
}

fetch() {
  local name=$1 url=$2 digest=$3
  if ! verify "$CACHE/$name" "$digest"; then
    curl --fail --location --silent --show-error --retry 3 --proto '=https' --proto-redir '=https' "$url" -o "$STAGING/$name"
    if ! verify "$STAGING/$name" "$digest"; then
      echo "Checksum mismatch for $name" >&2
      exit 1
    fi
    mv -f "$STAGING/$name" "$CACHE/$name"
  fi
}

fetch yt-dlp_macos "https://github.com/yt-dlp/yt-dlp/releases/download/$YTDLP_VERSION/yt-dlp_macos" 57654854886d0398a798895aadf5173e2749fbb5e249b9f3728022ab376e11fb
fetch ggml-base.bin "https://huggingface.co/ggerganov/whisper.cpp/resolve/$MODEL_REVISION/ggml-base.bin?download=true" 60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe

for name in ffmpeg ffprobe whisper-cli; do
  install -m 755 "$ROOT/vendor/bin/$name" "$RESOURCES/bin/$name"
done
install -m 755 "$CACHE/yt-dlp_macos" "$RESOURCES/bin/yt-dlp"
printf '%s\n' "$YTDLP_VERSION" > "$RESOURCES/yt-dlp-version.txt"
install -m 644 "$CACHE/ggml-base.bin" "$RESOURCES/models/ggml-base.bin"
for notice in FFmpeg-LGPL-2.1.txt FFmpeg-SOURCE.txt ffmpeg-8.0-securetransport-nonblock.patch whisper.cpp-MIT.txt Whisper-model-MIT.txt yt-dlp-Unlicense.txt yt-dlp-GPL-3.0.txt yt-dlp-third-party.txt media-sources.txt; do
  install -m 644 "$ROOT/vendor/licenses/$notice" "$RESOURCES/licenses/$notice"
done
