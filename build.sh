#!/bin/bash
set -eu
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
if [[ "$#" == 1 && "$1" == --host-only ]]; then
    exec bash build_host.sh --refresh
fi
if [[ "$#" == 1 && "$1" == --fleet ]]; then
    # AB enables both legacy wire roles. The actual module set comes
    # exclusively from two matching scans of the local 8379 tunnel.
    export TOPAZ_FLEET=1 TOPAZ_RECONNECT=1 CHECK_FPGA=1 IDENTIFY_ATTACHED=1
    export TOPAZ_CLIENT=1 TOPAZ_CARD=AB TOPAZ_SURVEY=1 TOPAZ_TOMIC=1 TOPAZ_FIFO=1
    export TOPAZ_RESPONSE=1 TOPAZ_DMA_MAP=1 TOPAZ_DMA_LINK=1 TOPAZ_DMA_WIDE=1
    export TOPAZ_DMA_STAMP=1 TOPAZ_DESK=1 HOST_ID=com.allegro.pxiehost
    : "${TEAM_ID:?Specify the signing team}" "${TOPAZ_IMAGE:?A verified NI image is required}"
    shift
fi
if [[ "$#" != 0 ]]; then echo "Usage: bash build.sh [--host-only|--fleet]" >&2; exit 2; fi
sdk=$(xcrun --sdk driverkit --show-sdk-path)
mkdir -p build
flags=(-target arm64-apple-driverkit22.0 -isysroot "$sdk" -std=c++17 -fno-exceptions -fno-rtti -Ibuild)
sources=(Driver/PXIeProbe.cpp build/PXIeProbe.iig.cpp)
classes=(PXIeProbe)
iigFlags=(-D__IIG=1)
if [[ "${TOPAZ_DMA_STAMP:-0}" == 1 ]]; then
    [[ "${TOPAZ_DMA_WIDE:-0}" == 1 ]] || { echo "Timestamp transfer requires dual-chain verification" >&2; exit 1; }
    flags+=(-DPXIE_DMA_STAMP=1)
fi
if [[ "${TOPAZ_DMA_WIDE:-0}" == 1 ]]; then
    [[ "${TOPAZ_DMA_LINK:-0}" == 1 ]] || { echo "Dual-chain checks require the descriptor fetch self-test build" >&2; exit 1; }
    flags+=(-DPXIE_DMA_WIDE=1)
fi
if [[ "${TOPAZ_DMA_LINK:-0}" == 1 ]]; then
    [[ "${TOPAZ_DMA_MAP:-0}" == 1 ]] || { echo "Descriptor checks require the buffer mapping self-test" >&2; exit 1; }
    flags+=(-DPXIE_DMA_LINK=1)
fi
if [[ "${TOPAZ_DMA_MAP:-0}" == 1 ]]; then
    [[ "${TOPAZ_RESPONSE:-0}" == 1 ]] || { echo "Mapping tests require the offset response build" >&2; exit 1; }
    flags+=(-DPXIE_DMA_MAP=1)
fi
if [[ "${TOPAZ_RESPONSE:-0}" == 1 ]]; then
    [[ "${TOPAZ_FIFO:-0}" == 1 && "${TOPAZ_CARD:-}" == AB ]] || { echo "Offset response tests require dual-board FIFO" >&2; exit 1; }
    flags+=(-DPXIE_RESPONSE=1)
fi
if [[ "${TOPAZ_FIFO:-0}" == 1 ]]; then
    [[ "${TOPAZ_TOMIC:-0}" == 1 ]] || { echo "FIFO checks require board startup support" >&2; exit 1; }
    flags+=(-DPXIE_FIFO=1)
fi
if [[ "${TOPAZ_TOMIC:-0}" == 1 ]]; then
    [[ "${TOPAZ_SURVEY:-0}" == 1 ]] || { echo "Board startup requires capability checks" >&2; exit 1; }
    flags+=(-DPXIE_TOMIC=1)
fi
if [[ "${TOPAZ_SURVEY:-0}" == 1 ]]; then
    [[ "${TOPAZ_CLIENT:-0}" == 1 ]] || { echo "Reading capability tables requires a dedicated client" >&2; exit 1; }
    flags+=(-DPXIE_SURVEY=1)
