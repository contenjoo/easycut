#!/bin/bash
# Assemble self-contained Apple Silicon rendering tools. Only build-time downloads.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
resources=${1:?app Resources destination required}
cache="$root/.build/tool-downloads"
mkdir -p "$cache" "$resources/bin" "$resources/licenses" "$resources/VideoTools"
work=$(mktemp -d "$root/.build/video-pack.XXXXXX")
trap 'rm -rf "$work"' EXIT
fetch() {
  local file=$1 url=$2 digest=$3
  if [[ -f "$file" ]] && [[ "$(shasum -a 256 "$file" | cut -d' ' -f1)" == "$digest" ]]; then return; fi
  curl --fail --location --silent --show-error --retry 3 "$url" --output "$work/download"
  [[ "$(shasum -a 256 "$work/download" | cut -d' ' -f1)" == "$digest" ]] || { echo "Checksum mismatch: $url" >&2; exit 1; }
  mv "$work/download" "$file"
}
node_name=node-v22.23.5-darwin-arm64
chrome_name=chromium-headless-shell-mac-arm64-157.0.8080.0.zip
fetch "$cache/$node_name.tar.xz" "https://nodejs.org/dist/v22.23.5/$node_name.tar.xz" d0c68c321161bb2c6483efea9a343010dea8e5e7f60d73c6a7eba140016d662f
fetch "$cache/$chrome_name" "https://remotion.media/$chrome_name?clear" 3d9fd9a997915fa295ba6fbd66b2eaad2b9578101aa9dcde5e2eb737afa4f459
tar -xf "$cache/$node_name.tar.xz" -C "$work"
install -m 755 "$work/$node_name/bin/node" "$resources/bin/node"
install -m 644 "$work/$node_name/LICENSE" "$resources/licenses/Node-LICENSE.txt"
cp "$cache/$chrome_name" "$resources/VideoTools/browser.zip"
unzip -p "$cache/$chrome_name" chrome-headless-shell-mac-arm64/LICENSE.headless_shell > "$resources/licenses/Chromium-headless.txt"

# The application unpacks these into writable support storage. Keep upstream
# notices, symlinks and native compositor binaries together with their packages.
cache_key=$(cat "$0" "$root"/Resources/{VideoRuntime,HyperFrames}/package{,-lock}.json | shasum -a 256 | cut -d' ' -f1)
archive="$cache/renderers-$cache_key.tgz"
if [[ ! -f "$archive" ]]; then
  mkdir -p "$work/renderers"
  for runtime in VideoRuntime HyperFrames; do
    mkdir -p "$work/renderers/$runtime"
    cp "$root/Resources/$runtime/"{package.json,package-lock.json} "$work/renderers/$runtime/"
    (cd "$work/renderers/$runtime" && "$work/$node_name/bin/node" "$work/$node_name/lib/node_modules/npm/bin/npm-cli.js" ci --ignore-scripts --no-audit --no-fund --cache "$cache/npm")
  done
  test -f "$work/renderers/VideoRuntime/node_modules/@remotion/compositor-darwin-arm64/package.json"
  test -f "$work/renderers/HyperFrames/node_modules/gsap/dist/gsap.min.js"
  COPYFILE_DISABLE=1 tar -czf "$work/renderers.tgz" -C "$work/renderers" VideoRuntime HyperFrames
  mv "$work/renderers.tgz" "$archive"
fi
cp "$archive" "$resources/VideoTools/renderers.tgz"
(cd "$resources/VideoTools" && shasum -a 256 renderers.tgz browser.zip > SHA256SUMS)
