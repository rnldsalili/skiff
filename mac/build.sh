#!/bin/zsh
# Builds Skiff.app, for the Mac you control, and Skiff Remote.app, for the Mac you control it from. Both land next to this script.
set -euo pipefail
cd "${0:A:h}"
swift build --disable-keychain -c release # SwiftPM can hang on a Keychain prompt; nothing here needs a password

# bundle <name> <program> <identifier> <extra Info.plist lines>
bundle() {
  local app="$1.app"
  rm -rf "$app" && mkdir -p "$app"/Contents/{MacOS,Frameworks,Resources}
  cp Icon.icns "$app/Contents/Resources/"
  cp ".build/release/$2" "$app/Contents/MacOS/"
  cp -R .build/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64/WebRTC.framework "$app/Contents/Frameworks/"
  install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/$2"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$3</string>
  <key>CFBundleName</key><string>$1</string>
  <key>CFBundleIconFile</key><string>Icon</string>
  <key>CFBundleExecutable</key><string>$2</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  $4
</dict></plist>
PLIST
}

# Signed for this Mac only, so macOS asks for permissions again after each rebuild, and another Mac warns before opening it.
bundle Skiff Skiff dev.skiff.mac "<key>LSUIElement</key><true/>"
codesign --force --deep --sign - Skiff.app

bundle "Skiff Remote" SkiffRemote dev.skiff.remote ""
mkdir "Skiff Remote.app/Contents/Resources/terminal"
cp ../android/app/src/main/assets/* "Skiff Remote.app/Contents/Resources/terminal/"
codesign --force --deep --sign - "Skiff Remote.app"
echo "Built $PWD/Skiff.app and $PWD/Skiff Remote.app"
