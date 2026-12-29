#!/bin/bash
# All discovery comes from FleetDesktopTests. --render also exercises off-screen views.
source "$(dirname "$0")/../swift.sh"
source ScopeDesk/Native/test-sources.sh
product=$(mktemp -d "$out/fleet-ui.XXXXXX")
echo "$product"
"${compiler[@]}" -whole-module-optimization "${testNativeFlags[@]}" "${appSources[@]}" \
    "${testNativeSources[@]}" ScopeDesk/Tests/{DeskDeviceTests,FleetDesktopTests,BandCalibrationTests}.swift -o "$product/test"
if [[ "${1:-}" == --render ]]; then
    "$product/test" "$product" -AppleLanguages '(zh-Hans, en)'
else
    "$product/test"
fi
