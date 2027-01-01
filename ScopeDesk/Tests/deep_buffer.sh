#!/bin/bash
# Offline. Verify a full 2 GiB file and remove only the test's own scratch directory.
source "$(dirname "$0")/../swift.sh"
product=$(mktemp -d "$out/deep.XXXXXX")
# Frozen synthetic receipts from 4870a102 (build 412). The old selectors
# no longer exist. Exercise the archive decoder against the original wire
# format, independently of the current driver.
gzip -dc ScopeDesk/Tests/Fixtures/legacy-receipts.bin.gz > "$product/receipts.bin"
"${compiler[@]}" -O -whole-module-optimization "${base[@]}" "${sd200[@]}" ScopeDesk/Acquisition/*.swift \
    ScopeDesk/Tests/{LegacyRecordFixture,DeepBufferTests,DeepRateTests}.swift -o "$product/check"
# Pass --render to exercise the complete UI replay and navigation, too.
"$product/check" "$product/receipts.bin" "$product" "$@"
