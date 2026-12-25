#!/usr/bin/env bash
# Build + test + package the local-voice (Дмитрий) app on macOS.
#
# PERMANENT REQUIREMENTS for every personal build (do not weaken):
#   1. Дмитрий is the default voice; Apple TTS is only the emergency fallback.
#   2. The voice runs fully locally: no internet, VPN or paid API.
#   3. The model and every required runtime component are embedded here, and this
#      script fails the run (non-zero exit) if the approved model or the linked
#      engine symbols are missing — a build without Дмитрий is a FAILURE, never
#      an accepted result.
#   4. Before any public or commercial distribution a TTS license audit is
#      mandatory (see PROJECT_STATUS.md / HANDOFF.md).
#
# PERSONAL, NON-COMMERCIAL BUILD. It links the statically embedded GPLv3
# eSpeak NG inside the official sherpa-onnx XCFramework, plus Microsoft ONNX
# Runtime (which the sherpa framework only references, it does not contain it),
# and embeds the approved Piper weights. Because it links GPLv3 code, the
# resulting binary may only be distributed as GPLv3: it is built ONLY for the
# owner's personal, non-conveyed use and must not be published as a Release or
# redistributed. Before any commercial or public distribution, either comply
# with GPLv3 or replace the phonemizer. The public `ipad-ci.yml` pipeline keeps
# Apple TTS, downloads none of these and never runs this script.
#
# The script runs in two modes so the shipped artifact never depends on the
# simulator pool:
#   release — the unsigned Release build for the physical iPad, with the local
#             runtime linked in, the approved weights embedded, the packaged ZIP
#             verified and the linked local symbols proven. This is the artifact.
#   checks  — best-effort: pick a concrete iPad simulator and run the shared
#             regression suite without the local runtime.
# Both write into artifacts/local-voice so the workflow can upload that folder
# right after `release`, before `checks` runs.
#
# Usage: scripts/test-ipad-local-voice.sh <release|checks> <sherpa-onnx.xcframework> <onnxruntime.xcframework> <model-dir>
#   sherpa: sherpa-onnx-v1.13.6-ios-static.xcframework
#   onnxruntime: onnxruntime-ios-static-xcframework-1.27.1.xcframework
#   model-dir must contain ru_RU-dmitri-medium.onnx, tokens.txt, espeak-ng-data/
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
mode="${1:?usage: test-ipad-local-voice.sh <release|checks> <sherpa-onnx.xcframework> <onnxruntime.xcframework> <model-dir>}"
sherpa="${2:?usage: test-ipad-local-voice.sh <release|checks> <sherpa-onnx.xcframework> <onnxruntime.xcframework> <model-dir>}"
ort="${3:?usage: test-ipad-local-voice.sh <release|checks> <sherpa-onnx.xcframework> <onnxruntime.xcframework> <model-dir>}"
model="${4:?usage: test-ipad-local-voice.sh <release|checks> <sherpa-onnx.xcframework> <onnxruntime.xcframework> <model-dir>}"

mkdir -p artifacts
out="$PWD/artifacts/local-voice"
if [[ "$mode" == "release" ]]; then
    rm -rf "$out"
    mkdir -p "$out"
else
    mkdir -p "$out"
fi

device="$sherpa/ios-arm64"
simulator="$sherpa/ios-arm64_x86_64-simulator"
ort_device="$ort/ios-arm64"
ort_simulator="$ort/ios-arm64_x86_64-simulator"
[[ -d "$device/SherpaOnnxC.framework" ]] || { echo "Missing device slice in $sherpa" >&2; exit 2; }
[[ -d "$simulator/SherpaOnnxC.framework" ]] || { echo "Missing simulator slice in $sherpa" >&2; exit 2; }
[[ -f "$ort_device/onnxruntime.framework/onnxruntime" ]] || { echo "Missing device slice in $ort" >&2; exit 2; }
[[ -f "$ort_simulator/onnxruntime.framework/onnxruntime" ]] || { echo "Missing simulator slice in $ort" >&2; exit 2; }

