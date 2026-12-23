#!/usr/bin/env bash
# Copies the web app into a target folder (used by the desktop and Android builds).
set -euo pipefail
cd "$(dirname "$0")/.."
out="$1"; rm -rf "$out"; mkdir -p "$out"
cp -r index.html manifest.webmanifest sw.js vendor icons "$out/"
for f in config.js introsound.mp3; do if [ -f "$f" ]; then cp "$f" "$out/"; fi; done
