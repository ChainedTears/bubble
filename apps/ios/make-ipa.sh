#!/bin/sh
# Builds build/Bubble.ipa, unsigned: AltStore signs it with your Apple ID.
set -e
cd "$(dirname "$0")"
OUT="$(cd ../.. && pwd)/build"
xcodebuild -quiet -project Bubble.xcodeproj -scheme Bubble -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$OUT/ios" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir "$STAGE/Payload"
cp -R "$OUT/ios/Build/Products/Release-iphoneos/Bubble.app" "$STAGE/Payload/"
rm -f "$OUT/Bubble.ipa"
(cd "$STAGE" && zip -qry "$OUT/Bubble.ipa" Payload)
echo "$OUT/Bubble.ipa"
