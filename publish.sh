#!/bin/zsh
# Publishes Skiff on your Worker, so that other people can download it and make their own accounts. Run setup.sh first.
#   ./publish.sh 1.1    build version 1.1 for Mac and Android and put both on your Worker's page
set -euo pipefail
cd "${0:A:h}"
version="${1:-}"
[[ "$version" =~ '^[0-9]+(\.[0-9]+){1,2}$' ]] || { echo "Usage: ./publish.sh <version>, for example ./publish.sh 1.1"; exit 1; }
support="$HOME/Library/Application Support/Skiff"
keys="$support/release"
url=$(plutil -extract url raw "$support/config.json" 2>/dev/null) || { echo "Run ./setup.sh first."; exit 1; }
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
wrangler() { (cd worker && node_modules/.bin/wrangler "$@"); }
step() { print -P "\n%B$1%b"; }

step "1/4  Release keys"
if [[ ! -f "$keys/update.pem" ]]; then
  (umask 077; mkdir -p "$keys"; openssl ecparam -name prime256v1 -genkey -noout -out "$keys/update.pem")
fi
if [[ ! -f "$keys/android.keystore" ]]; then
  (umask 077; openssl rand -hex 24 > "$keys/android.password")
  "$JAVA_HOME/bin/keytool" -genkeypair -keystore "$keys/android.keystore" -alias skiff -keyalg RSA -keysize 4096 -validity 10950 \
    -dname "CN=Skiff" -storepass:file "$keys/android.password" -keypass:file "$keys/android.password"
  chmod 600 "$keys/android.keystore"
fi
echo "Back up $keys. Without these keys the people who installed Skiff can never get another update."

step "2/4  Mac and Android apps"
export SKIFF_SERVER="$url" SKIFF_VERSION="$version" SKIFF_BUILD=$(( $(date +%s) / 60 ))
export SKIFF_RELEASE_KEY=$(openssl ec -in "$keys/update.pem" -pubout -outform DER 2>/dev/null | tail -c 65 | base64)
export SKIFF_KEYSTORE="$keys/android.keystore" SKIFF_KEYSTORE_PASSWORD=$(<"$keys/android.password")
mac/build.sh
(cd android && ./gradlew -q :app:assembleRelease)

step "3/4  Download page"
files=worker/public/files
rm -rf "$files" && mkdir -p "$files"
ditto -c -k --keepParent mac/Skiff.app "$files/Skiff-$version.zip"
cp android/app/build/outputs/apk/release/app-release.apk "$files/Skiff-$version.apk"
# release <mac or android> <file name>
release() {
  local file="$files/$2"
  (( $(stat -f %z "$file") <= 26214400 )) || { echo "$2 is over 25 MB, the most Cloudflare serves as one file." >&2; return 1; }
  local hash=$(shasum -a 256 "$file" | cut -d' ' -f1)
  local signature=$(print -rn -- "skiff2|release|$1|$SKIFF_BUILD|$hash" | openssl dgst -sha256 -sign "$keys/update.pem" | base64)
  printf '"%s":{"build":%s,"version":"%s","url":"/files/%s","sha256":"%s","sig":"%s"}' "$1" "$SKIFF_BUILD" "$version" "$2" "$hash" "$signature"
}
mac=$(release mac "Skiff-$version.zip")
android=$(release android "Skiff-$version.apk")
print -r -- "{$mac,$android}" > worker/public/releases.json

step "4/4  Cloudflare"
if [[ "$(wrangler secret list)" != *'"SIGNUP"'* ]]; then
  cat <<TEXT
Publishing lets anyone with the link make an account on your Worker. You pay Cloudflare for what they use, mostly the relay:
\$0.05 per GB after the first 1,000 GB a month, and an hour of screen sharing can reach 18 GB. Turn on billing alerts in its dashboard.
Your name and the contact appear on the public privacy page.
TEXT
  read "operator?Name to show: "
  read "contact?Email or link where people can reach you: "
  read "hours?Relay hours per account per day [4]: "
  read "total?Relay hours per day for all accounts together [50]: "
  [[ -n "$operator" && -n "$contact" && "${hours:=4}" == <1-24> && "${total:=50}" == <1-> ]] || { echo "A name, a contact, 1 to 24 hours and a total are needed."; exit 1; }
  read "answer?Type open to let anyone sign up: "
  [[ "$answer" == open ]] || { echo "Nothing was published."; exit 1; }
  print -rn -- "$operator" | wrangler secret put OPERATOR
  print -rn -- "$contact" | wrangler secret put CONTACT
  print -rn -- "$hours" | wrangler secret put RELAY_HOURS_PER_DAY
  print -rn -- "$total" | wrangler secret put RELAY_HOURS_IN_TOTAL
  print -rn -- open | wrangler secret put SIGNUP
fi
wrangler deploy

cat <<TEXT

Skiff $version is at ${url/wss:/https:}
To close sign-up again: (cd worker && npx wrangler secret delete SIGNUP). Existing accounts keep working.
macOS warns people before they open it, because it is not notarized: they choose Open Anyway under System Settings > Privacy & Security.
TEXT
