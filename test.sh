#!/bin/bash
# No extension activation, client connection, or write to a device.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $# == 1 && $1 == --fleet ]]; then
    # The group suite is self-contained. All PCI data and workers are fixtures.
    python3 -B ScopeDesk/Tests/catalog_audit.py
    python3 -B -m unittest discover -s tests -p test_recording_types.py
    python3 -B -m unittest discover -s tests -p test_live_reference.py
    python3 -B -m unittest tests.test_front_loop tests.test_native_selfcal tests.test_multi_record tests.test_adc_banks tests.test_quad_tone tests.test_quad_order tests.test_rolling
    bash tests/fleet_driver.sh
    bash ScopeDesk/Tests/live_reference.sh
    bash ScopeDesk/Tests/fleet.sh
    bash ScopeDesk/Tests/fleet_desktop.sh
    bash ScopeDesk/Tests/fleet_buffer.sh
    bash ScopeDesk/Tests/rolling.sh
    exit 0
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p build/modules build/tests
out=build/tests
extra=()
edge_mode=()
duo_full=0
duo_turns=0
long_flow=0
clock_full=0
joint_series=0
rolling=0
cc=(-std=c++17 -Wall -Wextra -Werror -O1)
for mode in "$@"; do
    case "$mode" in
        --sanitize) edge_mode=(--sanitize); cc+=(-g -fsanitize=address,undefined -fno-sanitize-recover=all) ;;
        --live|--ni) extra+=("$mode") ;;
        --duo-full) duo_full=1 ;;
        --duo-turns) duo_turns=1 ;;
        --long-flow) long_flow=1 ;;
        --clock-full) clock_full=1 ;;
        --joint-series) joint_series=1 ;;
        --rolling) rolling=1 ;;
        *) echo 'Usage: bash test.sh --fleet | [--sanitize] [--ni] [--live] [--duo-full] [--duo-turns] [--long-flow] [--clock-full] [--joint-series] [--rolling]' >&2; exit 2 ;;
    esac
done
python3 -m unittest discover -s tests -p 'test_*.py' -q
if ((rolling)); then
    bash ScopeDesk/Tests/rolling.sh --long "${edge_mode[@]}"
    bash ScopeDesk/Tests/aperture.sh
fi
xcrun --sdk macosx clang++ "${cc[@]}" tests/tomic.cpp -o "$out/tomic-internal"
"$out/tomic-internal"
for test in interface_id links topaz topaz_device capabilities survey calibration tomic_tables tomic_timing tomic_health tomic_setup tomic_trig_bnc tomic_trigger_filter tomic_adjust tomic_readback adc_tone adc_map tomic_caps tomic_trigger analog analog_edge bandwidth short_grid burst_grid sense_choice fine_input record_levels sense passive_window full_analog segmented tomic_pair tomic_coupled tomic adc fifo response dma_map dma_link dma_payload dma_stamp dma_events dma_recovery finite_record timed_record dma_wave live_window stream_blocks stream_ring bulk_turns bulk_seek; do
    xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 "tests/$test.cpp" -o "$out/$test"
    "$out/$test"
done
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 -Itests/driverkit_dma tests/dma_objects.cpp -o "$out/dma-objects"
"$out/dma-objects"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 -Itests/driverkit_dma tests/dma_pages.cpp -o "$out/dma-pages"
"$out/dma-pages"
python3 -B tests/verify_health.py "$out/tomic_health"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/preflight_analog.cpp -o "$out/preflight_analog"
if [[ -f build/verified-v108/v108-A-calibration.json ]]; then
    python3 -B tests/verify_ranges.py "$out/preflight_analog" build/verified-v108 --version 108
fi
"$out/calibration" "$out/calibration.fixture"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/Analog/Calibration.swift tests/CalibrationTest.swift -o "$out/check-cal"
"$out/check-cal" "$out/calibration.fixture"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/Analog/Calibration.swift Host/Analog/TomicSettings.swift Host/ProbeHistory.swift Host/Analog/TomicTrimReport.swift \
    Host/Analog/AnalogReport.swift tests/BNCPreviewTests.swift -o "$out/check-bnc"
"$out/check-bnc"
"$out/analog" "$out/analog.fixture"
"$out/analog_edge" "$out/analog-edge.fixture"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/Analog/Calibration.swift Host/Analog/TomicSettings.swift Host/ProbeHistory.swift Host/Analog/TomicTrimReport.swift \
    Host/Analog/AnalogReport.swift tests/AnalogTest.swift -o "$out/check-analog-swift"
"$out/tomic_readback" "$out/actualtrim.fixture"
"$out/check-analog-swift" "$out/analog.fixture" "$out/analog-edge.fixture" "$out/actualtrim.fixture"
python3 -B tests/verify_analog.py "$out"
if [[ -f build/verified-v108/v108-A-calibration.json ]]; then
    python3 -B tests/verify_bank_view.py "$out/check-analog-swift" build/verified-v108 --version 108
fi
if [[ -f build/verified-v108/v108-A-front.json && -f build/verified-v108/v108-A-calibration.json ]]; then
    python3 -B tests/verify_front_detail.py "$out/check-analog-swift" build/verified-v108 --full
fi
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/split_sweep.cpp -o "$out/split-sweep"
"$out/split-sweep" "$out/split-sweep.fixture"
xcrun --sdk macosx swiftc -O -whole-module-optimization -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/Analog/Calibration.swift Host/Analog/TomicSettings.swift Host/ProbeHistory.swift Host/Analog/TomicTrimReport.swift \
    Host/Analog/AnalogReport.swift tests/SplitSweepTest.swift -o "$out/split-swift"
"$out/split-swift" "$out/split-sweep.fixture"
python3 -B tests/verify_split_sweep.py "$out/split-sweep.fixture"
python3 -B tests/verify_trim.py "$out/actualtrim.fixture"
bash tests/edge_capture.sh "$out/edge" ${edge_mode[@]+"${edge_mode[@]}"}
fast=$(mktemp -d "$out/edge/full-XXXXXX")
bash tests/full_capture.sh "$out/edge" "$fast" ${edge_mode[@]+"${edge_mode[@]}"}
bash tests/paired_capture.sh "$out/edge" "$fast" ${edge_mode[@]+"${edge_mode[@]}"}
# Exercise a single hardware arm with 0..3 event timeouts, then four full records.
shared_four=$(mktemp -d "$out/shared-four-XXXXXX")
four_input="$shared_four/AB.pxjoint"
"$out/edge/shared-wire" --four "$shared_four/four.bin"
"$out/edge/check-shared-file" "$shared_four/four.bin" "$shared_four" --four
python3 -B tests/verify_joint_four.py "$shared_four"
rm "$shared_four/four.bin"
python3 -B tests/verify_tomic_pair.py --fixture "$out/tomic_pair" "$fast/test-A.pxfast" "$fast/test-B.pxfast"
python3 -B tests/extra_ranges.py "$out/edge"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/DMA/DMALink.swift Host/DMA/DMAWave.swift Host/DMA/DMAStamp.swift Host/DMA/DMAEvents.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/DMA/StreamBlocks.swift \
    tests/StreamDecode.swift -o "$out/stream-decode"
"$out/stream_blocks" --fixture | "$out/stream-decode" | python3 -B tests/verify_blocks.py
"$out/stream_ring" --seek-53
"$out/stream_ring" --fixture > "$out/ring.fixture"
"$out/stream_ring" --again > "$out/ring-again.fixture"
"$out/stream_ring" --slow > "$out/ring-slow.fixture"
"$out/stream_ring" --depth > "$out/ring-depth.fixture"
"$out/stream_ring" --quick > "$out/ring-quick.fixture"
"$out/stream_ring" --d750 > "$out/ring-750.fixture"
"$out/stream_ring" --d750-stop > "$out/ring-750-stop.fixture"
ringdir=$(mktemp -d "$out/ring-XXXXXX")
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/stream_front.cpp -o "$out/stream-front"
"$out/stream-front" --pfi1
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/probe_pulse.cpp -o "$out/probe-pulse"
"$out/probe-pulse"
"$out/stream-front" "$ringdir/front.bin"
"$out/stream-front" --clock-sweep "$ringdir/sweep.bin"
xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -O -whole-module-optimization -warnings-as-errors \
    -module-cache-path "$PWD/build/modules" -import-objc-header tests/RingShim.h -D PXIE_TEST_PREVIEW \
    Shared/Scope.swift Shared/Acquisition.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift Shared/Waveform.swift Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift \
    Host/DMA/DMAEvents.swift Host/DMA/DMAWave.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift Host/DMA/StreamBlocks.swift \
    Host/Recording/Playback.swift Host/Recording/DepthArchive.swift Host/Trigger/StartProof.swift Host/Recording/RingArchive.swift Host/Recording/StreamMemory.swift Host/ReadOnlyFeed.swift Host/DMA/RingReader.swift Host/Recording/DuoRecording.swift Host/Trigger/JointBarrier.swift Host/Trigger/LaunchExchange.swift Host/DMA/DuoReader.swift Host/DMA/StreamProbe.swift tests/FrontRingTests.swift tests/SweepRingTests.swift tests/DoubleRingTests.swift tests/BulkRingTests.swift -o "$out/check-front"
