#!/bin/bash
# Mac-hosted tests for the shared model and the iPad bindings. No live host,
# native driver client or PCI access in this executable.
set -euo pipefail
source "$(dirname "$0")/../sources.sh"
python3 -B ScopeDesk/iPad/Tests/test_binding.py
bash ScopeDesk/iPad/Tests/driver.sh
"${compiler[@]}" -Onone -whole-module-optimization "${modelSources[@]}" \
    ScopeDesk/App/DeskFeedReader.swift ScopeDesk/iPad/{PadBinding,PadDriverAccess,PadConnectionReport}.swift \
    ScopeDesk/Tests/DeskDeviceTests.swift ScopeDesk/iPad/Tests/PadOfflineTests.swift \
    -o "$ipadOut/check-model"
"$ipadOut/check-model"
