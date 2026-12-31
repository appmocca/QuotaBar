#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJ_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RELEASE_DIR="${RELEASE_OUT_DIR:-/tmp/quotabar-release}"
APP_VERSION="${APP_VERSION:-$(awk -F'"' '/^version = / {print $2; exit}' "$PROJ_DIR/Cargo.toml")}"
ZIP_NAME="QuotaBar-macos-arm64.zip"

mkdir -p "$RELEASE_DIR"
STAGE_APP="$RELEASE_DIR/QuotaBar.app"

echo "==> Packaging QuotaBar v${APP_VERSION} into $RELEASE_DIR/$ZIP_NAME"
OUTPUT_APP_DIR="$STAGE_APP" APP_VERSION="$APP_VERSION" "$SCRIPT_DIR/bundle_app.sh"

cd "$RELEASE_DIR"
rm -f "$ZIP_NAME" "${ZIP_NAME}.sha256"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "QuotaBar.app" "$ZIP_NAME"
shasum -a 256 "$ZIP_NAME" > "${ZIP_NAME}.sha256"

echo "==> Release artifacts ready:"
ls -lh "$RELEASE_DIR/$ZIP_NAME" "$RELEASE_DIR/${ZIP_NAME}.sha256"
cat "$RELEASE_DIR/${ZIP_NAME}.sha256"
