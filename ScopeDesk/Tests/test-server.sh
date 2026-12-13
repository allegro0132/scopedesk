#!/bin/bash
source "$(dirname "$0")/../swift.sh"
"${compiler[@]}" "${core[@]}" ScopeDesk/Server/{FileLibrary,ScopeTools,ToolSchema,LogicTools,SignalTools,MeterTools,AudioTools,RFTools}.swift \
    ScopeDesk/Tests/SnapshotTests.swift -o "$out/test-Snapshot"
"$out/test-Snapshot"
"${compiler[@]}" "${server[@]}" -o "$out/scopedesk-mcp-test"
export SCOPEDESK_SERVER="$out/scopedesk-mcp-test"
python3 ScopeDesk/Tests/mcp_session.py
python3 ScopeDesk/Tests/language_session.py
python3 ScopeDesk/Tests/signal_reference.py
python3 ScopeDesk/Tests/meter_reference.py
python3 ScopeDesk/Tests/audio_reference.py
python3 ScopeDesk/Tests/rf_session.py
python3 ScopeDesk/Tests/rf_reference.py
python3 ScopeDesk/Tests/manual_examples.py
