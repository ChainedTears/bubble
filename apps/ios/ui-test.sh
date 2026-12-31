#!/bin/sh
# Runs the UI tests on the iPhone Duo simulator; screenshots go to build/shots.
cd "$(dirname "$0")"
OUT="$(cd ../.. && pwd)/build"
rm -rf "$OUT/ui.xcresult" "$OUT/shots"
xcodebuild -project Bubble.xcodeproj -scheme Bubble -destination 'platform=iOS Simulator,name=iPhone Duo' \
    -derivedDataPath "$OUT/ios" -resultBundlePath "$OUT/ui.xcresult" test "$@" > "$OUT/ui.log" 2>&1
code=$?
grep -E "error:|FOLD|passed|failed" "$OUT/ui.log" | cut -c1-240 | sort -u
xcrun xcresulttool export attachments --path "$OUT/ui.xcresult" --output-path "$OUT/shots" >/dev/null 2>&1
python3 -I - "$OUT/shots" <<'PY'
import json, shutil, sys
d = sys.argv[1]
for t in json.load(open(d + "/manifest.json")):
    for a in t["attachments"]:
        n = a.get("suggestedHumanReadableName", "").split("_")[0]
        if n.startswith(("practice-", "list-", "session-")):
            shutil.copy(f"{d}/{a['exportedFileName']}", f"{d}/{n}.png")
PY
exit $code
