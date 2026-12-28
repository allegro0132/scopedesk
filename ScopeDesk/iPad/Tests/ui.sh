#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
dest=build/ScopeDesk-iPad/simulator
model='iPad Pro'
if [[ "${1:-}" == --mini ]]; then
    shift
    model='iPad mini'
    dest=build/ScopeDesk-iPad/mini-simulator
    bash ScopeDesk/iPad/build.sh --mini-simulator --project
else
    bash ScopeDesk/iPad/build.sh --project
fi
id=${1:-$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
print(next((d["udid"] for os, group in devices.items() if ".iOS-" in os and int(os.split("iOS-")[1].split("-")[0]) >= 17
            for d in group if d["name"].startswith(sys.argv[1])), ""))' "$model")}
[[ -n "$id" ]] || { echo "Install an $model Simulator runtime for iPadOS 17 or later." >&2; exit 1; }
xcodebuild -project "$dest/ScopeDesk.xcodeproj" -scheme ScopeDesk \
    -destination "platform=iOS Simulator,id=$id" -configuration Debug \
    -derivedDataPath "$dest/DerivedData" -parallel-testing-enabled NO test -quiet