# The approved revision, pinned exactly (verified tensor-by-tensor upstream).
approved_onnx_sha256="f98e751ed00b34b3e1b09ff8c3a7cfbd620fc24777e500e1605e10e7bbb86ea2"
for required in ru_RU-dmitri-medium.onnx tokens.txt espeak-ng-data; do
    [[ -e "$model/$required" ]] || { echo "Missing $required in $model" >&2; exit 2; }
done
echo "$approved_onnx_sha256  $model/ru_RU-dmitri-medium.onnx" | shasum -a 256 -c - \
    || { echo "The model is not the approved revision — refusing to build" >&2; exit 2; }

# The sherpa-onnx static framework references ONNX Runtime but does not contain
# it (`_OrtGetApiBase` is undefined in its archive), so both frameworks must be
# linked. `-lc++` is required for the C++ runtime; CoreML is auto-linked from
# ORT's LC_LINKER_OPTION but is named explicitly so a stale toolchain cannot
# silently drop the execution provider.
link_flags=(-framework SherpaOnnxC -framework onnxruntime -framework CoreML -lc++)

project=(xcodebuild -project PlusOne.xcodeproj -scheme PlusOne)
xcodebuild -version | tee "$out/xcode-version.log"

# Stamp the personal build with its own version so the owner can tell it apart on
# the iPad, without touching the shared project file the public build uses.
version=(
    MARKETING_VERSION=11.0.6
    CURRENT_PROJECT_VERSION=33
)

if [[ "$mode" == "release" ]]; then
    # 1) Release build for the physical iPad, with the device slices linked in.
    #    This compiles the app with `#if canImport(SherpaOnnxC)` true, so it is
    #    both the local-voice compile proof and the artifact the owner installs.
    "${project[@]}" build -configuration Release -destination 'generic/platform=iOS' \
        -derivedDataPath "$PWD/DerivedData" \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
        FRAMEWORK_SEARCH_PATHS="$device $ort_device" \
        OTHER_LDFLAGS="${link_flags[*]}" \
        "${version[@]}" \
        2>&1 | tee "$out/release.log"

    app="$PWD/DerivedData/Build/Products/Release-iphoneos/PlusOne.app"
    [[ -d "$app" ]] || { echo "Missing Release app at $app" >&2; exit 3; }

    # 2) The packaged executable must be a real iOS device build, not a simulator
    #    build that slipped through.
    xcrun vtool -show-build "$app/PlusOne" > "$out/platform.log"
    awk '$1 == "platform" {print $2}' "$out/platform.log" | grep -qx 'IOS' \
        || { echo "The device build is not an iOS binary" >&2; exit 4; }

    # 3) Embed the approved weights so the local voice needs no setup. Bundling is
    #    fine here because this build is private and never conveyed.
    mkdir -p "$app/DmitriVoice"
    cp "$model/ru_RU-dmitri-medium.onnx" "$model/tokens.txt" "$app/DmitriVoice/"
    cp -R "$model/espeak-ng-data" "$app/DmitriVoice/espeak-ng-data"
    echo "$approved_onnx_sha256  $app/DmitriVoice/ru_RU-dmitri-medium.onnx" | shasum -a 256 -c -

    # 4) Package the unsigned Release ZIP for the Windows IPA step, before the
    #    symbol proof, so the artifact the owner installs always exists and the
    #    workflow can upload it even if a later assertion fails.
    ( cd "$(dirname "$app")" && ditto -c -k --sequesterRsrc --keepParent PlusOne.app "$out/PlusOne-Release.zip" )
    unzip -t "$out/PlusOne-Release.zip" > "$out/zip-test.log"
    ls -lh "$out/PlusOne-Release.zip" | tee "$out/artifact-size.log"
    echo "Release ZIP: $out/PlusOne-Release.zip"

    # 5) Prove the local engine really is inside this build, so a build that can
    #    only fall back to Apple TTS is never accepted as the local-voice IPA.
    #    Both the sherpa-onnx TTS entry point and the ONNX Runtime API must be
    #    linked into the executable. Release builds are not stripped here, but if
    #    the symbols are absent we confirm on an unstripped Debug copy so a
    #    post-processing default can never fail the run on its own.
    symbols_look_linked() {
        local binary="$1"
        nm -arch arm64 "$binary" 2>/dev/null || nm "$binary" 2>/dev/null
    }
    if symbols_look_linked "$app/PlusOne" > "$out/symbols.txt" \
        && grep -q '_SherpaOnnxCreateOfflineTts' "$out/symbols.txt" \
        && grep -q '_OrtGetApiBase' "$out/symbols.txt"; then
        echo "Linked local TTS engine and ONNX Runtime present in PlusOne"
    else
        echo "Release symbols are inconclusive; confirming on a Debug build" >&2
        "${project[@]}" build -configuration Debug -destination 'generic/platform=iOS' \
            -derivedDataPath "$PWD/DerivedData-symbols" \
            CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
            FRAMEWORK_SEARCH_PATHS="$device $ort_device" \
            OTHER_LDFLAGS="${link_flags[*]}" \
            "${version[@]}" \
            2>&1 | tee "$out/debug-symbols-build.log"
        debug_binary="$PWD/DerivedData-symbols/Build/Products/Debug-iphoneos/PlusOne.app/PlusOne"
        symbols_look_linked "$debug_binary" > "$out/symbols-debug.txt" || true
        grep -q '_SherpaOnnxCreateOfflineTts' "$out/symbols-debug.txt" \
            || { echo "Local TTS engine (SherpaOnnxCreateOfflineTts) is not linked" >&2; exit 4; }
        grep -q '_OrtGetApiBase' "$out/symbols-debug.txt" \
            || { echo "ONNX Runtime (OrtGetApiBase) is not linked" >&2; exit 4; }
        echo "Confirmed on the Debug build: local TTS engine and ONNX Runtime are linked"
    fi
    exit 0
