#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
mkdir -p artifacts
out="$(mktemp -d "$PWD/artifacts/ipad.XXXXXX")"
project=(xcodebuild -project PlusOne.xcodeproj -scheme PlusOne)

xcodebuild -version | tee "$out/xcode-version.log"
"${project[@]}" -list | tee "$out/project.log"
"${project[@]}" -showdestinations | tee "$out/destinations.log"
xcrun simctl list devices booted -j > "$out/booted.json"
xcrun simctl list devices available -j > "$out/simulators.json"
xcrun --sdk iphonesimulator --show-sdk-version | tee "$out/simulator-sdk.log"

udid="$(python3 - "$out" <<'PY'
import json
import re
import sys
from pathlib import Path

output = Path(sys.argv[1])
destinations = (output / "destinations.log").read_text().split("Ineligible destinations")[0]
eligible = set(re.findall(r"\bid:\s*([A-Fa-f0-9-]{36})", destinations))
devices = json.loads((output / "simulators.json").read_text())["devices"]
booted = json.loads((output / "booted.json").read_text())["devices"]
booted_ids = {device["udid"] for runtime in booted.values() for device in runtime}
sdk = tuple(int(part) for part in (output / "simulator-sdk.log").read_text().strip().split("."))
ipads = [
    (tuple(int(part) for part in runtime.rsplit("iOS-", 1)[1].split("-")), device)
    for runtime, entries in devices.items() if "iOS-" in runtime
    for device in entries
    if device["name"].startswith("iPad")
]
listed = [item for item in ipads if item[1]["udid"] in eligible]
compatible = listed or [item for item in ipads if item[0] == sdk]
if not compatible:
    sys.exit("No available iPad for the PlusOne scheme or installed SDK")
if not listed:
    print("Using an iPad whose runtime matches the simulator SDK", file=sys.stderr)
_, selected = max(compatible, key=lambda item: (
    item[1]["name"] == "iPad (A16)", item[1]["udid"] in booted_ids,
    item[0], item[1]["name"], item[1]["udid"]
))
print(selected["udid"])
PY
)"

echo "iPad simulator: $udid"
xcrun simctl bootstatus "$udid" -b | tee "$out/boot.log"

status=0
"${project[@]}" test -configuration Debug \
    -sdk iphonesimulator \
    -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$PWD/DerivedData" \
    ONLY_ACTIVE_ARCH=YES \
    -parallel-testing-enabled NO \
    -resultBundlePath "$out/PlusOne.xcresult" \
    2>&1 | tee "$out/xcodebuild.log" || status=$?

if [[ -d "$out/PlusOne.xcresult" ]]; then
    xcrun xcresulttool get test-results summary --path "$out/PlusOne.xcresult" \
        > "$out/test-summary.json" || echo "Could not export XCTest summary"
    xcrun xcresulttool export attachments --path "$out/PlusOne.xcresult" \
        --output-path "$out/screenshots" || echo "Could not export XCTest attachments"
fi

echo "Results: $out"
exit "$status"
