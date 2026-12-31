#!/usr/bin/env bash
set -euo pipefail

REPO="appmocca/QuotaBar"
ZIP_NAME="QuotaBar-macos-arm64.zip"
SHA_NAME="${ZIP_NAME}.sha256"
BASE_URL="https://github.com/${REPO}/releases/latest/download"

if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
  echo "QuotaBar currently supports macOS Apple Silicon (arm64)." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/quotabar-install.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Downloading latest QuotaBar release from github.com/${REPO}..."
curl -fL --retry 3 --connect-timeout 15 "${BASE_URL}/${ZIP_NAME}" -o "${TMP_DIR}/${ZIP_NAME}"

if curl -fsSL --retry 2 --connect-timeout 10 "${BASE_URL}/${SHA_NAME}" -o "${TMP_DIR}/${SHA_NAME}"; then
  echo "==> Verifying SHA-256 checksum..."
  EXPECTED="$(awk '{print tolower($1)}' "${TMP_DIR}/${SHA_NAME}" | head -n 1)"
  ACTUAL="$(shasum -a 256 "${TMP_DIR}/${ZIP_NAME}" | awk '{print tolower($1)}')"
  if [ -n "$EXPECTED" ] && [ "$EXPECTED" != "$ACTUAL" ]; then
    echo "ERROR: Checksum mismatch (expected $EXPECTED, got $ACTUAL)" >&2
    exit 1
  fi
fi

echo "==> Extracting QuotaBar.app..."
/usr/bin/ditto -x -k "${TMP_DIR}/${ZIP_NAME}" "${TMP_DIR}/extracted"
STAGED_APP="${TMP_DIR}/extracted/QuotaBar.app"

if [ ! -x "${STAGED_APP}/Contents/MacOS/QuotaBar" ] || [ ! -x "${STAGED_APP}/Contents/MacOS/quotabar-core" ]; then
  echo "ERROR: Downloaded archive is incomplete." >&2
  exit 1
fi

/usr/bin/xattr -cr "${STAGED_APP}" || true

INSTALL_ROOT="/Applications"
if [ ! -w "$INSTALL_ROOT" ]; then
  INSTALL_ROOT="$HOME/Applications"
  mkdir -p "$INSTALL_ROOT"
fi
TARGET_APP="${INSTALL_ROOT}/QuotaBar.app"

if pgrep -x QuotaBar >/dev/null 2>&1; then
  echo "==> Closing running QuotaBar instance..."
  pkill -x QuotaBar || true
  for _ in $(seq 1 30); do
    pgrep -x QuotaBar >/dev/null 2>&1 || break
    sleep 0.1
  done
fi

echo "==> Installing to ${TARGET_APP}..."
rm -rf "${TARGET_APP}.bak"
if [ -d "$TARGET_APP" ]; then
  mv "$TARGET_APP" "${TARGET_APP}.bak"
fi
mv "$STAGED_APP" "$TARGET_APP"
rm -rf "${TARGET_APP}.bak"

# Remove legacy LaunchAgent filename if present so autostart stays clean.
echo "==> Refreshing AI quota & local usage snapshot..."
"${TARGET_APP}/Contents/MacOS/quotabar-core" >/dev/null 2>&1 || true

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${TARGET_APP}/Contents/Info.plist" 2>/dev/null || echo 'latest')"
echo "==> Starting QuotaBar v${VERSION} in background..."
/usr/bin/open -g -a "$TARGET_APP"

echo "Done! QuotaBar v${VERSION} is installed and running in your menu bar."
