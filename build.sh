#!/bin/zsh
# Builds "Sessions Board.app" next to this script. Needs Xcode command line tools (swiftc).
# Install: drag the .app into /Applications (or ~/Applications) and add it to Login Items.
set -euo pipefail
cd "${0:A:h}"
APP="Sessions Board.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target "$(uname -m)-apple-macos13.0" -o "$APP/Contents/MacOS/SessionsBoard" main.swift Reader.swift ChatIndex.swift Processes.swift Search.swift TopicReader.swift AgentTrace.swift -framework Cocoa -framework WebKit
cp index.html "$APP/Contents/Resources/"
cp icon/AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Sessions Board</string>
  <key>CFBundleDisplayName</key><string>Sessions Board</string>
  <key>CFBundleIdentifier</key><string>local.sessions-board</string>
  <key>CFBundleExecutable</key><string>SessionsBoard</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null
echo "built: $PWD/$APP"
