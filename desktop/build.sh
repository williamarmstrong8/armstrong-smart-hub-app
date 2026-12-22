#!/bin/zsh
# Builds Armstrong Hub.app (the Mac app) with swiftc and installs it in ~/Applications.
#   ./desktop/build.sh            build and install
#   ./desktop/build.sh --no-install
set -euo pipefail

here=${0:A:h}
out=$here/build
app="$out/Armstrong Hub.app"
art="$here/../Armstrong-Smart-Hub-App/Assets.xcassets"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

swiftc -O -parse-as-library -target arm64-apple-macos26.0 \
  -framework AppKit -framework SwiftUI -framework Charts -framework EventKit -framework Contacts -framework ServiceManagement -framework Carbon -framework AVFoundation -framework Speech -framework WebKit -lsqlite3 \
  "$here/ArmstrongHub.swift" "$here"/Notch/*.swift "$here"/Dashboard/*.swift -o "$app/Contents/MacOS/ArmstrongHub"

# The dashboard's background, the card art and the Pi boards (the last two shared with the iPhone app).
cp "$here/Resources/background.jpg" "$art"/Card*.imageset/Card*.png "$app/Contents/Resources/"
cp "$art/Pi4Board.imageset/pi4-board.png" "$app/Contents/Resources/Pi4Board.png"
cp "$art/Pi5Board.imageset/pi5-board.png" "$app/Contents/Resources/Pi5Board.png"

# The iPhone app's icon, as an .icns.
icon="$art/AppIcon.appiconset/AppIcon.png"
iconset=$out/AppIcon.iconset
rm -rf "$iconset" && mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z $size $size "$icon" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) "$icon" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Armstrong Hub</string>
  <key>CFBundleDisplayName</key><string>Armstrong Hub</string>
  <key>CFBundleIdentifier</key><string>com.williamarmstrong.hub.desktop</string>
  <key>CFBundleExecutable</key><string>ArmstrongHub</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <key>NSCalendarsFullAccessUsageDescription</key><string>The dashboard and the notch show what's on your calendar.</string>
  <key>NSContactsUsageDescription</key><string>Messages shows names and photos instead of phone numbers.</string>
  <key>NSMicrophoneUsageDescription</key><string>So you can speak to your agents. Your voice is turned into text on this Mac.</string>
  <key>NSAppleEventsUsageDescription</key><string>The dashboard sends your texts through Messages.</string>
</dict>
</plist>
PLIST

# Signed with the developer certificate when there is one, so macOS keeps the permissions you gave the app
# (Full Disk Access, Contacts, Calendar) across builds. Ad-hoc otherwise: it runs, but asks again.
identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --deep --sign "${identity:--}" "$app"

if [[ ${1:-} != --no-install ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/"Armstrong Hub.app"
  cp -R "$app" ~/Applications/
  echo "Installed ~/Applications/Armstrong Hub.app"
fi
