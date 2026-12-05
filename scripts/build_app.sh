#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/YunX.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
HELPERS_DIR="$CONTENTS_DIR/Helpers"
RES_DIR="$CONTENTS_DIR/Resources"
LICENSES_DIR="$RES_DIR/Licenses"

echo "==> 1. 构建 Go 磁力辅助引擎 YunXGopeedHelper (arm64)..."
bash "$ROOT_DIR/scripts/build_gopeed_helper.sh"

echo "==> 2. 从 Android 默认启动图标生成 macOS AppIcon.icns..."
bash "$ROOT_DIR/scripts/generate_app_icon.sh"

echo "==> 3. 编译 Release 原生可执行文件 YunXApp (arm64)..."
swift build --build-system native -c release --arch arm64
BIN_DIR="$(swift build --build-system native -c release --arch arm64 --show-bin-path)"
BIN_PATH="$BIN_DIR/YunXApp"

if [[ ! -x "$BIN_PATH" ]]; then
  echo "错误：未找到已编译二进制 $BIN_PATH" >&2
  exit 1
fi

echo "==> 4. 组装 YunX.app Bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$HELPERS_DIR" "$LICENSES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/YunXApp"
chmod +x "$MACOS_DIR/YunXApp"

cp "$ROOT_DIR/Helper/YunXGopeedHelper/YunXGopeedHelper" "$HELPERS_DIR/YunXGopeedHelper"
chmod +x "$HELPERS_DIR/YunXGopeedHelper"

cp "$BUILD_DIR/AppIcon.icns" "$RES_DIR/AppIcon.icns"
ditto "$BIN_DIR/YunXMacOS_YunXApp.bundle" "$RES_DIR/YunXMacOS_YunXApp.bundle"
cp "$ROOT_DIR/LICENSE" "$LICENSES_DIR/LICENSE"
cp "$ROOT_DIR/licenses/GPL-3.0-gopeed.txt" "$LICENSES_DIR/GPL-3.0-gopeed.txt"
cp "$ROOT_DIR/Resources/Info.plist.template" "$CONTENTS_DIR/Info.plist"

plutil -lint "$CONTENTS_DIR/Info.plist"

echo "==> 5. 代码签名（由内而外先签 Helper 再签 App Bundle）..."
IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Developer ID Application' | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Apple Development' | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="-"
fi

echo "使用签名身份: $IDENTITY"
if [[ "$IDENTITY" == "-" ]]; then
  codesign --force --sign - "$HELPERS_DIR/YunXGopeedHelper"
  codesign --force --sign - --entitlements "$ROOT_DIR/Resources/YunX.entitlements" "$APP_BUNDLE"
else
  codesign --force --sign "$IDENTITY" --options runtime --timestamp "$HELPERS_DIR/YunXGopeedHelper"
  codesign --force --sign "$IDENTITY" --options runtime --timestamp --entitlements "$ROOT_DIR/Resources/YunX.entitlements" "$APP_BUNDLE"
fi

codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  echo "==> 6. 提交 Apple Notarization 公证 ($NOTARY_PROFILE)..."
  NOTARY_ZIP="$BUILD_DIR/YunX-notarize.zip"
  rm -f "$NOTARY_ZIP"
  ditto -c -k --keepParent "$APP_BUNDLE" "$NOTARY_ZIP"
  xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP_BUNDLE"
  rm -f "$NOTARY_ZIP"
fi

echo "==> 构建与签名完成: $APP_BUNDLE"
