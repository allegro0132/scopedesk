#!/bin/bash
# The default path uses synthetic PCI/driver models. Live inventory and
# read-only handshake checks are separate, explicit modes for a local SD200.
set -euo pipefail
source "$(dirname "$0")/../swift.sh"
case "${1:-panels}" in
    panels|native-panels)
        [[ $# -le 1 || $# == 3 ]] || exit 2
        product=$(mktemp -d "$out/devices.XXXXXX")
        files=("${appSources[@]}")
        if [[ "${1:-}" == native-panels ]]; then
            source ScopeDesk/Native/test-sources.sh
            files+=("${testNativeFlags[@]}" "${testNativeSources[@]}")
        fi
        "${compiler[@]}" -Onone -whole-module-optimization "${files[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskTableFixture,DeskDevicePanels}.swift -o "$product/check"
        if [[ $# == 3 ]]; then
            "$product/check" "$product/screens" "$2" "$3"
        else
            "$product/check" "$product/screens"
        fi
        echo "$product/screens"
        ;;
    groups)
        [[ $# == 3 ]] || exit 2
        product=$(mktemp -d "$out/groups.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskTableFixture,DeskGroupActions}.swift -o "$product/check"
        echo "$product"
        "$product/check" "$product" "$2" "$3"
        ;;
    lifecycle)
        [[ $# == 2 ]] || exit 2
        product=$(mktemp -d "$out/lifecycle.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${modelSources[@]}" \
            ScopeDesk/Tests/DeskLifecycle.swift -o "$product/check"
        "$product/check" "$2"
        ;;
    launch)
        [[ $# == 1 ]] || exit 2
        product=$(mktemp -d "$out/launch.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskLaunchChecks}.swift -o "$product/check"
        "$product/check" "$product" docs/v277-start-pair.json
        echo "$product"
        ;;
    library)
        [[ $# == 2 ]] || exit 2
        product=$(mktemp -d "$out/library.XXXXXX")
        echo "$product"
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskLibraryChecks}.swift -o "$product/check"
        "$product/check" "$product" "$2"
        ;;
    duo-session)
        [[ $# -ge 2 ]] || exit 2
        product=$(mktemp -d "$out/duo-session.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/DeskDuoChecks.swift -o "$product/check"
        "$product/check" "$product" "${@:2}"
        echo "$product"
        ;;
    clock-history)
        [[ $# == 8 ]] || exit 2
        product=$(mktemp -d "$out/clock-history.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskJointChecks}.swift -o "$product/check"
        "$product/check" --clock-history "${@:2}"
        ;;
    joint-session)
        # One setup and one through four files, with up to two switches.
        count=$#
        [[ ${!count} != --model ]] || ((count-=1))
        [[ ${!count} != --stopped ]] || ((count-=1))
        [[ $count -ge 3 && $count -le 6 ]] || exit 2
        product=$(mktemp -d "$out/joint-session.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskJointChecks}.swift -o "$product/check"
        "$product/check" "$product" "${@:2}"
        ;;
    jumps)
        [[ $# == 3 ]] || exit 2
        product=$(mktemp -d "$out/jumps.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskTableFixture,DeskJumpChecks}.swift -o "$product/check"
        "$product/check" "$product/screens" "$2" "$3"
        echo "$product/screens"
        ;;
    jacks|calibration-map)
        [[ $# == 3 ]] || exit 2
        product=$(mktemp -d "$out/$1.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskTableFixture,DeskCalibrationChecks,DeskJackChecks,RAMStreamInput}.swift -o "$product/check"
        if [[ $1 == calibration-map ]]; then
            "$product/check" --tables "$product/screens" "$2" "$3"
        else
            "$product/check" "$product/screens" "$2" "$3"
        fi
        echo "$product/screens"
        ;;
    playback)
        [[ $# -ge 2 ]] || exit 2
        shift
        product=$(mktemp -d "$out/playback.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/DeskRecordChecks.swift -o "$product/check"
        "$product/check" "$product/screens" "$@"
        echo "$product/screens"
        ;;
    signals)
        [[ $# == 1 ]] || exit 2
        product=$(mktemp -d "$out/signals.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskSignalActions}.swift -o "$product/check"
        "$product/check"
        ;;
    clicks)
        [[ $# == 1 ]] || exit 2
        product=$(mktemp -d "$out/clicks.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${modelSources[@]}" \
            ScopeDesk/App/{Theme,DeskFrontGrid,DeskRangePanel}.swift ScopeDesk/Assets/Pulse.swift \
            ScopeDesk/Tests/{DeskDeviceTests,DeskDeviceActions}.swift -o "$product/clicks"
        "$product/clicks"
        ;;
    paths)
        [[ $# == 3 ]] || exit 2
        product=$(mktemp -d "$out/paths.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${modelSources[@]}" \
            ScopeDesk/Tests/{DeskDeviceTests,DeskTableFixture,DeskAnalogChecks}.swift -o "$product/paths"
        "$product/paths" "$2" "$3"
        ;;
    tables)
        [[ $# == 3 ]] || exit 2
        product=$(mktemp -d "$out/tables.XXXXXX")
        "${compiler[@]}" -O -whole-module-optimization -import-objc-header Shared/Headers/PXIeSupport.h \
            Shared/Scope.swift Shared/Acquisition.swift Host/Analog/Calibration.swift Host/Analog/TomicSettings.swift Host/ProbeHistory.swift Host/Analog/TomicTrimReport.swift \
            Host/Analog/AnalogReport.swift Host/Analog/SenseReport.swift ScopeDesk/App/DeskEdgeDraft.swift \
            ScopeDesk/Tests/{DeskTableFixture,DeskEdgeSweep}.swift -o "$product/levels"
        "$product/levels" "$2" "$3"
        ;;
    topology)
        [[ $# == 1 ]] || exit 2
        product=$(mktemp -d "$out/bus.XXXXXX")
        "${compiler[@]}" -D PXIE_DMA_STAMP -import-objc-header Shared/Headers/PXIeSupport.h \
            Host/Chassis.swift Host/Transport.swift Shared/Scope.swift Shared/Acquisition.swift ScopeDesk/Tests/DeskBusInventory.swift \
            -o "$product/check"
        "$product/check"
        ;;
    idle-link)
        [[ $# == 1 ]] || exit 2
        product=$(mktemp -d "$out/idle-link.XXXXXX")
        "${compiler[@]}" -O -whole-module-optimization "${modelSources[@]}" \
            ScopeDesk/Tests/DeskIdleChecks.swift -o "$product/check"
        "$product/check" | tee "$product/idle-link.json"
        ;;
    inventory|linked)
        [[ $# == 1 ]] || exit 2
        product=$(mktemp -d "$out/live.XXXXXX")
        "${compiler[@]}" -Onone -whole-module-optimization "${appSources[@]}" \
            ScopeDesk/Tests/DeskLiveScan.swift -o "$product/check"
        "$product/check" "$1" "$product/$1.png"
        echo "$product/$1.png"
        ;;
    *)
        echo "Usage: bash ScopeDesk/Tests/devices.sh [panels [A.json B.json]|native-panels [A.json B.json]|lifecycle setup-directory|launch|library SD200-folder|duo-session recording-directory... [--render]|clock-history GROUP1...GROUP7|joint-session setup-directory AB.pxjoint... [--stopped] [--model]|jumps A.json B.json|jacks AB.pxduo B.pxstream|calibration-map A.json B.json|playback file...|signals|clicks|topology|inventory|linked|idle-link|paths A.json B.json|tables A.json B.json]" >&2
        exit 2
        ;;
esac
