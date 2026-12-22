#!/bin/bash
set -eu
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p build
swiftFlags=(-O -whole-module-optimization)
if [[ "${1:-}" == --test-desk ]]; then
    # Exercise the integrated host's archive-only commands. Keep every
    # product outside the installation bundles and the normal CLI target.
    TOPAZ_DESK=1 TOPAZ_CARD=AB TOPAZ_CLIENT=1 TOPAZ_SURVEY=1 TOPAZ_TOMIC=1
    TOPAZ_FIFO=1 TOPAZ_RESPONSE=1 TOPAZ_DMA_MAP=1 TOPAZ_DMA_LINK=1
    TOPAZ_DMA_WIDE=1 TOPAZ_DMA_STAMP=1
    swiftFlags=(-Onone -whole-module-optimization)
fi
if [[ "${1:-}" == --refresh ]]; then
    # Infer which API the existing unsigned bundle contains. Do not touch the
    # probe, provisioning profiles or signed copies when updating Swift code.
    TOPAZ_DESK=$(python3 -c "import plistlib;print(int(plistlib.load(open('build/PXIeHost.app/Contents/Info.plist','rb')).get('SD200NativeDesk',False)))")
    options=$(python3 - <<'PY'
from pathlib import Path
import plistlib, re
app = Path('build/PXIeHost.app/Contents')
dext, = (app / 'Library/SystemExtensions').glob('*.dext')
info = plistlib.loads((dext / 'Contents/Info.plist').read_bytes())
if 'PXIeClientProperties' in info['IOKitPersonalities']['PXIeProbe']:
    version = info['CFBundleShortVersionString']
    role = info.get('PXIeTargets')
    if not role and version == '1.6':  # existing v7 development bundle
        match = re.search(r'\((A|B|AB)\)\.', info['OSBundleUsageDescription'])
        role = match[1] if match else None
    # The last entry is the one matching the compiled stamp client.
    # Its ABI number and the Swift version must describe the same build.
    stamp, = re.findall(r'^\s*PXIeStampAPI\s*=\s*(0x[0-9A-Fa-f]{8}),', Path('TopazAPI.h').read_text(), re.M)
    client, = re.findall(r'^\s*static let version = (\d+)\s+static let api = UInt64\(PXIeStampAPI\)', Path('TopazClient.swift').read_text(), re.M)
    if not 18 <= int(client) < 65536 or int(stamp, 16) != 0x51600000 + int(client) - 5:
        raise SystemExit('当前源码的驱动和宿主协议不一致')
    releases = ['1.6','1.8','1.10','1.12','1.13','1.14','1.15','1.16',f'1.{int(client)-1}']
    if version not in releases or role not in ('A', 'B', 'AB'):
        raise SystemExit('现有扩展与本版客户端协议不匹配')
    print(role, *(int(releases.index(version) >= i) for i in range(1, len(releases))))
else:
    print('off 0 0 0 0 0 0 0 0')
PY
)
    read -r TOPAZ_CARD TOPAZ_SURVEY TOPAZ_TOMIC TOPAZ_FIFO TOPAZ_RESPONSE TOPAZ_DMA_MAP TOPAZ_DMA_LINK TOPAZ_DMA_WIDE TOPAZ_DMA_STAMP <<< "$options"
    if [[ "$TOPAZ_CARD" != off ]]; then TOPAZ_CLIENT=1; else TOPAZ_CLIENT=0; fi
fi
if [[ "${TOPAZ_CLIENT:-0}" == 1 ]]; then
    [[ "${TOPAZ_CARD:-}" =~ ^(A|B|AB)$ ]] || exit 2
    swiftFlags+=(-D PXIE_TOPAZ_CLIENT)
    if [[ "${TOPAZ_DMA_STAMP:-0}" == 1 ]]; then swiftFlags+=(-D PXIE_DMA_STAMP); fi
    if [[ "${TOPAZ_DMA_WIDE:-0}" == 1 ]]; then swiftFlags+=(-D PXIE_DMA_WIDE); fi
    if [[ "${TOPAZ_DMA_LINK:-0}" == 1 ]]; then swiftFlags+=(-D PXIE_DMA_LINK); fi
    if [[ "${TOPAZ_DMA_MAP:-0}" == 1 ]]; then swiftFlags+=(-D PXIE_DMA_MAP); fi
    if [[ "${TOPAZ_RESPONSE:-0}" == 1 ]]; then swiftFlags+=(-D PXIE_RESPONSE); fi
    if [[ "${TOPAZ_FIFO:-0}" == 1 ]]; then swiftFlags+=(-D PXIE_FIFO); fi
    if [[ "${TOPAZ_TOMIC:-0}" == 1 ]]; then swiftFlags+=(-D PXIE_TOMIC); fi
    if [[ "${TOPAZ_SURVEY:-0}" == 1 ]]; then swiftFlags+=(-D PXIE_SURVEY); fi
    if [[ "$TOPAZ_CARD" == *A* ]]; then
        swiftFlags+=(-D PXIE_TOPAZ_A)
    fi
    if [[ "$TOPAZ_CARD" == *B* ]]; then
        swiftFlags+=(-D PXIE_TOPAZ_B)
    fi
