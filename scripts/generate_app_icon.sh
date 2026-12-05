#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$ROOT_DIR/Resources/AndroidAppIcon.png"
OUTPUT_DIR="${1:-$ROOT_DIR/build}"
ICONSET="$OUTPUT_DIR/AppIcon.iconset"
MASTER="$OUTPUT_DIR/AppIcon-fill.png"

mkdir -p "$ICONSET"
swift "$ROOT_DIR/scripts/render_app_icon.swift" "$SOURCE" "$MASTER"
for size in 16 32 128 256 512; do
  double_size=$((size * 2))
  sips -z "$size" "$size" "$MASTER" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z "$double_size" "$double_size" "$MASTER" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "$ICONSET" -o "$OUTPUT_DIR/AppIcon.icns"
