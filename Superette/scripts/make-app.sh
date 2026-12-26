#!/bin/sh
# Build Superette.app (release) into Superette/build/.
set -e
cd "$(dirname "$0")/.."
swift build -c release --product Superette
APP=build/Superette.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
# SwiftPM marks the app as built for the oldest macOS it runs on, which gives it that system's
# look; mark it with the SDK it is really built with (it still runs on macOS 15)
vtool -set-build-version macos 15.0 "$(xcrun --sdk macosx --show-sdk-version)" -replace \
  -output "$APP/Contents/MacOS/Superette" .build/release/Superette
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Superette</string>
  <key>CFBundleIdentifier</key><string>io.github.valentinvdb.superette</string>
  <key>CFBundleExecutable</key><string>Superette</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "$PWD/$APP"
