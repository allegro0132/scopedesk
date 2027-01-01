#!/bin/bash
# All discovery comes from FleetDesktopTests. --render also exercises off-screen views.
source "$(dirname "$0")/../swift.sh"
source ScopeDesk/Native/test-sources.sh
# --group-only [--render] exercises the main scope with synthetic bindings.
unset SCOPEDESK_TEST_GROUP_ONLY SCOPEDESK_TEST_GROUP_RECEIPTS
if [[ "${1:-}" == --group-only ]]; then
    export SCOPEDESK_TEST_GROUP_ONLY=1
    shift
fi
product=$(mktemp -d "$out/fleet-ui.XXXXXX")
echo "$product"
# Both the normal suite and --group-only decode a small set of C++
# model receipts through the Swift ring before testing the scope.
export SCOPEDESK_TEST_GROUP_RECEIPTS="$product/group.bin"
trap 'rm -f "$SCOPEDESK_TEST_GROUP_RECEIPTS"' EXIT
xcrun --sdk macosx clang++ -std=c++17 -Wall -Wextra -Werror -O1 -DPXIE_TEST_BACKPLANE=1 \
    tests/multi_record.cpp -o "$product/records"
"$product/records" --scope-fixture "$SCOPEDESK_TEST_GROUP_RECEIPTS" > "$product/records.log"
export SCOPEDESK_TEST_CAL_REPLAY="$product"
"${compiler[@]}" -whole-module-optimization "${testNativeFlags[@]}" "${appSources[@]}" \
    "${testNativeSources[@]}" ScopeDesk/Tests/{DeskDeviceTests,FleetDesktopTests,DeepViewTests,RecordWindowTests,RecordRingTests,LiveBusDesktopTests,BandCalibrationTests,ScopeGroupTests}.swift -o "$product/test"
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
