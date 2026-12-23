#!/bin/zsh
# Builds Skiff.app next to this script.
# publish.sh also sets SKIFF_SERVER, SKIFF_RELEASE_KEY, SKIFF_VERSION and SKIFF_BUILD, which make a build that can sign in and update itself.
set -euo pipefail
cd "${0:A:h}"
build=(swift build --disable-keychain -c release --product Skiff) # SwiftPM can hang on a Keychain prompt; nothing here needs a password
if [[ -n "${SKIFF_SERVER:-}" ]]; then build+=(--arch arm64 --arch x86_64); fi # other people may have Intel Macs
"${build[@]}"

app=Skiff.app
rm -rf $app && mkdir -p $app/Contents/{MacOS,Frameworks,Resources/terminal}
cp Icon.icns $app/Contents/Resources/
cp ../android/app/src/main/assets/* $app/Contents/Resources/terminal/
cp "$("${build[@]}" --show-bin-path)/Skiff" $app/Contents/MacOS/
cp -R .build/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64/WebRTC.framework $app/Contents/Frameworks/
install_name_tool -add_rpath @executable_path/../Frameworks $app/Contents/MacOS/Skiff
cat > $app/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>app.skiff.mac</string>
  <key>CFBundleName</key><string>Skiff</string>
  <key>CFBundleIconFile</key><string>Icon</string>
  <key>CFBundleExecutable</key><string>Skiff</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${SKIFF_VERSION:-1.0}</string>
  <key>CFBundleVersion</key><string>${SKIFF_BUILD:-1}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
if [[ -n "${SKIFF_SERVER:-}" ]]; then
  plutil -insert SkiffServer -string "$SKIFF_SERVER" $app/Contents/Info.plist
  plutil -insert SkiffReleaseKey -string "$SKIFF_RELEASE_KEY" $app/Contents/Info.plist
fi

# Signed for this Mac only, so macOS asks for permissions again after each rebuild, and another Mac warns before opening it.
# The hardened runtime keeps other software from loading its code into Skiff. WebRTC needs the exception in Skiff.entitlements, because nothing here is signed by a team.
codesign --force --deep --options runtime --entitlements Skiff.entitlements --sign - $app
echo "Built $PWD/$app"
