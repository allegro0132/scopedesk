#!/bin/bash
# All discovery comes from FleetDesktopTests. --render also exercises off-screen views.
source "$(dirname "$0")/../swift.sh"
source ScopeDesk/Native/test-sources.sh
product=$(mktemp -d "$out/fleet-ui.XXXXXX")
echo "$product"
export SCOPEDESK_TEST_CAL_REPLAY="$product"
"${compiler[@]}" -whole-module-optimization "${testNativeFlags[@]}" "${appSources[@]}" \
    "${testNativeSources[@]}" ScopeDesk/Tests/{DeskDeviceTests,FleetDesktopTests,DeepViewTests,RecordWindowTests,LiveBusDesktopTests,BandCalibrationTests}.swift -o "$product/test"
if [[ "${1:-}" == --render ]]; then
    "$product/test" "$product" -AppleLanguages '(zh-Hans, en)'
else
    "$product/test"
fi
for band in 20 175 300; do
    for kind in dc full; do
        prefix="$product/$band-$kind"
        python3 -B tools/verify_native_selfcal.py "$prefix.report" --evidence "$prefix.json" > "$prefix.checked"
    done
done
echo "All six Swift calibration cache entries match independent DC and edge fits"
