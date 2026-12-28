#!/bin/bash
# Compile the same model fixtures against the actual iOS client and SDK.
# The Simulator build rejects all attempts to open a physical user client.
set -euo pipefail
source "$(dirname "$0")/../sources.sh"
if [[ $# != 1 ]]; then echo 'Pass the UDID of a booted iPad Simulator.' >&2; exit 2; fi
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios17.0-simulator \
    -module-cache-path "$ipadOut/modules" -Onone -whole-module-optimization \
    "${ipadFlags[@]}" "${ipadModels[@]}" -framework IOKit \
    ScopeDesk/App/DeskFeedReader.swift ScopeDesk/iPad/{PadBinding,PadDriverAccess,PadConnectionReport}.swift \
    ScopeDesk/Tests/DeskDeviceTests.swift ScopeDesk/iPad/Tests/PadOfflineTests.swift \
    -o "$ipadOut/check-simulator"
xcrun simctl spawn "$1" "$ipadOut/check-simulator"