fi
if [[ "${TOPAZ_DMA_STAMP:-0}" == 1 && "${TOPAZ_CARD:-}" == AB && "${1:-}" != --test-desk ]]; then
    xcrun --sdk macosx clang -target arm64-apple-macosx13.0 -Wall -Wextra -Werror \
        -o build/PXIeAccessCheck tests/deny_client.c -framework IOKit -framework CoreFoundation
    if [[ "${1:-}" == --refresh ]]; then
        mkdir -p build/PXIeHost.app/Contents/Helpers
        cp build/PXIeAccessCheck build/PXIeHost.app/Contents/Helpers/
    fi
fi
hostSources=( Host.swift Chassis.swift Transport.swift Acquisition.swift CaptureQueue.swift CaptureArchive.swift DMAMapping.swift DMALink.swift DMAStamp.swift DMAEvents.swift FiniteRecord.swift DMAWave.swift StreamBlocks.swift DirectCapture.swift Scope.swift Waveform.swift Firmware.swift TopazClient.swift LaunchExchange.swift TriggerPath.swift CrossTrigger.swift CrossTiming.swift TriggerBarrier.swift JointBarrier.swift ReadOnlyFeed.swift StartProof.swift RingArchive.swift DuoRecording.swift RingReader.swift DuoReader.swift NativePrepare.swift FifoSnapshot.swift OffsetResponse.swift
    ScopeApp.swift ScopeInspector.swift TraceArea.swift Playback.swift PlaybackView.swift FrontEnd.swift Calibration.swift TomicSettings.swift TomicTrimReport.swift AnalogReport.swift AnalogTiming.swift AnalogCapture.swift FullAnalog.swift FullEdgeReadout.swift FullAnalogFile.swift PairedAnalog.swift SenseReport.swift PassiveFile.swift InputReport.swift ManualReport.swift BurstReport.swift CenteredLevels.swift StreamLevels.swift StreamProbe.swift DuoClock.swift StreamResponse.swift TickReport.swift LaunchReport.swift ComparatorStart.swift JointGate.swift LaneExport.swift DepthArchive.swift DepthRequest.swift)
if [[ "${TOPAZ_DESK:-0}" == 1 ]]; then
    [[ "${TOPAZ_DMA_STAMP:-0}" == 1 && "${TOPAZ_CLIENT:-0}" == 1 && "${TOPAZ_CARD:-}" == AB ]] || {
        echo "内置 ScopeDesk 需要双卡 DMA 宿主" >&2
        exit 2
    }
    source ScopeDesk/Native/sources.sh
    if [[ "${1:-}" == --test-desk ]]; then
        mkdir -p build/tests
        xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -module-cache-path "$PWD/build/modules" \
            -import-objc-header PXIeSupport.h "${swiftFlags[@]}" "${hostSources[@]}" -o build/tests/desk-files
        exit
    fi
    if [[ "${1:-}" == --typecheck ]]; then
        xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -module-cache-path "$PWD/build/modules" \
            -typecheck -import-objc-header PXIeSupport.h "${swiftFlags[@]}" "${hostSources[@]}"
        exit
    fi
fi
xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -module-cache-path "$PWD/build/modules" \
    -import-objc-header PXIeSupport.h "${swiftFlags[@]}" "${hostSources[@]}" -o build/PXIeHost
if [[ "${1:-}" == --refresh ]]; then
    cp build/PXIeHost build/PXIeHost.app/Contents/MacOS/PXIeHost
    if [[ "$TOPAZ_DESK" == 1 ]]; then
        python3 -B -c "from bundle import BUILD, desk_resources; desk_resources(BUILD / 'PXIeHost.app')"
    fi
fi
