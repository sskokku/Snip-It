#!/bin/sh
# Builds "dist/Snip It.app". Needs Xcode or its command line tools.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --product SnipIt
app="dist/Snip It.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/SnipIt" "$app/Contents/MacOS/SnipIt"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Snip It</string>
  <key>CFBundleDisplayName</key><string>Snip It</string>
  <key>CFBundleIdentifier</key><string>local.snipit.app</string>
  <key>CFBundleExecutable</key><string>SnipIt</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
echo "Built $PWD/$app"