"$out/check-front" "$ringdir" "$ringdir/front.bin" "$ringdir/sweep.bin"
"$out/stream-front" --front-clock "$ringdir/changes.bin"
"$out/check-front" "$ringdir" --front-clock "$ringdir/changes.bin"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/double_window.cpp -o "$out/double-window"
"$out/double-window" "$ringdir/wide.bin"
"$out/check-front" "$ringdir" --double-window "$ringdir/wide.bin"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 -Itests/driverkit_dma tests/bulk_window.cpp -o "$out/bulk-window"
"$out/bulk-window" - | "$out/check-front" "$ringdir" --bulk
"$out/bulk-window" --queued | "$out/check-front" "$ringdir" --bulk-queued
python3 -B tests/verify_bulk_window.py "$ringdir/saved-bulk/A.pxstream"
"$out/bulk-window" --turns
"$out/bulk-window" --turn-feed | "$out/check-front" "$ringdir" --turn-feed
"$out/bulk-window" --turn-pipe | "$out/check-front" "$ringdir" --turns-save
python3 -B tests/verify_turn_archive.py "$ringdir/saved-turn/A.pxstream"
"$out/bulk-window" --large
"$out/bulk-window" --large-feed | "$out/check-front" "$ringdir" --large-feed
"$out/bulk-window" --turn-feed | "$out/check-front" "$ringdir" --turn-forward
"$out/bulk-window" --large-feed | "$out/check-front" "$ringdir" --large-forward
"$out/bulk-window" --large-feed | "$out/check-front" "$ringdir" --large-stalled
"$out/bulk-window" --large-pipe | "$out/check-front" "$ringdir" --large-save
python3 -B tests/verify_turn_archive.py "$ringdir/saved-large/A.pxstream" --large
"$out/bulk-window" --eight
for flow in feed forward stalled; do
    "$out/bulk-window" --eight-feed | "$out/check-front" "$ringdir" "--eight-$flow"
done
"$out/bulk-window" --eight-pipe | "$out/check-front" "$ringdir" --eight-save
python3 -B tests/verify_turn_archive.py "$ringdir/saved-eight/A.pxstream" --eight
"$out/bulk-window" --fast
for flow in feed forward stalled; do
    "$out/bulk-window" --fast-feed | "$out/check-front" "$ringdir" "--fast-$flow"
done
"$out/bulk-window" --fast-pipe | "$out/check-front" "$ringdir" --fast-save
python3 -B tests/verify_turn_archive.py "$ringdir/saved-fast/A.pxstream" --fast
xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -O -whole-module-optimization -warnings-as-errors \
    -module-cache-path "$PWD/build/modules" -import-objc-header tests/RingShim.h -D PXIE_TEST_PREVIEW \
    Shared/Scope.swift Shared/Acquisition.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift Shared/Waveform.swift Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift \
    Host/DMA/DMAEvents.swift Host/DMA/DMAWave.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift Host/DMA/StreamBlocks.swift \
    Host/Recording/Playback.swift Host/Recording/DepthArchive.swift Host/Trigger/StartProof.swift Host/Recording/RingArchive.swift Host/Recording/StreamMemory.swift Host/ReadOnlyFeed.swift Host/DMA/RingReader.swift tests/FlowTest.swift tests/RingTests.swift -o "$out/check-ring"
"$out/check-ring" "$ringdir" "$out/ring.fixture" "$out/ring-again.fixture" "$out/ring-slow.fixture" "$out/ring-depth.fixture" "$out/ring-quick.fixture" "$out/ring-750.fixture" "$out/ring-750-stop.fixture"
seekproof=$(mktemp -d "$out/seek-proof-XXXXXX")
"$out/stream_ring" --marked-seeks > "$seekproof/wait.fixture"
"$out/check-ring" --seek-proof "$seekproof"
xcrun --sdk macosx swiftc -O -whole-module-optimization -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/DMA/DMALink.swift Host/DMA/DMAWave.swift Host/DMA/DMAStamp.swift Host/DMA/DMAEvents.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/DMA/StreamBlocks.swift \
    tests/DMAFrameTests.swift -o "$out/check-frame"
"$out/check-frame" "$seekproof/wait.fixture"
python3 -B tests/verify_seek_evidence.py "$seekproof" "$out/check-ring"
"$out/stream_ring" --flow-faults
"$out/stream_ring" --flow-multi
"$out/stream_ring" --flow | "$out/check-ring" --flow "$ringdir"
"$out/stream_ring" --flow-stop | "$out/check-ring" --ram-45 "$ringdir"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/stream_duo.cpp -o "$out/stream_duo"
duodir=$(mktemp -d "$out/duo-XXXXXX")
"$out/stream_duo" "$duodir/a.bin" "$duodir/b.bin" "$duodir/earlyA.bin" "$duodir/earlyB.bin" \
    "$duodir/frontA.bin" "$duodir/frontB.bin" "$duodir/shortA.bin" "$duodir/shortB.bin" \
    "$duodir/loadsA.bin" "$duodir/loadsB.bin" "$duodir/briefA.bin" "$duodir/briefB.bin"
"$out/stream_duo" --series "$duodir"
"$out/stream_duo" --durations "$duodir"
"$out/stream_duo" --turn-durations "$duodir"
"$out/stream_duo" --turns
xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -O -whole-module-optimization -warnings-as-errors \
    -module-cache-path "$PWD/build/modules" -import-objc-header tests/RingShim.h -D PXIE_TEST_PREVIEW \
    Shared/Scope.swift Shared/Acquisition.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift Shared/Waveform.swift Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift \
    Host/DMA/DMAEvents.swift Host/DMA/DMAWave.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift Host/DMA/StreamBlocks.swift \
    Host/Recording/Playback.swift Host/Recording/DepthArchive.swift Host/Trigger/StartProof.swift Host/Recording/RingArchive.swift Host/Recording/StreamMemory.swift Host/ReadOnlyFeed.swift Host/DMA/RingReader.swift Host/Recording/DuoRecording.swift Host/Trigger/JointBarrier.swift Host/Trigger/LaunchExchange.swift Host/DMA/DuoReader.swift tests/DuoTests.swift -o "$out/check-duo"
"$out/check-duo" "$duodir" "$duodir/ram" --ram
"$out/check-duo" "$duodir" "$duodir/replay"
"$out/check-duo" "$duodir" "$duodir/series" --series
python3 -B tests/check_duo_repeat.py "$duodir/series"
if ((duo_turns)); then
    for mode in stop-turn full-turn turn-180 turn-900; do
        trial=$(mktemp -d "$duodir/circular-XXXXXX")
        "$out/stream_duo" "--$mode" "$trial"
        "$out/check-duo" "$trial" "$trial/replay" "--$mode"
        python3 -B tests/verify_duo_turn.py "$trial/replay" "$mode"
        # Discard each large synthetic pair after validating it, before the next run.
        case "$mode" in turn-180) n=180 ;; turn-900) n=900 ;; *) n=45 ;; esac
        rm "$trial/time${n}A.bin" "$trial/time${n}B.bin"
        leaf="time$n"
        if [[ "$mode" == stop-turn ]]; then leaf=joinedStop; fi
        rm "$trial/replay/$leaf/A.pxstream" "$trial/replay/$leaf/B.pxstream" "$trial/replay/$leaf/AB.pxduo"
    done
fi
python3 -B tests/verify_duo.py "$duodir/replay"
xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -O -whole-module-optimization -warnings-as-errors \
    -module-cache-path "$PWD/build/modules" -import-objc-header tests/RingShim.h -D PXIE_TEST_PREVIEW \
    Shared/Scope.swift Shared/Acquisition.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift Shared/Waveform.swift Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift \
    Host/DMA/DMAEvents.swift Host/DMA/DMAWave.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift Host/DMA/StreamBlocks.swift \
    Host/Recording/Playback.swift Host/Recording/DepthArchive.swift Host/Trigger/StartProof.swift Host/Recording/RingArchive.swift Host/Recording/StreamMemory.swift Host/ReadOnlyFeed.swift Host/DMA/RingReader.swift Host/Recording/DuoRecording.swift Host/Trigger/JointBarrier.swift Host/Trigger/LaunchExchange.swift Host/DMA/DuoReader.swift Host/DMA/StreamProbe.swift tests/StreamProbeTest.swift -o "$out/check-probe"
"$out/check-probe" --profiles
python3 -B tests/verify_stream_probe.py "$out/check-probe" "$ringdir" "$duodir/replay"
xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -O -whole-module-optimization -warnings-as-errors \
    -module-cache-path "$PWD/build/modules" -import-objc-header tests/RingShim.h -D PXIE_TEST_PREVIEW \
    Shared/Scope.swift Shared/Acquisition.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift Shared/Waveform.swift Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift \
    Host/DMA/DMAEvents.swift Host/DMA/DMAWave.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift Host/DMA/StreamBlocks.swift \
    Host/Recording/Playback.swift Host/Recording/DepthArchive.swift Host/Trigger/StartProof.swift Host/Recording/RingArchive.swift Host/Recording/StreamMemory.swift Host/ReadOnlyFeed.swift Host/DMA/RingReader.swift Host/Recording/DuoRecording.swift Host/Trigger/JointBarrier.swift Host/Trigger/LaunchExchange.swift Host/DMA/DuoReader.swift Host/Trigger/DuoClock.swift tests/DuoClockTest.swift -o "$out/check-duo-clock"