fi
if [[ "${TOPAZ_FLEET:-0}" == 1 ]]; then
    [[ "${TOPAZ_RECONNECT:-0}" == 1 && "${TOPAZ_DMA_STAMP:-0}" == 1 && "${TOPAZ_DESK:-0}" == 1 ]] || {
        echo "Module groups require verified chassis binding and the complete native ScopeDesk build" >&2; exit 1; }
    flags+=(-DPXIE_FLEET=1)
fi
if [[ "${TOPAZ_RECONNECT:-0}" == 1 ]]; then
    [[ "${CHECK_FPGA:-0}" == 1 && "${IDENTIFY_ATTACHED:-0}" == 1 &&
       ( "${TOPAZ_CLIENT:-0}" == 0 || "${TOPAZ_CARD:-}" == AB ) ]] || {
        echo "Chassis binding requires restricted identification on both boards and the AB client target" >&2; exit 1; }
    chassis=$(mktemp -d build/binding.XXXXXX)
    xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -module-cache-path "$chassis/modules" \
        tools/identify_chassis.swift -o "$chassis/verify"
    if [[ "${TOPAZ_FLEET:-0}" == 1 ]]; then
        "$chassis/verify" --fleet "$chassis/TopazChassis.h"
    else
        ids=$(python3 -c 'import pxie; print(*pxie.identification_ids(pxie.check(pxie.scan())))')
        read -r entry_a entry_b <<< "$ids"
        "$chassis/verify" "$entry_a" "$entry_b" "$chassis/TopazChassis.h"
    fi
    flags+=(-DPXIE_PIN_CHASSIS=1 "-I$chassis")
fi
if [[ "${TOPAZ_CLIENT:-0}" == 1 ]]; then
    [[ "${CHECK_FPGA:-0}" == 1 && "${IDENTIFY_ATTACHED:-0}" == 1 ]] || {
        echo "The FPGA loader requires CHECK_FPGA=1 IDENTIFY_ATTACHED=1" >&2
        exit 1
    }
    stage=$(mktemp -d build/topaz.XXXXXX)
    python3 tools/prepare_topaz.py "${TOPAZ_IMAGE:?A verified NI image is required}" "$stage" "${HOST_ID:?}" "${TEAM_ID:?}" "${TOPAZ_CARD:?Specify a target board}"
    flags+=(-O2 -DPXIE_TOPAZ_CLIENT=1 "-I$stage" "-Wl,-sectcreate,__TEXT,__pxiecfg,$stage/topaz.cfg")
    iigFlags+=(-DPXIE_TOPAZ_CLIENT=1)
    classes+=(PXIeClient)
    sources+=(Driver/PXIeClient.cpp build/PXIeClient.iig.cpp)
elif [[ "${IDENTIFY_ATTACHED:-0}" == 1 ]]; then
    ids=$(python3 -c 'import pxie; print(*pxie.identification_ids(pxie.check(pxie.scan())))')
    read -r entry_a entry_b <<< "$ids"
    flags+=("-DPXIE_ENTRY_A=${entry_a}ULL" "-DPXIE_ENTRY_B=${entry_b}ULL")
fi
if [[ "${CHECK_FPGA:-0}" == 1 ]]; then
    [[ "${IDENTIFY_ATTACHED:-0}" == 1 ]] || { echo "CHECK_FPGA requires IDENTIFY_ATTACHED=1" >&2; exit 1; }
    flags+=(-DPXIE_CHECK_FPGA=1)
fi
for cls in "${classes[@]}"; do
    xcrun --sdk driverkit iig --def "Driver/$cls.iig" --header "build/$cls.h" --impl "build/$cls.iig.cpp" -- \
        "${iigFlags[@]}" -x c++ -isysroot "$sdk" -std=c++17
done
xcrun --sdk driverkit clang++ "${flags[@]}" "${sources[@]}" -framework DriverKit -framework PCIDriverKit -o build/PXIeProbe
bash build_host.sh
python3 bundle.py
