#!/bin/bash
# Builds Snap.app from Sources/. Needs the Xcode Command Line Tools.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/Snap.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "compiling..."
# Pin the deployment target: the toolchain's default is newer than the OS here,
# which makes LaunchServices refuse to open the app (-10825).
TARGET="$(uname -m)-apple-macosx13.0"
swiftc -O -swift-version 5 -target "$TARGET" "$DIR/Sources/main.swift" \
  -o "$APP/Contents/MacOS/Snap" \
  -framework AppKit -framework Carbon -framework ServiceManagement

cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
# Sign with a self-made certificate kept in .signing/ rather than ad hoc. An ad-hoc signature
# changes with every build, and macOS then silently drops the Accessibility permission.
SIGN="$DIR/.signing"
KEYCHAIN="$SIGN/snap.keychain-db"
IDENTITY="Snap Local Signing"
if [ ! -f "$KEYCHAIN" ]; then
  echo "creating signing certificate..."
  mkdir -p "$SIGN"
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$IDENTITY" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$SIGN/key.pem" -out "$SIGN/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$SIGN/key.pem" -in "$SIGN/cert.pem" -out "$SIGN/id.p12" -passout pass:snap
  security create-keychain -p snap "$KEYCHAIN"
  security set-keychain-settings "$KEYCHAIN"   # no auto-lock
  security import "$SIGN/id.p12" -k "$KEYCHAIN" -P snap -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple: -s -k snap "$KEYCHAIN" >/dev/null
  rm "$SIGN/key.pem" "$SIGN/id.p12"
fi
security unlock-keychain -p snap "$KEYCHAIN"
codesign --force --keychain "$KEYCHAIN" --sign "$IDENTITY" "$APP"
echo "built $APP"
