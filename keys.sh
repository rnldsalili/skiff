#!/bin/zsh
# Makes the signing keys that are missing. It never changes one that is there.
set -euo pipefail
keys="$HOME/Library/Application Support/Skiff/release"
umask 077
mkdir -p "$keys"

if [[ ! -f "$keys/mac.pem" ]]; then
  # macOS ties permissions to this exact certificate, so it lasts 30 years.
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 10950 -subj /CN=Skiff -keyout "$keys/mac.key.new" -out "$keys/mac.crt.new" \
    -addext keyUsage=critical,digitalSignature -addext extendedKeyUsage=critical,codeSigning 2>/dev/null
  cat "$keys/mac.key.new" "$keys/mac.crt.new" > "$keys/mac.pem.new"
  mv "$keys/mac.pem.new" "$keys/mac.pem"
  rm "$keys/mac.key.new" "$keys/mac.crt.new"
fi
if [[ "${1:-}" == mac ]]; then exit; fi

if [[ ! -f "$keys/update.pem" ]]; then openssl ecparam -name prime256v1 -genkey -noout -out "$keys/update.pem"; fi
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
keytool() { "$JAVA_HOME/bin/keytool" "$@" -keystore "$keys/android.keystore" -alias skiff -storepass:file "$keys/android.password"; }
if [[ ! -f "$keys/android.id" ]]; then
  # Google lets one developer have each ID. People who installed an earlier release can only update under the old one.
  if [[ -f "$keys/android.keystore" ]]; then echo app.skiff; else echo "app.skiff.x$(openssl rand -hex 4)"; fi > "$keys/android.id"
fi
if [[ ! -f "$keys/android.keystore" ]]; then
  openssl rand -hex 24 > "$keys/android.password"
  keytool -genkeypair -keyalg RSA -keysize 4096 -validity 10950 -dname "CN=Skiff" -keypass:file "$keys/android.password"
fi

cat <<TEXT
Back up $keys. Without these keys the people who installed Skiff can never get another update.
To register the Android app with Google (https://developer.android.com/developer-verification), enter:
  Package name:         $(<"$keys/android.id")
  SHA-256 fingerprint:  $(keytool -list -v 2>/dev/null | sed -n 's/^.*SHA256: //p' | head -1)
TEXT