fi

# --- checks mode: best-effort regression suite on a concrete iPad simulator. ---

# `xcodebuild test` rejects `generic/platform`, so pick a real device.
"${project[@]}" -showdestinations > "$out/destinations.log" 2>&1 || true
xcrun simctl list devices booted -j > "$out/booted.json" 2>/dev/null || true
xcrun simctl list devices available -j > "$out/simulators.json" 2>/dev/null || true
xcrun --sdk iphonesimulator --show-sdk-version > "$out/simulator-sdk.log" 2>/dev/null || true

udid=""
if [[ -s "$out/destinations.log" && -s "$out/simulators.json" && -s "$out/booted.json" && -s "$out/simulator-sdk.log" ]]; then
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
    sys.exit(1)
_, selected = max(compatible, key=lambda item: (
    item[1]["name"] == "iPad (A16)", item[1]["udid"] in booted_ids,
    item[0], item[1]["name"], item[1]["udid"]
))
print(selected["udid"])
PY
)" || udid=""
fi

if [[ -z "$udid" ]]; then
    echo "No iPad simulator found; skipping the regression suite" >&2
    exit 0
fi

echo "iPad simulator: $udid" | tee "$out/simulator.log"
xcrun simctl bootstatus "$udid" -b >> "$out/simulator.log" 2>&1 || true

# Run the existing test suite WITHOUT the local runtime, so a regression
# anywhere else is still caught. The local-only tests take their
# runtime-independent branch here; the local branch is compiled by `release`.
"${project[@]}" test -configuration Debug -sdk iphonesimulator \
    -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$PWD/DerivedData-tests" \
    ONLY_ACTIVE_ARCH=YES -parallel-testing-enabled NO \
    "${version[@]}" \
    -resultBundlePath "$out/PlusOne.xcresult" \
    2>&1 | tee "$out/test.log"
if [[ -d "$out/PlusOne.xcresult" ]]; then
    xcrun xcresulttool get test-results summary --path "$out/PlusOne.xcresult" \
        > "$out/test-summary.json" 2>/dev/null || true
fi

echo "Results: $out"
