#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/YunX.app"
DMG_STAGING="$BUILD_DIR/dmg_staging"

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "==> 未检测到 build/YunX.app，先执行 build_app.sh..."
  bash "$ROOT_DIR/scripts/build_app.sh"
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")"
OUT_DMG="$BUILD_DIR/YunX-$VERSION-macOS-arm64.dmg"

echo "==> 组装 DMG Staging 目录..."
rm -rf "$DMG_STAGING" "$OUT_DMG"
mkdir -p "$DMG_STAGING"
ditto "$APP_BUNDLE" "$DMG_STAGING/YunX.app"
ln -s /Applications "$DMG_STAGING/Applications"

echo "==> 生成压缩 UDZO DMG ($OUT_DMG)..."
hdiutil create -volname "YunX" \
  -srcfolder "$DMG_STAGING" \
  -ov -format UDZO "$OUT_DMG"

rm -rf "$DMG_STAGING"

IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Developer ID Application' | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi
if [[ -n "$IDENTITY" && "$IDENTITY" != "-" ]]; then
  echo "==> 为 DMG 镜像签名 ($IDENTITY)..."
  codesign --force --sign "$IDENTITY" --timestamp "$OUT_DMG"
fi

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  echo "==> 提交 DMG 进行公证与 Stapling ($NOTARY_PROFILE)..."
  xcrun notarytool submit "$OUT_DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$OUT_DMG"
fi

ls -lh "$OUT_DMG"
echo "==> DMG 打包完成: $OUT_DMG"
