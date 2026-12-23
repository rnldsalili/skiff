#!/bin/zsh
# Sets up Skiff on this Mac, on Cloudflare and on an Android device connected by USB. Safe to run again.
#   ./setup.sh             set up or update everything
#   ./setup.sh --new-code  also replace the pairing, which locks out every device paired before (use this if one is lost)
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

step "2/4  Pairing"
if [[ "${1:-}" == --new-code || ! -f "$config" ]]; then secret=$(openssl rand -base64 32); else secret=$(plutil -extract secret raw "$config"); fi
hex=$(print -rn -- "$secret" | base64 -d | xxd -p -c 64)
room=$(printf room | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$hex" | awk '{print $NF}')
print -rn -- "$room" | wrangler secret put ROOM
mkdir -p "${config:h}"
(umask 077; printf '{"url":"%s","secret":"%s"}\n' "${url/https:/wss:}" "$secret" > "$config.new")
mv "$config.new" "$config"

if [[ "$(wrangler secret list)" != *TURN_KEY_TOKEN* ]]; then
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

step "3/4  Mac apps"
mac/build.sh
osascript -e 'quit app id "dev.skiff.mac"' 2>/dev/null || true
rm -rf /Applications/Skiff.app
cp -R mac/Skiff.app /Applications/
open /Applications/Skiff.app

step "4/4  Android app"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
(cd android && ./gradlew -q :app:assembleRelease)
apk=android/app/build/outputs/apk/release/app-release.apk
adb="$ANDROID_HOME/platform-tools/adb"
if "$adb" -d get-state >/dev/null 2>&1; then "$adb" -d install -r "$apk"
else echo "No Android device found over USB. Connect one with USB debugging on and run this again, or copy $PWD/$apk to it."; fi

cat <<'TEXT'

Done. Now:
  1. Allow Skiff under Accessibility and Screen Recording when macOS asks, then quit and reopen Skiff.
  2. Click the sailboat in the menu bar and choose Pair a Device.
  3. Open Skiff on your phone or tablet and scan the code.
     To use another Mac instead, copy "mac/Skiff Remote.app" to it, open it and paste the code.
TEXT
