#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_BUNDLE="$ROOT/CrackCrew.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

cd "$ROOT"

echo "==> Building CrackCrew (release, arm64)..."
swift build -c release

BIN_PATH="$ROOT/.build/release/GlassCrew"
if [ ! -f "$BIN_PATH" ]; then
    echo "Error: Binary not found at $BIN_PATH"
    exit 1
fi

echo "==> Assembling CrackCrew.app bundle..."
rm -rf "$APP_BUNDLE" "$ROOT/GlassCrew.app"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR/ModelIcons" "$RESOURCES_DIR/Community"
cp "$BIN_PATH" "$MACOS_DIR/CrackCrew"
chmod +x "$MACOS_DIR/CrackCrew"
if [ -d "$ROOT/Resources/ModelIcons" ]; then
    cp "$ROOT/Resources/ModelIcons/"*.png "$RESOURCES_DIR/ModelIcons/"
fi
if [ -d "$ROOT/Resources/Community" ]; then
    cp "$ROOT/Resources/Community/"*.png "$RESOURCES_DIR/Community/"
fi

echo "==> Generating Frosted Jelly-Glass Cracker AppIcon.icns..."
ICONSET="$ROOT/.build/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
swift "$ROOT/scripts/make_icon.swift" "$ROOT/.build/icon_1024.png"

for sz in 16 32 128 256 512; do
    sips -z $sz $sz "$ROOT/.build/icon_1024.png" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z $sz2 $sz2 "$ROOT/.build/icon_1024.png" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RESOURCES_DIR/AppIcon.icns"

cat > "$CONTENTS/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>CrackCrew</string>
    <key>CFBundleDisplayName</key>
    <string>CrackCrew</string>
    <key>CFBundleIdentifier</key>
    <string>com.cracker.crackcrew</string>
    <key>CFBundleVersion</key>
    <string>13</string>
    <key>CFBundleShortVersionString</key>
    <string>0.6.6</string>
    <key>CFBundleExecutable</key>
    <string>CrackCrew</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

echo "==> Ad-hoc signing CrackCrew.app..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Done! App bundle ready at: $APP_BUNDLE"
