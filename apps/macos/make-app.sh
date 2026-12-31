#!/bin/sh
# Builds build/Bubble.app. It is signed with a certificate made on this Mac, so
# that macOS keeps the app's permissions when it is rebuilt.
set -e
cd "$(dirname "$0")"
OUT="$(cd ../.. && pwd)/build/Bubble.app"
KEYS="$HOME/Library/Application Support/Bubble/signing"
CHAIN="$KEYS/bubble.keychain-db"
if [ ! -f "$CHAIN" ]; then
    mkdir -p "$KEYS"; chmod 700 "$KEYS"
    T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
    openssl rand -hex 24 > "$KEYS/password"; chmod 600 "$KEYS/password"
    P="$(cat "$KEYS/password")"
    printf '[req]\ndistinguished_name=d\nx509_extensions=x\nprompt=no\n[d]\nCN=Bubble Local Signing\n[x]\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\nbasicConstraints=critical,CA:false\n' > "$T/c.cnf"
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$T/c.cnf" -keyout "$T/k.pem" -out "$T/c.pem" 2>/dev/null
    /usr/bin/openssl pkcs12 -export -inkey "$T/k.pem" -in "$T/c.pem" -out "$T/c.p12" -passout "pass:$P"
    security create-keychain -p "$P" "$CHAIN"
    security import "$T/c.p12" -k "$CHAIN" -P "$P" -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple: -s -k "$P" "$CHAIN" >/dev/null
fi
security unlock-keychain -p "$(cat "$KEYS/password")" "$CHAIN"
HASH="$(security find-certificate -c "Bubble Local Signing" -Z "$CHAIN" | sed -n 's/^SHA-1 hash: //p')"
LOG="$(mktemp)"
swift build -c release > "$LOG" 2>&1 || { grep "error:" "$LOG"; exit 1; }
grep "warning:" "$LOG" || true
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/BubbleHost" "$OUT/Contents/MacOS/Bubble"
cp Info.plist "$OUT/Contents/"
cp Resources/* "$OUT/Contents/Resources/"
# codesign only finds keys in the search list, so Bubble's keychain is on it
# just for this step.
security list-keychains -d user | sed 's/^ *"//; s/"$//' > "$KEYS/before"
restore() { tr '\n' '\0' < "$KEYS/before" | xargs -0 security list-keychains -d user -s; }
trap restore EXIT
{ printf '%s\n' "$CHAIN"; grep -vxF "$CHAIN" "$KEYS/before"; } | tr '\n' '\0' | xargs -0 security list-keychains -d user -s
codesign --force --keychain "$CHAIN" --sign "$HASH" --identifier personal.bubble.host "$OUT"
codesign --verify --strict "$OUT" && codesign -d -r- "$OUT" 2>&1 | grep designated
