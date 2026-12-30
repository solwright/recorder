#!/bin/bash
# Builds Recorder.app into build/. It only uses what's in this folder and what comes with Apple's tools, and nothing leaves your Mac.
set -euo pipefail
cd "$(dirname "$0")"
xcode-select -p >/dev/null 2>&1 || { echo "You need Apple's command line tools first. Run: xcode-select --install"; exit 1; }
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || { echo "Recorder needs macOS 14 or newer."; exit 1; }
A=build/Recorder.app; rm -rf "$A"; mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
cat > "$A/Contents/Info.plist" <<'X'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Recorder</string>
<key>CFBundleExecutable</key><string>Recorder</string>
<key>CFBundleIdentifier</key><string>io.github.solwright.recorder</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>Recorder</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSCameraUsageDescription</key><string>To film you. It all stays on this Mac.</string>
<key>NSMicrophoneUsageDescription</key><string>To record your voice and move the words on when you pause.</string>
<key>NSCameraReactionEffectGesturesEnabledDefault</key><false/>
</dict></plist>
X
cp icon/Recorder.icns sample.json "$A/Contents/Resources/"
swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos14.0" Sources/*.swift -o "$A/Contents/MacOS/Recorder"
codesign --force --sign - "$A"
echo "Built. Drag build/Recorder.app into Applications, or open it from here: open build/Recorder.app"
