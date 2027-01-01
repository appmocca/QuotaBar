#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.cargo/bin:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJ_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TARGET_DIR="${CARGO_TARGET_DIR:-$HOME/.cache/quotabar-target}"
export CARGO_TARGET_DIR="$TARGET_DIR"
APP_DIR="${OUTPUT_APP_DIR:-/Applications/QuotaBar.app}"
APP_VERSION="${APP_VERSION:-$(awk -F'"' '/^version = / {print $2; exit}' "$PROJ_DIR/Cargo.toml")}"
if [ -z "$APP_VERSION" ]; then
  APP_VERSION="0.3.3"
fi

echo "==> [1/4] Building Rust engine (quotabar-core, release)..."
cd "$PROJ_DIR"
cargo build --release

CORE_BIN="$TARGET_DIR/release/quotabar-core"
if [ ! -x "$CORE_BIN" ]; then
  echo "ERROR: Built core binary missing at $CORE_BIN" >&2
  exit 1
fi

echo "==> [2/4] Building native SwiftUI/AppKit UI (QuotaBar v${APP_VERSION}, -O)..."
mkdir -p "$TARGET_DIR/swift"
SWIFT_BIN="$TARGET_DIR/swift/QuotaBar"
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 \
  -parse-as-library \
  -framework AppKit \
  -framework SwiftUI \
  -framework Combine \
  -framework QuartzCore \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework CoreVideo \
  "$PROJ_DIR/swift-ui/Models.swift" \
  "$PROJ_DIR/swift-ui/L10n.swift" \
  "$PROJ_DIR/swift-ui/Theme.swift" \
  "$PROJ_DIR/swift-ui/QuotaStore.swift" \
  "$PROJ_DIR/swift-ui/AutoUpdater.swift" \
  "$PROJ_DIR/swift-ui/PanelMotion.swift" \
  "$PROJ_DIR/swift-ui/PopoverView.swift" \
  "$PROJ_DIR/swift-ui/SettingsView.swift" \
  "$PROJ_DIR/swift-ui/StatusBarController.swift" \
  "$PROJ_DIR/swift-ui/E2EHarness.swift" \
  "$PROJ_DIR/swift-ui/main.swift" \
  -o "$SWIFT_BIN"

echo "==> [3/4] Generating Retina AppIcon.icns..."
ICONSET_DIR="$TARGET_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

python3 - "$TARGET_DIR/app_icon_512.png" << 'PYEOF'
import sys, math, struct, zlib

out_path = sys.argv[1]
N = 512

def sdf_round_box(px, py, bx, by, r):
    qx = px - (bx - r)
    qy = py - (by - r)
    mx = max(qx, 0.0)
    my = max(qy, 0.0)
    return math.hypot(mx, my) + min(max(qx, qy), 0.0) - r

raw = bytearray()
for y in range(N):
    raw.append(0)
    for x in range(N):
        cx = x + 0.5
        cy = y + 0.5
        d = sdf_round_box(abs(cx - N/2), abs(cy - N/2), 210.0, 210.0, 96.0)
        alpha = max(0.0, min(1.0, 0.5 - d))
        if alpha <= 0.0:
            raw.extend((0, 0, 0, 0))
            continue

        # Rich charcoal -> obsidian gradient with subtle lavender glow
        t = y / N
        r_c = int(28 - 10 * t)
        g_c = int(28 - 11 * t)
        b_c = int(34 - 8 * t)

        gd = math.hypot(cx - N*0.72, cy - N*0.26) / 260.0
        if gd < 1.0:
            glow = (1.0 - gd) ** 2 * 0.42
            r_c = int(min(255, r_c + 117 * glow))
            g_c = int(min(255, g_c + 71 * glow))
            b_c = int(min(255, b_c + 224 * glow))

        bars = [
            (sdf_round_box(abs(cx - 172.0), abs(cy - 304.0), 26.0, 74.0, 26.0), (222, 208, 255)),
            (sdf_round_box(abs(cx - 256.0), abs(cy - 256.0), 26.0, 122.0, 26.0), (245, 245, 247)),
            (sdf_round_box(abs(cx - 340.0), abs(cy - 284.0), 26.0, 94.0, 26.0), (158, 127, 249)),
        ]
        for bd, col in bars:
            ba = max(0.0, min(1.0, 0.5 - bd))
            if ba > 0.0:
                r_c = int(r_c * (1 - ba) + col[0] * ba)
                g_c = int(g_c * (1 - ba) + col[1] * ba)
                b_c = int(b_c * (1 - ba) + col[2] * ba)

        if -2.5 < d < 0.0:
            rim = 0.16
            r_c = int(min(255, r_c + 255 * rim))
            g_c = int(min(255, g_c + 255 * rim))
            b_c = int(min(255, b_c + 255 * rim))

        raw.extend((r_c, g_c, b_c, int(alpha * 255)))

def chunk(ctype, data):
    return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", zlib.crc32(ctype + data) & 0xffffffff)

ihdr = struct.pack(">IIBBBBB", N, N, 8, 6, 0, 0, 0)
idat = zlib.compress(bytes(raw), 6)
with open(out_path, "wb") as f:
    f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b""))
PYEOF

for sz in 16 32 128 256 512; do
  sips -z $sz $sz "$TARGET_DIR/app_icon_512.png" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z $sz2 $sz2 "$TARGET_DIR/app_icon_512.png" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET_DIR" -o "$TARGET_DIR/AppIcon.icns"

echo "==> [4/4] Installing & signing $APP_DIR..."
pkill -x QuotaBar 2>/dev/null || true
sleep 0.3
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$SWIFT_BIN" "$APP_DIR/Contents/MacOS/QuotaBar"
cp "$CORE_BIN" "$APP_DIR/Contents/MacOS/quotabar-core"
chmod +x "$APP_DIR/Contents/MacOS/QuotaBar" "$APP_DIR/Contents/MacOS/quotabar-core"
cp "$TARGET_DIR/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

cat > "$APP_DIR/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>QuotaBar</string>
    <key>CFBundleDisplayName</key>
    <string>QuotaBar</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.appmocca.quotabar</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleExecutable</key>
    <string>QuotaBar</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP_DIR/Contents/MacOS/quotabar-core"
codesign --force --deep --sign - "$APP_DIR"

echo "==> Done! Bundle sizes:"
ls -lh "$APP_DIR/Contents/MacOS/QuotaBar" "$APP_DIR/Contents/MacOS/quotabar-core"
du -sh "$APP_DIR"
