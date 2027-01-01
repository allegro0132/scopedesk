#!/bin/bash
# All discovery comes from FleetDesktopTests. --render also exercises off-screen views.
source "$(dirname "$0")/../swift.sh"
source ScopeDesk/Native/test-sources.sh
# --group-only [--render] exercises the main scope with synthetic bindings.
unset SCOPEDESK_TEST_GROUP_ONLY
if [[ "${1:-}" == --group-only ]]; then
    export SCOPEDESK_TEST_GROUP_ONLY=1
    shift
fi
product=$(mktemp -d "$out/fleet-ui.XXXXXX")
echo "$product"
export SCOPEDESK_TEST_CAL_REPLAY="$product"
"${compiler[@]}" -whole-module-optimization "${testNativeFlags[@]}" "${appSources[@]}" \
    "${testNativeSources[@]}" ScopeDesk/Tests/{DeskDeviceTests,FleetDesktopTests,DeepViewTests,RecordWindowTests,LiveBusDesktopTests,BandCalibrationTests,ScopeGroupTests}.swift -o "$product/test"
if [[ "${1:-}" == --render ]]; then
    "$product/test" "$product" -AppleLanguages '(zh-Hans, en)'
else
    "$product/test"
fi
if [[ "${SCOPEDESK_TEST_GROUP_ONLY:-}" == 1 ]]; then exit 0; fi
for band in 20 175 300; do
    for kind in dc full; do
        prefix="$product/$band-$kind"
        python3 -B tools/verify_native_selfcal.py "$prefix.report" --evidence "$prefix.json" > "$prefix.checked"
    done
done
echo "All six Swift calibration cache entries match independent DC and edge fits"