python3 -B tests/verify_duo_clock.py "$out/check-duo-clock" "$duodir/replay"
(
    source ScopeDesk/swift.sh
    "${compiler[@]}" -O -whole-module-optimization "${base[@]}" "${sd200[@]}" \
        ScopeDesk/Acquisition/*.swift tests/ReplayDual.swift -o "$duodir/replay-desktop"
    for length in complete stop front short time4 time10 time16 time20 time30 time40 time45 time60 time120 time150 time180 time300 time900; do
        pair="$duodir/replay/$length/AB.pxduo"
        python3 -B tools/verify_duo.py "$pair" --fixture > "$duodir/$length-verified.json"
        "$duodir/replay-desktop" "$pair" "$duodir/$length-verified.json"
    done
)
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/trigger_path.cpp -o "$out/trigger_path"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/Trigger/TriggerPath.swift tests/TriggerDecode.swift -o "$out/trigger-decode"
"$out/trigger_path" | tee "$out/trigger-report.txt" | "$out/trigger-decode"
tail -1 "$out/trigger-report.txt"
python3 -B tests/verify_receiver.py < "$out/trigger-report.txt"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/cross_trigger.cpp -o "$out/cross_trigger"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/Trigger/CrossTrigger.swift tests/CrossDecode.swift -o "$out/cross-decode"
"$out/cross_trigger" | tee "$out/cross-report.txt" | "$out/cross-decode"
tail -1 "$out/cross-report.txt"
"$out/cross-decode" --evidence < "$out/cross-report.txt" | python3 -B tests/verify_cross_trial.py
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/deferred.cpp -o "$out/deferred"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Shared/Scope.swift Shared/Acquisition.swift Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift \
    Host/DMA/DMAEvents.swift Host/DMA/DMAWave.swift Host/DMA/FiniteRecord.swift tests/DeferredDecode.swift -o "$out/deferred-decode"
"$out/deferred" > "$out/deferred-report.txt"
tail -1 "$out/deferred-report.txt"
"$out/deferred-decode" < "$out/deferred-report.txt" | python3 -B -c \
    'from tools.verify_session import check_timed; import sys,json; check_timed(json.load(sys.stdin),"fixture","A","0x123",version=77)'
xcrun --sdk macosx clang++ "${cc[@]}" tests/BarrierTest.cpp -o "$out/barrier"
"$out/barrier"
xcrun --sdk macosx clang++ "${cc[@]}" tests/PreviewFeedTest.cpp -o "$out/preview-feed"
"$out/preview-feed"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/cross_wave.cpp -o "$out/cross-wave"
"$out/cross-wave"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/cross_index.cpp -o "$out/cross-index"
"$out/cross-index"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/cross_events.cpp -o "$out/cross-events"
"$out/cross-events" > "$out/cross-events-report.txt"
tail -1 "$out/cross-events-report.txt"
xcrun --sdk macosx swiftc -D PXIE_DMA_STAMP -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Host/Chassis.swift Host/Transport.swift Shared/Scope.swift Shared/Acquisition.swift tests/TriggerTopology.swift -o "$out/topology"
cross_swift=(-warnings-as-errors -module-cache-path "$PWD/build/modules" -import-objc-header Shared/Headers/PXIeSupport.h
             Shared/Scope.swift Shared/Acquisition.swift Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift Host/DMA/DMAEvents.swift Host/DMA/DMAWave.swift
             Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift)
xcrun --sdk macosx swiftc "${cross_swift[@]}" tests/CrossEventsDecode.swift -o "$out/cross-events-decode"
"$out/cross-events-decode" < "$out/cross-events-report.txt" | python3 -B tests/verify_routed_trial.py
"$out/cross-events-decode" --joint < "$out/cross-events-report.txt" | python3 -B tests/verify_joint.py
xcrun --sdk macosx swiftc "${cross_swift[@]}" tests/CrossTimingTest.swift -o "$out/cross-timing"
"$out/cross-timing"
xcrun --sdk macosx clang -Wall -Wextra -Werror -o "$out/deny" tests/deny_client.c \
    -framework IOKit -framework CoreFoundation
swift=(-target arm64-apple-macosx13.0 -module-cache-path "$PWD/build/modules"
       -warnings-as-errors -import-objc-header Shared/Headers/PXIeSupport.h
       Host/Chassis.swift Host/Transport.swift Shared/Acquisition.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift Host/DMA/DMAMapping.swift Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift Host/DMA/DMAEvents.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/DMA/DMAWave.swift Host/DMA/StreamBlocks.swift Shared/Scope.swift Shared/Waveform.swift Host/Firmware.swift Host/TopazClient.swift Host/Trigger/LaunchExchange.swift Host/Trigger/TriggerPath.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift Host/Trigger/TriggerBarrier.swift Host/Trigger/JointBarrier.swift Host/ReadOnlyFeed.swift Host/Trigger/StartProof.swift Host/Recording/RingArchive.swift Host/Recording/StreamMemory.swift Host/Recording/DuoRecording.swift Host/DMA/RingReader.swift Host/DMA/DuoReader.swift Host/NativePrepare.swift Host/DMA/FifoSnapshot.swift Host/Analog/OffsetResponse.swift)
depth_sources=(Host/Analog/Calibration.swift Host/Analog/TomicSettings.swift Host/Analog/TomicTrimReport.swift Host/Analog/AnalogReport.swift Host/Analog/AnalogTiming.swift Host/Analog/AnalogCapture.swift Host/Analog/FullAnalog.swift Host/Analog/FullEdgeReadout.swift Host/Recording/FullAnalogFile.swift Host/Analog/PairedAnalog.swift Host/Analog/SenseReport.swift Host/Recording/PassiveFile.swift Host/Analog/InputReport.swift Host/Analog/ManualReport.swift Host/Analog/BurstReport.swift Host/Analog/CenteredLevels.swift Host/DMA/StreamLevels.swift Host/DMA/StreamProbe.swift Host/Trigger/DuoClock.swift Host/DMA/StreamResponse.swift Host/Analog/TickReport.swift Host/Trigger/LaunchReport.swift Host/Trigger/ComparatorStart.swift Host/Trigger/JointGate.swift Host/Recording/Playback.swift Host/DirectCapture.swift Host/Recording/DepthArchive.swift Host/DepthRequest.swift)
xcrun --sdk macosx swiftc -O -whole-module-optimization "${swift[@]}" "${depth_sources[@]}" tests/StreamResponseTest.swift -o "$out/response-map"
"$out/response-map"
"$out/sense" "$out/sense.bin"
xcrun --sdk macosx swiftc "${swift[@]}" "${depth_sources[@]}" tests/SenseTest.swift -o "$out/sense-report"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$out/modules" \
    -import-objc-header Shared/Headers/PXIeSupport.h Host/Analog/AnalogTiming.swift tests/ReferenceTime.swift -o "$out/reference-test"
"$out/reference-test"
sense_out=$(mktemp -d "$out/sense-wire-XXXXXX")
"$out/sense-report" "$out/sense.bin" "$sense_out/examples.json"
python3 -B tests/verify_sense.py "$sense_out/examples.json"
# The wire images in this unique temporary directory have a single
# consumer. Keep decoded recordings and reports for the later CLI tests.
passive_dir=$(mktemp -d "$out/passive-XXXXXX")
for receiver in passive passive_wire; do
    xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 "tests/$receiver.cpp" -o "$out/$receiver"
done
"$out/passive" "$passive_dir/choices.bin"
"$out/passive_wire" "$passive_dir"
xcrun --sdk macosx swiftc -O "${swift[@]}" "${depth_sources[@]}" tests/PassiveTest.swift -o "$out/passive-replay"
"$out/passive-replay" "$passive_dir" | tee "$passive_dir/paths"
passive_files=$(tail -n 1 "$passive_dir/paths")
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/input_receiver.cpp -o "$out/input-receiver"
"$out/input-receiver" "$passive_dir/receiver.bin"
xcrun --sdk macosx swiftc -O "${swift[@]}" "${depth_sources[@]}" tests/InputTest.swift -o "$out/input-audit"
"$out/input-audit" "$passive_dir/receiver.bin" "$passive_dir"
rm "$passive_dir/receiver.bin"
mkdir "$passive_dir/split-input"
"$out/input-receiver" "$passive_dir/split-input.bin" --mixed
"$out/input-audit" "$passive_dir/split-input.bin" "$passive_dir/split-input" --mixed
rm "$passive_dir/split-input.bin"
python3 -B tests/verify_input.py "$passive_dir"
segments=$(mktemp -d "$passive_dir/segments-XXXXXX")
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/segmented_wire.cpp -o "$out/segmented-wire"
"$out/segmented-wire"
for n in 1 4 8 16; do "$out/segmented-wire" "$n" "$segments/$n.bin"; done
for j in 1 2 3; do
    n=$((1<<(j-1)))
    "$out/segmented-wire" "$n" "$segments/$n-$j.bin" "$j" "$((j+1))"
done
"$out/segmented-wire" 2 "$segments/2-2-h.bin" 2 3 3
xcrun --sdk macosx swiftc -O -whole-module-optimization "${swift[@]}" "${depth_sources[@]}" tests/SegmentTest.swift -o "$out/segment-audit"
"$out/segment-audit" "$segments"
# The first eight mock transfers have been audited. Keep the decoded
# fixtures and release the input files before the 16-slot renewal.
rm "$segments/2-2-h.bin" "$segments/1.bin" "$segments/4.bin" "$segments/8.bin" "$segments/16.bin" "$segments/1-1.bin" "$segments/2-2.bin" "$segments/4-3.bin"
renew=$(mktemp -d "$segments/renew-XXXXXX")
"$out/segmented-wire" 16 "$renew/16-1.bin" 1 2
"$out/segment-audit" "$renew" renew16
rm "$renew/16-1.bin"
python3 -B tests/verify_segments.py "$renew" --renew16
rm "$renew/segments-16-1.fixture"
series=$(mktemp -d "$segments/pairs-XXXXXX")
"$out/segmented-wire" series "$series/series4.bin"
"$out/segment-audit" "$series" series
python3 -B tests/verify_series.py "$series"
rm "$series/series4.bin" "$series"/pair-{1,2,3,4}.{json,fixture}
rmdir "$series"
bash tests/completed_input.sh "$out/segmented-wire" "$out/segment-audit" "$segments"
extended=$(mktemp -d "$segments/long-wait-XXXXXX")
"$out/segmented-wire" wait > "$extended/events.txt"
tail -1 "$extended/events.txt"
for ms in 100 200; do "$out/segmented-wire" wait "$ms" "$extended/wait$ms.bin"; done
"$out/segment-audit" "$extended" wait
python3 -B tests/verify_segments.py "$extended" --wait
# The two input files are local simulator messages. Keep their decoded
# receipts and event witnesses, as with the completed-arm tests above.
rm "$extended/wait100.bin" "$extended/wait200.bin"
rm "$extended/segments-wait100.fixture" "$extended/segments-wait200.fixture"
spaced=$(mktemp -d "$segments/long-hold-XXXXXX")
"$out/segmented-wire" hold-window > "$spaced/events.txt"
tail -1 "$spaced/events.txt"
"$out/segmented-wire" long-sixteen "$spaced/wait200.bin"
"$out/segment-audit" "$spaced" long-sixteen
rm "$spaced/wait200.bin"
python3 -B tests/verify_segments.py "$spaced" --long-sixteen
rm "$spaced/segments-wait200.fixture"
for receiver in return manual manual_wire termination local_slots oscillator clock_input burst burst_wire joint_burst_index joint_train_index joint_burst joint_burst_wire; do
    xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 "tests/$receiver.cpp" -o "$out/$receiver"
done
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 -DPXIE_TEST_PAGES=1 -Itests/driverkit_dma tests/manual_wire.cpp -o "$out/manual-pooled"
python3 -B tests/verify_page_reuse.py "$out/manual_wire" "$out/manual-pooled"
"$out/termination"
"$out/burst"
burst_dir=$(mktemp -d "$out/comparator-XXXXXX")
"$out/burst_wire" "$burst_dir/pages.bin"
xcrun --sdk macosx swiftc -O -whole-module-optimization "${swift[@]}" "${depth_sources[@]}" tests/BurstTests.swift -o "$out/burst-audit"
"$out/burst-audit" "$burst_dir/pages.bin" "$burst_dir"
rm "$burst_dir/pages.bin"
# Synthetic interleaved endpoint evidence for the single-arm shared comparator.
"$out/joint_burst_index"
"$out/joint_train_index"
"$out/joint_burst"
if [[ -f build/verified-v108/v108-A-calibration.json ]]; then
    python3 -B tests/verify_joint_grid.py --archive build/verified-v108 --session 108 --planner "$out/bandwidth" --grid "$out/joint_burst" > "$burst_dir/serial-108.json"
fi
"$out/oscillator"
"$out/clock_input"
"$out/joint_burst_wire"
"$out/joint_burst_wire" "$burst_dir/paired4.bin"
quad="$fast/test-AB-four.pxjoint"
xcrun --sdk macosx swiftc -O -whole-module-optimization "${swift[@]}" "${depth_sources[@]}" tests/JointBurstTests.swift -o "$out/joint-burst-audit"
"$out/joint-burst-audit" "$burst_dir/paired4.bin" "$quad"
python3 -B tests/verify_joint_burst.py "$quad"
rm "$burst_dir/paired4.bin"
if [[ "$joint_series" == 1 ]]; then
    bash tests/joint_series.sh "$out/joint_burst_wire" "$out/joint-burst-audit"
fi
"$out/manual"
"$out/return"
slots_dir=$(mktemp -d "$out/local-slots-XXXXXX")
"$out/local_slots" "$slots_dir/pages.bin"
xcrun --sdk macosx swiftc -O -whole-module-optimization "${swift[@]}" "${depth_sources[@]}" tests/LocalSlotsTest.swift -o "$out/local-slots"
"$out/local-slots" "$slots_dir/pages.bin" "$slots_dir"
rm "$slots_dir/pages.bin"
python3 -B tests/verify_local_slots.py "$slots_dir"
"$out/manual_wire" "$passive_dir/manual.bin"
"$out/manual_wire" "$passive_dir/return.bin" --returns
xcrun --sdk macosx swiftc -O "${swift[@]}" "${depth_sources[@]}" tests/ManualTest.swift -o "$out/manual-audit"
"$out/manual-audit" "$passive_dir/manual.bin" "$passive_dir"
rm "$passive_dir/manual.bin"
python3 -B tests/verify_manual.py "$passive_dir"
mkdir "$passive_dir/shifted"
"$out/manual_wire" "$passive_dir/shifted.bin" --positions
"$out/manual-audit" "$passive_dir/shifted.bin" "$passive_dir/shifted" --positions
rm "$passive_dir/shifted.bin"
python3 -B tests/verify_manual.py "$passive_dir/shifted" --positions
mkdir "$passive_dir/small"
"$out/manual_wire" "$passive_dir/small.bin" --small
"$out/manual-audit" "$passive_dir/small.bin" "$passive_dir/small" --small
rm "$passive_dir/small.bin"
python3 -B tests/verify_manual.py "$passive_dir/small" --small
mkdir "$passive_dir/minimum"
"$out/manual_wire" "$passive_dir/minimum.bin" --50mv
"$out/manual-audit" "$passive_dir/minimum.bin" "$passive_dir/minimum" --50mv
rm "$passive_dir/minimum.bin"
python3 -B tests/verify_manual.py "$passive_dir/minimum" --50mv
mkdir "$passive_dir/wide"
"$out/manual_wire" "$passive_dir/wide.bin" --wide
"$out/manual-audit" "$passive_dir/wide.bin" "$passive_dir/wide" --wide
rm "$passive_dir/wide.bin"
python3 -B tests/verify_manual.py "$passive_dir/wide" --wide
mkdir "$passive_dir/again"
"$out/manual_wire" "$passive_dir/again.bin" --again
"$out/manual-audit" "$passive_dir/again.bin" "$passive_dir/again" --again
rm "$passive_dir/again.bin"
python3 -B tests/verify_manual.py "$passive_dir/again" --again
mkdir "$passive_dir/coupled"
"$out/manual_wire" "$passive_dir/coupled.bin" --coupling
"$out/manual-audit" "$passive_dir/coupled.bin" "$passive_dir/coupled" --coupling
rm "$passive_dir/coupled.bin"
python3 -B tests/verify_manual.py "$passive_dir/coupled" --coupling
mkdir "$passive_dir/load"
"$out/manual_wire" "$passive_dir/loaded.bin" --load
"$out/manual-audit" "$passive_dir/loaded.bin" "$passive_dir/load" --load
rm "$passive_dir/loaded.bin"
python3 -B tests/verify_manual.py "$passive_dir/load" --load
mkdir "$passive_dir/mixed"
"$out/manual_wire" "$passive_dir/mixed.bin" --mixed
"$out/manual-audit" "$passive_dir/mixed.bin" "$passive_dir/mixed" --mixed
rm "$passive_dir/mixed.bin"
python3 -B tests/verify_manual.py "$passive_dir/mixed" --mixed
xcrun --sdk macosx swiftc -O "${swift[@]}" "${depth_sources[@]}" tests/ReturnTest.swift -o "$out/return-audit"
"$out/return-audit" "$passive_dir/return.bin" "$passive_dir"
rm "$passive_dir/return.bin"
python3 -B tests/verify_return.py "$passive_dir"
xcrun --sdk macosx swiftc -O "${swift[@]}" "${depth_sources[@]}" tests/CenteredTest.swift -o "$out/centered"
"$out/centered" "$passive_dir" "$passive_files" "$passive_dir/levels"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/tick.cpp -o "$out/tick"
"$out/tick" "$passive_dir/tick.bin"
"$out/tick" --receiver-trace > "$passive_dir/tick.trace"
python3 -B tests/verify_tick_paths.py "$passive_dir/tick.trace" docs/tick-paths-ni.json
xcrun --sdk macosx swiftc "${swift[@]}" "${depth_sources[@]}" tests/TickTest.swift -o "$out/tick-audit"
"$out/tick-audit" "$passive_dir/tick.bin" "$passive_dir/tick.json"
python3 -B tests/verify_tick.py "$passive_dir/tick.bin" "$passive_dir/tick.json"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/paired_start.cpp -o "$out/paired_start"
"$out/paired_start" "$passive_dir/launch.bin"
# Replace the whole bridging-header argument, preserving every source path.
joint_sources=("${swift[@]}")
wait_sources=("${swift[@]}")
for i in "${!swift[@]}"; do
    if [[ "${swift[i]}" == Shared/Headers/PXIeSupport.h ]]; then
        joint_sources[i]=tests/JointFixture.h
        wait_sources[i]=tests/RingShim.h
    fi
done
xcrun --sdk macosx swiftc "${joint_sources[@]}" "${depth_sources[@]}" tests/StartTransferTest.swift tests/LaunchTests.swift -o "$out/launch-audit"
"$out/launch-audit" "$passive_dir/launch.bin" "$passive_dir/launch.json"
python3 -B tests/verify_launch.py "$passive_dir/launch.bin" "$passive_dir/launch.json"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/comparator_start.cpp -o "$out/comparator-start"
xcrun --sdk macosx swiftc "${swift[@]}" "${depth_sources[@]}" tests/ComparatorTests.swift -o "$out/comparator-check"
start_case="$passive_dir/comparator"
"$out/comparator-start" "$start_case.bin"
"$out/comparator-check" "$start_case.bin" "$start_case.json" "$start_case-tables.json"
python3 -B tests/verify_comparator_start.py "$start_case.bin" "$start_case.json" "$start_case-tables.json"
gate_case="$passive_dir/gate"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/joint_gate.cpp -o "$out/joint-gate"
"$out/joint-gate" "$gate_case.bin"
xcrun --sdk macosx swiftc "${joint_sources[@]}" "${depth_sources[@]}" tests/StartTransferTest.swift tests/JointGateTests.swift -o "$out/check-gate"
"$out/check-gate" "$gate_case.bin" "$gate_case.json" "$gate_case-tables.json"
python3 -B tests/verify_joint_gate.py "$gate_case.bin" "$gate_case.json" "$gate_case-tables.json"
# Both inputs and directions. Keep one complete 40 s run and a short stop
# per stimulus. Recompute comparator settings from the numeric image, then
# compare the archived DMA windows byte for byte with the original reports.
stepdir=$(mktemp -d "$out/step-stream-XXXXXX")
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/stream_step.cpp -o "$out/stream_step"
"$out/stream_step" "$stepdir/original.bin"
xcrun --sdk macosx swiftc -O -whole-module-optimization "${swift[@]}" "${depth_sources[@]}" tests/StepRingTests.swift -o "$out/step-reader"
"$out/step-reader" "$stepdir" "$stepdir/original.bin"
python3 -B tests/verify_stream_step.py "$stepdir/original.bin" "$stepdir"
# Compare every calibrated high-Z 1 V input wait with independent Swift and
# Python decoders, including both zero-window commits and triggered DMA.
waitdir=$(mktemp -d "$out/wait-stream-XXXXXX")
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/stream_wait.cpp -o "$out/stream_wait"
"$out/stream_wait" "$waitdir/original.bin"
xcrun --sdk macosx swiftc -O -whole-module-optimization -D PXIE_TEST_PREVIEW "${wait_sources[@]}" "${depth_sources[@]}" tests/WaitRingTests.swift tests/WaitRangeTests.swift tests/ThresholdTests.swift -o "$out/wait-reader"
"$out/wait-reader" "$waitdir" "$waitdir/original.bin"
python3 -B tests/verify_stream_wait.py "$waitdir/original.bin" "$waitdir"
"$out/stream_wait" "$waitdir/ranges.bin" --ranges
"$out/wait-reader" "$waitdir" "$waitdir/ranges.bin" --ranges
python3 -B tests/verify_wait_ranges.py "$waitdir/ranges.bin" "$waitdir"
"$out/stream_wait" "$waitdir/levels.bin" --levels
python3 -B tests/verify_thresholds.py "$out/wait-reader" "$waitdir/levels.bin"
"$out/wait-reader" "$waitdir" "$waitdir/levels.bin" --levels
python3 -B tests/verify_wait_ranges.py "$waitdir/levels.bin" "$waitdir" --levels
# Exercise the second clock at the same count. Replaying either half
# under the other rate must fail, including zero-window completions.
short_wait=$(mktemp -d "$out/wait-twenty-XXXXXX")
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 -DPXIE_WAIT_TWENTY=1 tests/stream_wait.cpp -o "$out/wait-twenty"
"$out/wait-twenty" --layout
"$out/wait-twenty" "$short_wait/original.bin"
"$out/wait-reader" "$short_wait" "$short_wait/original.bin" --20
python3 -B tests/verify_stream_wait.py "$short_wait/original.bin" "$short_wait" --20
"$out/wait-twenty" "$short_wait/levels.bin" --levels
"$out/wait-reader" "$short_wait" "$short_wait/levels.bin" --levels --20
python3 -B tests/verify_wait_ranges.py "$short_wait/levels.bin" "$short_wait" --levels --20
for mode in ${extra[@]+"${extra[@]}"}; do
    if [[ "$mode" == --ni && -x build/scope-venv/bin/python ]]; then
        build/scope-venv/bin/python -B tools/trace_probe.py build/ni-linux
        build/scope-venv/bin/python -B tools/trace_probe_route.py build/ni-linux
        build/scope-venv/bin/python -B tools/trace_phase_clock.py build/ni-linux > "$out/phase-clock-ni.json"
        cmp docs/phase-clock-ni.json "$out/phase-clock-ni.json"
        build/scope-venv/bin/python -B tools/trace_tick.py build/ni-linux > "$out/tick-ni.json"
        cmp docs/tick-ni.json "$out/tick-ni.json"
        build/scope-venv/bin/python -B tools/trace_tick.py build/ni-linux --tone > "$out/tone-ni.json"
        cmp docs/tone-ni.json "$out/tone-ni.json"
        build/scope-venv/bin/python -B tools/trace_tick_paths.py build/ni-linux > "$out/tick-paths-ni.json"
        cmp docs/tick-paths-ni.json "$out/tick-paths-ni.json"
        # NI-MRU is an optional fifth package and is never installed on the Mac.
        if [[ -e build/ni-linux/ni-mru-dkms_26.8.0.49403-0+f251_amd64.deb ]]; then
            build/scope-venv/bin/python -B tools/trace_mru.py build/ni-linux > "$out/routing-mru-ni.json"
            cmp docs/routing-mru-ni.json "$out/routing-mru-ni.json"
            build/scope-venv/bin/python -B tools/trace_route_requests.py build/ni-linux > "$out/routing-requests-ni.json"
            cmp docs/routing-requests-ni.json "$out/routing-requests-ni.json"
            build/scope-venv/bin/python -B tools/trace_route_fields.py build/ni-linux > "$out/routing-fields-ni.json"
            cmp docs/routing-fields-ni.json "$out/routing-fields-ni.json"
            build/scope-venv/bin/python -B tools/trace_route_clocks.py build/ni-linux > "$out/routing-clocks-ni.json"
            cmp docs/routing-clocks-ni.json "$out/routing-clocks-ni.json"
            build/scope-venv/bin/python -B tools/trace_front_io.py build/ni-linux > "$out/front-io-ni.json"
            cmp docs/front-io-ni.json "$out/front-io-ni.json"
            build/scope-venv/bin/python -B tools/trace_pfi_tdc.py build/ni-linux > "$out/pfi-tdc-ni.json"
            cmp docs/pfi-tdc-ni.json "$out/pfi-tdc-ni.json"
        fi
        build/scope-venv/bin/python -B tools/trace_trig_connector.py build/ni-linux "$out/tomic_trig_bnc" > "$out/bnc-ni.json"
        cmp docs/trig-bnc-ni.json "$out/bnc-ni.json"
        build/scope-venv/bin/python -B tools/trace_trigger_filter.py build/ni-linux "$out/tomic_trigger_filter" > "$out/filter-ni.json"
        cmp docs/trigger-filter-ni.json "$out/filter-ni.json"
        build/scope-venv/bin/python -B tools/trace_temperature.py build/ni-linux > "$out/temperature-ni.json"
        cmp docs/temperature-ni.json "$out/temperature-ni.json"
        build/scope-venv/bin/python -B tools/trace_adc_balance.py build/ni-linux
        build/scope-venv/bin/python -B tools/trace_adc_front.py build/ni-linux
        build/scope-venv/bin/python -B tools/trace_quad_reference.py build/ni-linux
        build/scope-venv/bin/python -B tools/trace_external_clock.py build/ni-linux > "$out/external-clock-ni.json"
        cmp docs/external-clock-ni.json "$out/external-clock-ni.json"
        build/scope-venv/bin/python -B tools/trace_cablesense.py build/ni-linux > "$out/cablesense-ni.json"
        cmp docs/cablesense-ni.json "$out/cablesense-ni.json"
        build/scope-venv/bin/python -B tools/trace_double_window.py build/ni-linux > "$ringdir/wide-ni.json"
        cmp docs/double-window-ni.json "$ringdir/wide-ni.json"
        build/scope-venv/bin/python -B tools/trace_slow_sweep.py build/ni-linux --bulk --all > "$ringdir/bulk-ni.json"
        cmp docs/bulk-window-ni.json "$ringdir/bulk-ni.json"
        build/scope-venv/bin/python -B tools/trace_slow_sweep.py build/ni-linux --turns --verify docs/bulk-turn-ni.json
        build/scope-venv/bin/python -B tools/trace_slow_sweep.py build/ni-linux --large --verify docs/large-turn-ni.json
        build/scope-venv/bin/python -B tools/trace_slow_sweep.py build/ni-linux --eight --verify docs/v287-ni-8m.json
        build/scope-venv/bin/python -B tools/trace_slow_sweep.py build/ni-linux --rolling --verify docs/rolling-speed-ni.json
        build/scope-venv/bin/python -B tools/trace_ram_seek.py build/ni-linux > "$ringdir/ram-seek-ni.json"
        cmp docs/v285-ram-seek-ni.json "$ringdir/ram-seek-ni.json"
        build/scope-venv/bin/python -B tools/trace_edge_wait.py build/ni-linux "$out/segmented" "$extended/events.txt" > "$extended/ni.json"
        cmp docs/edge-wait-ni.json "$extended/ni.json"
        build/scope-venv/bin/python -B tools/trace_holdoff.py build/ni-linux --wait > "$spaced/ni.json"
        cmp docs/long-hold-ni.json "$spaced/ni.json"
        build/scope-venv/bin/python -B tools/trace_interval_windows.py build/ni-linux "$out/segmented" "$spaced/events.txt" > "$spaced/positions.json"
        cmp docs/long-hold-reads-ni.json "$spaced/positions.json"
        build/scope-venv/bin/python -B tools/trace_compare_start.py build/ni-linux > "$start_case-ni.json"
        cmp docs/comparator-start-ni.json "$start_case-ni.json"
        build/scope-venv/bin/python -B tools/trace_joint_gate.py build/ni-linux > "$gate_case-ni.json"
        cmp docs/joint-gate-ni.json "$gate_case-ni.json"
        build/scope-venv/bin/python -B tools/trace_latches.py build/ni-linux > "$gate_case-latches.json"
        cmp docs/latches-ni.json "$gate_case-latches.json"
        build/scope-venv/bin/python -B tools/trace_stream_gate.py build/ni-linux "$short_wait"/level-*/A.pxstream --fixture > "$short_wait/fetch.json"
        python3 -B -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["checkedCodes"]==18723840 and len(r["recordings"])==60' "$short_wait/fetch.json"
    fi
done
bash ScopeDesk/Native/test.sh --reuse "$fast" "$duodir/replay" "$passive_files" "$passive_dir" "$out/edge" "$ringdir" "$segments"
"$PWD/build/ScopeDesk/native-test/native" --short-choices "$out"/edge/short-*/test-?.pxedge
"$PWD/build/ScopeDesk/native-test/native" --burst "$burst_dir/A.pxburst" "$burst_dir/B.pxburst"
python3 -B tests/verify_saved_front.py "$PWD/build/ScopeDesk/native-test/native" "$fast/test-A.pxedge" \
    "$fast/test-B.pxfast" "$burst_dir/A.pxburst" "$quad" --native
startdir=$(mktemp -d "$out/duo-start-XXXXXX")
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/stream_start.cpp -o "$out/stream_start"
"$out/stream_start" "$startdir"
"$out/check-duo" "$startdir" "$startdir/replay" --paired-start
python3 -B tests/verify_start_stream.py "$startdir" "$startdir/replay"
"$PWD/build/ScopeDesk/native-test/native" --start-streams "$startdir"/replay/*/AB.pxduo
gated=$(mktemp -d "$out/paired-gate-XXXXXX")
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/gated_duo.cpp -o "$out/gated-duo"
"$out/gated-duo" "$gated"
"$out/check-duo" "$gated" "$gated/replay" --gated
"$PWD/build/ScopeDesk/native-test/native" --gated-streams "$gated" "$gated/replay"
python3 -B tests/verify_gated_duo.py "$gated" "$gated/replay"
"$PWD/build/ScopeDesk/native-test/native" --stream-front-files "$short_wait/level-0-0-3/A.pxstream" "$gated/replay/short/AB.pxduo"
"$PWD/build/ScopeDesk/native-test/native" --stream-arrays "$short_wait/level-0-0-3/A.pxstream" "$gated/replay/short/AB.pxduo"
python3 -B tests/verify_stream_front_detail.py --fixture "$short_wait/level-0-0-3/A.pxstream" "$gated/replay/short/AB.pxduo"
step_pair=$(mktemp -d "$out/paired-step-XXXXXX")
"$out/gated-duo" "$step_pair" --step
"$out/check-duo" "$step_pair" "$step_pair/replay" --gated 20 --step
"$PWD/build/ScopeDesk/native-test/native" --gated-streams "$step_pair" "$step_pair/replay" --step
python3 -B tests/verify_gated_duo.py "$step_pair" "$step_pair/replay" 20 1042 --step
for mode in ${extra[@]+"${extra[@]}"}; do
    if [[ "$mode" == --ni && -x build/scope-venv/bin/python ]]; then
        build/scope-venv/bin/python -B tools/trace_stream_gate.py build/ni-linux "$gated"/replay/{short,full}/AB.pxduo --fixture > "$gated/reader.json"
        python3 -B -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["checkedCodes"]==32102400 and len(d["recordings"])==4' "$gated/reader.json"
    fi
done
# A full controller transaction stays in memory. The replay path uses
# early stops to exercise both launch types with bounded disk usage.
for seconds in 150 900; do
    pulse=$(mktemp -d "$out/paired-pulse-$seconds-XXXXXX")
    analog=$(mktemp -d "$out/paired-edge-$seconds-XXXXXX")
    xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 -DPXIE_SHARED_SECONDS="$seconds" tests/stream_start.cpp -o "$pulse/run"
    "$pulse/run" "$pulse"
    "$out/check-duo" "$pulse" "$pulse/replay" --paired-start "$seconds"
    python3 -B tests/verify_start_stream.py "$pulse" "$pulse/replay" "$seconds"
    "$PWD/build/ScopeDesk/native-test/native" --start-streams "$pulse"/replay/*/AB.pxduo
    xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 -DPXIE_SHARED_SECONDS="$seconds" tests/gated_duo.cpp -o "$analog/run"
    "$analog/run" "$analog"
    "$out/check-duo" "$analog" "$analog/replay" --gated "$seconds"
    "$PWD/build/ScopeDesk/native-test/native" --gated-streams "$analog" "$analog/replay"
    python3 -B tests/verify_gated_duo.py "$analog" "$analog/replay" "$seconds" 65
    # Reuse the same controller with four independent input presets.
    mixed=$(mktemp -d "$out/paired-split-$seconds-XXXXXX")
    if [[ "$seconds" == 150 ]]; then
        "$analog/run" "$mixed" --grid
        python3 -B tests/verify_gate_presets.py "$mixed"
        "$analog/run" "$mixed" --split
    else
        "$analog/run" "$mixed" --width
    fi
    "$out/check-duo" "$mixed" "$mixed/replay" --gated "$seconds"
    "$PWD/build/ScopeDesk/native-test/native" --gated-streams "$mixed" "$mixed/replay"
    python3 -B tests/verify_gated_duo.py "$mixed" "$mixed/replay" "$seconds" 65
    if [[ "$seconds" == 900 ]]; then
        # Check both offset and coupling tags on the short and idle paths.
        shifted=$(mktemp -d "$out/paired-held-$seconds-XXXXXX")
        "$analog/run" "$shifted" --held-grid
        python3 -B tests/verify_gate_offsets.py "$shifted"
        "$analog/run" "$shifted" --held
        "$out/check-duo" "$shifted" "$shifted/replay" --gated "$seconds" --held
        "$PWD/build/ScopeDesk/native-test/native" --gated-streams "$shifted" "$shifted/replay" --held
        python3 -B tests/verify_gated_duo.py "$shifted" "$shifted/replay" "$seconds" 65 --held
        if [[ " ${extra[*]-} " == *" --ni "* && -x build/scope-venv/bin/python ]]; then
            build/scope-venv/bin/python -B tools/trace_stream_gate.py build/ni-linux "$shifted"/replay/{short,full}/AB.pxduo --fixture > "$shifted/reader.json"
            python3 -B -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["checkedCodes"]==2088960 and len(d["recordings"])==4' "$shifted/reader.json"
        fi
    fi

    if [[ "$seconds" == 900 ]]; then
        # Check each termination at setup, in both receipts and after restoring the front.
        loads=$(mktemp -d "$out/paired-loaded-$seconds-XXXXXX")
        "$analog/run" "$loads" --loaded-grid
        python3 -B tests/verify_gate_loads.py "$loads"
        "$analog/run" "$loads" --loaded
        "$out/check-duo" "$loads" "$loads/replay" --gated "$seconds" --loaded
        "$PWD/build/ScopeDesk/native-test/native" --gated-streams "$loads" "$loads/replay" --loaded
        python3 -B tests/verify_gated_duo.py "$loads" "$loads/replay" "$seconds" 65 --loaded
        if [[ " ${extra[*]-} " == *" --ni "* && -x build/scope-venv/bin/python ]]; then
            build/scope-venv/bin/python -B tools/trace_stream_gate.py build/ni-linux "$loads"/replay/{short,full}/AB.pxduo --fixture > "$loads/reader.json"
            python3 -B -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["checkedCodes"]==2088960 and len(d["recordings"])==4' "$loads/reader.json"
        fi
    fi
    if [[ "$seconds" == 150 ]]; then
        # Include one full relative grid and a pair of different spans.
        fraction=$(mktemp -d "$out/paired-level-$seconds-XXXXXX")
        "$analog/run" "$fraction" --level-grid
        python3 -B tests/verify_gate_levels.py "$fraction"
        "$analog/run" "$fraction" --level
        "$out/check-duo" "$fraction" "$fraction/replay" --gated "$seconds" --level
        "$PWD/build/ScopeDesk/native-test/native" --gated-streams "$fraction" "$fraction/replay" --level
        python3 -B tests/verify_gated_duo.py "$fraction" "$fraction/replay" "$seconds" 65 --level
        if [[ " ${extra[*]-} " == *" --ni "* && -x build/scope-venv/bin/python ]]; then
            build/scope-venv/bin/python -B tools/trace_stream_gate.py build/ni-linux "$fraction"/replay/{short,full}/AB.pxduo --fixture > "$fraction/reader.json"
            python3 -B -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["checkedCodes"]==2088960 and len(d["recordings"])==4' "$fraction/reader.json"
        fi
    fi
    for mode in ${extra[@]+"${extra[@]}"}; do
        if [[ "$mode" == --ni && -x build/scope-venv/bin/python ]]; then
            build/scope-venv/bin/python -B tools/trace_stream_gate.py build/ni-linux "$analog"/replay/{short,full}/AB.pxduo --fixture > "$analog/reader.json"
            python3 -B -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["checkedCodes"]==2088960 and len(d["recordings"])==4' "$analog/reader.json"
        fi
    done
done
python3 -B tests/verify_burst.py "$burst_dir" --csv
"$PWD/build/ScopeDesk/native-test/native" --shared-trigger-list "$quad"
python3 -B tools/verify_trigger_list.py "$quad" "$quad.csv" --fixture
"$PWD/build/ScopeDesk/native-test/native" --four-input
"$PWD/build/ScopeDesk/native-test/native" --four-input-list "$four_input"
"$PWD/build/ScopeDesk/native-test/native" --page-check "$four_input" "$fast/test-A.pxfast"
"$PWD/build/ScopeDesk/native-test/native" --page-change-tests "$four_input"
python3 -B tools/verify_trigger_list.py "$four_input" "$four_input.csv" --fixture
if [[ -f build/verified-v100/v100-A-front.json && -f build/verified-v102/v102-A-front.json &&
      -f build/verified-v105/v105-A-front.json && -f build/verified-v108/v108-A-front.json ]]; then
    python3 -B tests/sense_history.py "$out/sense" > "$sense_out/history.json"
    cmp docs/sense-history.json "$sense_out/history.json"
fi
compile_scope_test() {
    local selection=$1 level
    local -a flags=()
    if [[ $selection != off ]]; then flags+=(-D PXIE_TOPAZ_CLIENT); fi
    if [[ $selection == *A* ]]; then flags+=(-D PXIE_TOPAZ_A); fi
    if [[ $selection == *B* ]]; then flags+=(-D PXIE_TOPAZ_B); fi
    if [[ $selection == AB[0-9]* ]]; then
        level=${selection#AB}
        if ((level >= 9)); then flags+=(-D PXIE_SURVEY); fi
        if ((level >= 11)); then flags+=(-D PXIE_TOMIC); fi
        if ((level >= 13)); then flags+=(-D PXIE_FIFO); fi
        if ((level >= 14)); then flags+=(-D PXIE_RESPONSE); fi
        if ((level >= 15)); then flags+=(-D PXIE_DMA_MAP); fi
        if ((level >= 16)); then flags+=(-D PXIE_DMA_LINK); fi
        if ((level >= 17)); then flags+=(-D PXIE_DMA_WIDE); fi
        if ((level >= 18)); then flags+=(-D PXIE_DMA_STAMP "${depth_sources[@]}"); fi
    fi
    xcrun --sdk macosx swiftc "${swift[@]}" ${flags[@]+"${flags[@]}"} tests/ScopeTests.swift -o "$out/check-$selection"
}

# Limit concurrent compiler processes and keep every test run serial. A
# failed build must never fall back to a previous executable on disk.
selections=(off A B AB AB9 AB11 AB13 AB14 AB15 AB16 AB17 AB94)
for ((i=0;i<${#selections[@]};i+=3)); do
    batch=("${selections[@]:i:3}")
    jobs_scope=()
    for selection in "${batch[@]}"; do
        compile_scope_test "$selection" &
        jobs_scope+=("$!")
    done
    failed=0
    for pid in "${jobs_scope[@]}"; do
        wait "$pid" || failed=1
    done
    if ((failed)); then exit 1; fi
    for selection in "${batch[@]}"; do "$out/check-$selection"; done
done
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    Shared/Scope.swift Shared/Acquisition.swift Shared/CaptureQueue.swift tests/CaptureQueueTests.swift -o "$out/check-queue"
"$out/check-queue"
xcrun --sdk macosx swiftc -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    Shared/Scope.swift Shared/Acquisition.swift Shared/Waveform.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift \
    tests/CaptureArchiveTests.swift -o "$out/check-archive"
# Full playback of long streams benefits from the same optimizer as PXIeHost.
# -O retains precondition checks (do not use -Ounchecked).
xcrun --sdk macosx swiftc -O -whole-module-optimization -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    Shared/Scope.swift Shared/Acquisition.swift Shared/Waveform.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift \
    -import-objc-header Shared/Headers/PXIeSupport.h Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift Host/DMA/DMAEvents.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/DMA/DMAWave.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift \
    Host/DMA/StreamBlocks.swift Host/Trigger/StartProof.swift Host/Recording/RingArchive.swift Host/Recording/StreamMemory.swift Host/Recording/Playback.swift Host/Recording/DepthArchive.swift tests/PlaybackTests.swift -o "$out/check-playback"
# Keep CLI tests separate from the GUI and from the signed development client.
echo 'enum ScopeApp { static func main() { fatalError("headless tests") } }' > "$out/NoPanel.swift"
xcrun --sdk macosx swiftc -O -whole-module-optimization "${swift[@]}" Host/Host.swift Host/ExtensionRequest.swift "${depth_sources[@]}" Host/UI/FrontEnd.swift Host/Recording/LaneExport.swift "$out/NoPanel.swift" -o "$out/cli"
python3 -B tests/verify_reference.py "$out/cli" --capture "$burst_dir/A.pxburst" "$burst_dir/B.pxburst"
python3 -B tests/verify_analog_lanes.py "$out/cli" "$burst_dir/A.pxburst" "$burst_dir/B.pxburst"
python3 -B tests/verify_step_ranges.py "$out/cli" "$burst_dir/A.pxburst" "$burst_dir/B.pxburst" "$quad"
# Repeat with the other physical input on each card and both extreme levels.
# Keep the shared test independent of these selectable local stimuli.
other_burst=$(mktemp -d "$out/comparator-other-XXXXXX")
"$out/burst_wire" "$other_burst/pages.bin" --alternate
"$out/burst-audit" "$other_burst/pages.bin" "$other_burst" --alternate
rm "$other_burst/pages.bin"
"$PWD/build/ScopeDesk/native-test/native" --burst "$other_burst/A.pxburst" "$other_burst/B.pxburst"
python3 -B tests/verify_burst.py "$other_burst" --csv --alternate
# Exercise non-default ranges and filters in both CLI indexes. The
# calibration, trigger and step metadata must describe the same input.
for record in "$other_burst"/{A,B}.pxburst; do
    "$out/cli" step-audit "$record" > "$record.json"
    python3 -B tools/verify_burst_response.py "$record" --report "$record.json" > /dev/null
    rm "$record.json"
done
python3 -B tests/verify_step_ranges.py "$out/cli" "$other_burst"/{A,B}.pxburst
rm "$other_burst"/{A,B}.pxburst{,.csv}
rmdir "$other_burst"
# A1 falling at -40 mV, with a separate digital listener. The unmodified
# four-step frame above still uses the original A0 rising zero-level key.
steps_dir=$(mktemp -d "$out/shared-steps-XXXXXX")
steps_file="$steps_dir/steps.pxjoint"
"$out/joint_burst_wire" "$steps_dir/pages.bin" --alternate
"$out/joint-burst-audit" "$steps_dir/pages.bin" "$steps_file" --alternate
rm "$steps_dir/pages.bin"
python3 -B tests/verify_joint_burst.py "$steps_file" --alternate
"$PWD/build/ScopeDesk/native-test/native" --shared-trigger-list "$steps_file"
python3 -B tools/verify_trigger_list.py "$steps_file" "$steps_file.csv" --fixture
python3 -B tests/verify_step_ranges.py "$out/cli" "$steps_file"
rm "$steps_file.csv" "$steps_file"
rmdir "$steps_dir"
python3 -B tests/verify_levels.py "$out/cli" "$passive_dir" "$passive_files" "$passive_dir/levels"
python3 -B tests/verify_split_input.py "$passive_dir/split-input" "$out/cli"
python3 -B tests/verify_segments.py "$segments" "$out/cli"
python3 -B tests/verify_reference.py "$out/cli" --fixture "$fast/test-A.pxedge" "$fast/test-B.pxfast" \
    "$fast/test-AB.pxjoint" "$fast/input-AB.pxjoint" "$fast/split/input-AB.pxjoint" --reject "$duodir/replay/complete/AB.pxduo"
python3 -B tests/verify_duo_codes.py "$out/cli" "$duodir/replay"
python3 -B tests/verify_stream_budget.py --fixtures "$out/cli" "$ringdir" "$duodir/replay"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/stream_plans.cpp -o "$out/stream-plans"
"$out/stream-plans" "$duodir/stream-plans.bin"
runScale="$PWD/$out/scale-test"
(
source ScopeDesk/swift.sh
"${compiler[@]}" -O -whole-module-optimization "${base[@]}" "${sd200[@]}" \
    ScopeDesk/Acquisition/*.swift tests/{StreamPlanFixture,StreamLevelsTest,StreamEdgeLevels}.swift -o "$runScale"
)
"$out/stream-plans" "$duodir/bulk-plans.bin" --bulk
bulkcheck=$(mktemp -d "$ringdir/levels.XXXXXX")
"$runScale" --bulk-levels "$duodir/bulk-plans.bin" "$ringdir" "$bulkcheck"
python3 -B tests/verify_bulk_monitor.py "$bulkcheck"
"$runScale" --large-levels "$duodir/bulk-plans.bin" "$ringdir" "$bulkcheck"
python3 -B tests/verify_bulk_monitor.py "$bulkcheck" --large
"$runScale" --eight-levels "$duodir/bulk-plans.bin" "$ringdir" "$bulkcheck"
python3 -B tests/verify_bulk_monitor.py "$bulkcheck" --eight
"$runScale" --fast-levels "$duodir/bulk-plans.bin" "$ringdir" "$bulkcheck"
python3 -B tests/verify_bulk_monitor.py "$bulkcheck" --fast
"$runScale" --wait 20 "$short_wait"
"$runScale" --wait 40 "$waitdir"
"$runScale" "$duodir/stream-plans.bin" "$ringdir" "$duodir/replay" "$duodir/level-check"
python3 -B tests/verify_stream_levels.py "$out/cli" "$duodir/level-check"
python3 -B tests/verify_preview.py "$duodir/level-check"
python3 -B tests/verify_start_levels.py "$out/cli" "$short_wait" "$waitdir"
if ((duo_full)); then
    # The regular run checks complete controller traces and short files.
    # This path also retains both raw streams through the last window.
    full=$(mktemp -d "$duodir/full-XXXXXX")
    "$out/stream_duo" --full-1250 "$full"
    "$out/check-duo" "$full" "$full/replay" --full-1250
    for n in 4 10 30; do
        pair="$full/replay/time$n/AB.pxduo"
        python3 -B tools/verify_duo.py "$pair" --fixture > "$full/check-$n.json"
        "$duodir/replay-desktop" "$pair" "$full/check-$n.json"
    done
    "$runScale" "$duodir/stream-plans.bin" - "$full/replay" "$full/scaled" --full-1250
    slow=$(mktemp -d "$duodir/slow-XXXXXX")
    "$out/stream_duo" --full-6250 "$slow"
    "$out/check-duo" "$slow" "$slow/replay" --full-6250
    for n in 20 150; do
        pair="$slow/replay/time$n/AB.pxduo"
        python3 -B tools/verify_duo.py "$pair" --fixture > "$slow/check-$n.json"
        "$duodir/replay-desktop" "$pair" "$slow/check-$n.json"
    done
fi
for label in time4 time10 time16 time20 time30 time40 time60 time120 time150 time300 front short complete stop; do
    manifest="$duodir/replay/$label/AB.pxduo"
    "$out/cli" lanes-export "$manifest" "$duodir/csv-$label" > "$duodir/export-$label.json"
    "$out/cli" lanes-audit "$manifest" > "$duodir/lag-$label.json"
    python3 -B tools/package_duo.py "$manifest" "$duodir/csv-$label" --fixture
done
if "$out/cli" lanes-export "$manifest" "$duodir/csv-stop" 2>/dev/null; then exit 1; fi
if "$out/cli" lanes-export "$duodir/replay/stop/A.pxstream" "$duodir/single" 2>/dev/null; then exit 1; fi
xcrun --sdk macosx swiftc "${swift[@]}" -D PXIE_TOPAZ_CLIENT -D PXIE_TOPAZ_A -D PXIE_TOPAZ_B \
    -D PXIE_SURVEY -D PXIE_TOMIC -D PXIE_FIFO -D PXIE_RESPONSE -D PXIE_DMA_MAP -D PXIE_DMA_LINK \
    -D PXIE_DMA_WIDE -D PXIE_DMA_STAMP -D PXIE_TEST_PREVIEW "${depth_sources[@]}" tests/DirectTests.swift tests/SharedTests.swift tests/FeedTests.swift -o "$out/check-direct"
xcrun --sdk macosx swiftc "${swift[@]}" -D PXIE_TOPAZ_CLIENT -D PXIE_TOPAZ_A -D PXIE_TOPAZ_B \
    -D PXIE_SURVEY -D PXIE_TOMIC -D PXIE_FIFO -D PXIE_RESPONSE -D PXIE_DMA_MAP -D PXIE_DMA_LINK \
    -D PXIE_DMA_WIDE -D PXIE_DMA_STAMP "${depth_sources[@]}" tests/NativeScheduleTest.swift -o "$out/check-schedule"
"$out/check-schedule"
pair=$(mktemp -d "$out/direct-XXXXXX")/pair
"$out/stream_blocks" --fixture | "$out/check-direct" "$pair"
{ head -21 "$out/cross-events-report.txt"; "$out/cross-wave" --fixture; } | "$out/check-direct" "$pair-shared" --shared
python3 -B tests/verify_shared_fixture.py "$pair-shared"
xcrun --sdk macosx clang++ "${cc[@]}" -DPXIE_TEST_BACKPLANE=1 tests/depth_capture.cpp -o "$out/depth-capture"
"$out/depth-capture"
"$out/depth-capture" --fixture > "$out/depth.fixture"
xcrun --sdk macosx swiftc -O -whole-module-optimization -warnings-as-errors -module-cache-path "$PWD/build/modules" \
    Shared/Scope.swift Shared/Acquisition.swift Shared/Waveform.swift Shared/CaptureQueue.swift Shared/CaptureArchive.swift \
    -import-objc-header Shared/Headers/PXIeSupport.h Host/DMA/DMALink.swift Host/DMA/DMAStamp.swift Host/DMA/DMAEvents.swift Host/ProbeHistory.swift Host/DMA/FiniteRecord.swift Host/DMA/DMAWave.swift Host/Trigger/CrossTrigger.swift Host/Trigger/CrossTiming.swift \
    Host/DMA/StreamBlocks.swift Host/Trigger/StartProof.swift Host/Recording/RingArchive.swift Host/Recording/StreamMemory.swift Host/Recording/Playback.swift Host/Recording/DepthArchive.swift tests/DepthTests.swift -o "$out/check-depth"
"$out/check-depth" "$out/depth.fixture" "$pair-shared"/v*-session.json "$pair-depth"
python3 -B tests/verify_analog_lanes.py --fixture "$out/cli" "$fast/test-A.pxedge" "$fast/test-B.pxfast" \
    "$out"/edge/short-*/test-?.pxedge
python3 -B tests/verify_paired_export.py --fixture "$out/cli" "$fast/test-AB.pxjoint"
python3 -B tests/verify_paired_export.py --fixture --lags "$out/cli" "$quad"
python3 -B tests/verify_reference.py "$out/cli" --fixture "$quad"
"$out/cli" listener-levels "$quad" > "$fast/listener-four.json"
python3 -B tools/verify_levels.py "$quad" --fixture --levels "$fast/listener-four.json" > "$fast/recomputed-four.json"
if "$out/cli" joint-levels "$quad" 2>/dev/null; then exit 1; fi
python3 -B tools/verify_lane_order.py --summary --fixture "$quad" > "$fast/lanes-four.json"
python3 -B tests/verify_paired_export.py --fixture --lags "$out/cli" "$four_input"
python3 -B tests/verify_reference.py "$out/cli" --fixture "$four_input"
"$out/cli" joint-levels "$four_input" > "$shared_four/joint-table.json"
python3 -B tools/verify_joint_input.py "$four_input" --fixture --levels "$shared_four/joint-table.json" > "$shared_four/recomputed.json"
python3 -B tools/verify_lane_order.py --summary --fixture "$four_input" > "$shared_four/lanes.json"
python3 -B tests/verify_paired_export.py --fixture "$out/cli" "$fast/input-AB.pxjoint"
python3 -B tests/verify_paired_export.py --fixture "$out/cli" "$fast/split/input-AB.pxjoint"
python3 -B tests/verify_paired_export.py --fixture "$out/cli" "$fast/hold/input-AB.pxjoint"
"$out/cli" joint-levels "$fast/input-AB.pxjoint" > "$fast/joint-levels.json"
python3 -B tools/verify_joint_input.py "$fast/input-AB.pxjoint" --fixture --levels "$fast/joint-levels.json" > "$fast/joint-recomputed.json"
if "$out/cli" joint-levels "$fast/test-AB.pxjoint" 2>/dev/null; then exit 1; fi
"$out/cli" listener-levels "$fast/test-AB.pxjoint" > "$fast/listener-levels.json"
python3 -B tools/verify_levels.py "$fast/test-AB.pxjoint" --fixture --levels "$fast/listener-levels.json" > "$fast/listener-recomputed.json"
bash tests/joint_train.sh
bash tests/input_train.sh
python3 -B tests/verify_depth.py "$out/cli" "$pair-depth" "$pair-shared"/v*-session.json
python3 -B tests/verify_ring.py "$ringdir" "$out/cli"
# desk-stream-map and desk-stream-arrays exist only in the integrated
# host. Keep the fixture rejection and every independent byte comparison.
bash build_host.sh --test-desk
python3 -B tests/verify_double_window.py "$ringdir" "$out/desk-files"
python3 -B tests/verify_clock_sweep.py "$ringdir" "$out/cli"
if ((clock_full)); then
    sweepdir=$(mktemp -d "$out/clock-XXXXXX")
    "$out/stream-front" --clock-sweep-full "$sweepdir/full.bin"
    "$out/check-front" "$sweepdir" - "$sweepdir/full.bin" --complete
    python3 -B tests/verify_clock_sweep.py "$sweepdir" "$out/cli" --complete
fi
python3 -B tests/verify_flow.py "$ringdir/flow/A.pxstream" "$out/cli"
if ((long_flow)); then
    for profile in 180 900 last-turn; do
        case "$profile" in 180) seconds=180 ;; *) seconds=900 ;; esac
        flowdir=$(mktemp -d "$out/turns-XXXXXX")
        "$out/stream_ring" "--flow-$profile" | "$out/check-ring" "--flow-$profile" "$flowdir"
        python3 -B tests/verify_flow.py "$flowdir/flow-$seconds/A.pxstream" "$out/cli"
        rm "$flowdir/flow-$seconds/A.pxstream"
    done
fi
python3 -B tests/verify_front_stream.py "$ringdir" "$out/cli"
python3 -B tests/stream_codes.py "$ringdir"
python3 -B tests/verify_transition.py "$ringdir"
python3 -B tests/verify_frontend.py "$out/cli"
python3 -B tools/verify_column_pairs.py
python3 -B tools/verify_stream_clock.py
python3 -B tests/verify_lanes.py "$out/cli" "$ringdir/valid/A.pxstream"
python3 tests/integration.py ${extra[@]+"${extra[@]}"}
