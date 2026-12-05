#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER_DIR="$ROOT_DIR/Helper/YunXGopeedHelper"
OUT_BIN="$HELPER_DIR/YunXGopeedHelper"

cd "$HELPER_DIR"
export GOOS=darwin
export GOARCH=arm64

echo "==> Tidying Go dependencies for Gopeed v2.0.0 (commit 80049500b27232b39574ff95db58e17186cfaec4)..."
go mod tidy

echo "==> Building YunXGopeedHelper (darwin/arm64, min macOS 14.0)..."
if CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "$OUT_BIN" .; then
  echo "Built pure-Go YunXGopeedHelper (CGO_ENABLED=0)"
else
  echo "CGO_ENABLED=0 unavailable, falling back to CGO_ENABLED=1 with macOS 14.0 deployment target..."
  CGO_ENABLED=1 CGO_CFLAGS="-mmacosx-version-min=14.0" CGO_LDFLAGS="-mmacosx-version-min=14.0" \
    go build -trimpath -ldflags="-s -w" -o "$OUT_BIN" .
fi

chmod +x "$OUT_BIN"
file "$OUT_BIN"
ls -lh "$OUT_BIN"
