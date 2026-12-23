#!/bin/zsh
# Sets up Skiff on this Mac, on Cloudflare and on an Android device connected by USB. Safe to run again, which updates everything.
set -euo pipefail
cd "${0:A:h}"
config="$HOME/Library/Application Support/Skiff/config.json"
wrangler() { (cd worker && node_modules/.bin/wrangler "$@"); }
step() { print -P "\n%B$1%b"; }

step "1/4  Cloudflare"
(cd worker && npm ci --no-fund --no-audit --silent)
[[ "$(wrangler whoami)" == *"Account ID"* ]] || wrangler login
log=$(wrangler deploy | tee /dev/stderr)
url=$(print -r -- "$log" | grep -oE 'https://[a-zA-Z0-9.-]+\.workers\.dev' | head -1)
[[ -n "$url" ]] || { echo "Couldn't find the Worker's address in Wrangler's answer above."; exit 1; }

step "2/4  Your key to it"
# Only a Mac with this secret can start a new group of devices on your Worker.
secret=$(plutil -extract setup raw "$config" 2>/dev/null) || secret=$(openssl rand -hex 32)
print -rn -- "$secret" | wrangler secret put SETUP
mkdir -p "${config:h}"
(umask 077; printf '{"url":"%s","setup":"%s"}\n' "${url/https:/wss:}" "$secret" > "$config.new")
mv "$config.new" "$config"

secrets=$(wrangler secret list)
if [[ "$secrets" == *'"ROOM"'* ]]; then print y | wrangler secret delete ROOM; fi # from the time when all devices shared one secret
if [[ "$secrets" != *TURN_KEY_TOKEN* ]]; then
  cat <<'TEXT'

The relay is used when a mobile network blocks direct connections. To turn it on, open
https://dash.cloudflare.com/?to=/:account/realtime/turn, create a TURN key and paste its ID and secret here.
Press Return to skip. You can run this script again later.
TEXT
  read "id?TURN key ID: "
  if [[ -n "$id" ]]; then
    read -s "token?TURN key secret (hidden): "; echo
    print -rn -- "$id" | wrangler secret put TURN_KEY_ID
    print -rn -- "$token" | wrangler secret put TURN_KEY_TOKEN
  fi
fi

step "3/4  Mac app"
mac/build.sh
for id in app.skiff.mac dev.skiff.mac; do osascript -e "quit app id \"$id\"" 2>/dev/null || true; done # the second is the ID it had before
rm -rf /Applications/Skiff.app
cp -R mac/Skiff.app /Applications/
open /Applications/Skiff.app

step "4/4  Android app"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
(cd android && ./gradlew -q :app:assembleRelease)
apk=android/app/build/outputs/apk/release/app-release.apk
adb="$ANDROID_HOME/platform-tools/adb"
if "$adb" -d get-state >/dev/null 2>&1; then
  "$adb" -d install -r "$apk"
  if [[ "$("$adb" -d shell pm list packages dev.skiff)" == *dev.skiff* ]]; then echo "The old Skiff is still on this device under its former ID. Uninstall it there: the new one doesn't need it."; fi
else echo "No Android device found over USB. Connect one with USB debugging on and run this again, or copy $PWD/$apk to it."; fi

cat <<'TEXT'

Done. Now click the sailboat in the menu bar:
  1. Turn on Allow This Mac to Be Controlled. Allow Skiff under Accessibility and Screen Recording when macOS asks, then quit and reopen Skiff.
  2. Choose Pair a Device and scan the code with Skiff on your phone or tablet.
     To use another Mac, copy "mac/Skiff.app" to it, choose Control Another Mac there and paste the code.
TEXT
