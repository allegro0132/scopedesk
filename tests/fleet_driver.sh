#!/bin/bash
# Offline only. Use syntax-only checks so none of these example pins are deployable.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p build
out=$(mktemp -d build/fleet-syntax.XXXXXX)
xcrun --sdk macosx clang++ -std=c++17 -Wall -Wextra -Werror tests/fleet.cpp -o "$out/table"
"$out/table"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 tests/oscillator.cpp -o "$out/oscillator"
"$out/oscillator"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror tests/segment_geometry.cpp -o "$out/geometry"
"$out/geometry"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror tests/calibration.cpp -o "$out/calibration"
"$out/calibration"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    tests/clock_input.cpp -o "$out/clock-input"
"$out/clock-input"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    tests/temperature.cpp -o "$out/temperature"
"$out/temperature"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    tests/panel_output.cpp -o "$out/panel-output"
"$out/panel-output"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    tests/clock_relock.cpp -o "$out/clock-relock"
"$out/clock-relock"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    tests/one_channel.cpp -o "$out/one-channel"
"$out/one-channel"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    -DPXIE_FLEET=1 tests/tomic_readback.cpp -o "$out/fleet-trim-access"
"$out/fleet-trim-access"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    tests/buffer_progress.cpp -o "$out/buffer-progress"
"$out/buffer-progress"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror tests/live_depth.cpp -o "$out/live-depth"
"$out/live-depth"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    -Itests/driverkit_dma tests/dma_objects.cpp -o "$out/dma-objects"
"$out/dma-objects"
xcrun --sdk macosx clang++ -std=c++17 -O1 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1 \
    tests/multi_record.cpp -o "$out/multi-record"
"$out/multi-record"
xcrun --sdk macosx swiftc -typecheck -module-cache-path "$out/modules" tools/identify_chassis.swift
cat > "$out/TopazTarget.h" <<'HEADER'
#pragma once
#define PXIE_HOST_APP "TESTS00000.test.invalid"
#define PXIE_TEAM "TESTS00000"
HEADER
sdk=$(xcrun --sdk driverkit --show-sdk-path)
for cls in PXIeProbe PXIeClient; do
    xcrun --sdk driverkit iig --def "Driver/$cls.iig" --header "$out/$cls.h" --impl "$out/$cls.iig.cpp" -- \
        -D__IIG=1 -DPXIE_TOPAZ_CLIENT=1 -x c++ -isysroot "$sdk" -std=c++17
done
for pins in '{10,0x100,9}' '{10,0x100,2},{11,0x200,3}' '{11,0x100,7},{12,0x600,0},{13,0x900,9}'; do
    cat > "$out/TopazChassis.h" <<HEADER
#pragma once
static constexpr unsigned char pxieChassisGUID[8]={1,2,3,4,5,6,7,8};
static constexpr topaz::Pin pxieFleetPins[]={$pins};
HEADER
    xcrun --sdk driverkit clang++ -DPXIE_FLEET=1 -DPXIE_PIN_CHASSIS=1 -fsyntax-only \
        -target arm64-apple-driverkit22.0 -std=c++17 -isysroot "$sdk" -fno-exceptions -fno-rtti -I"$out" -O2 \
        -DPXIE_CHECK_FPGA=1 -DPXIE_TOPAZ_CLIENT=1 -DPXIE_SURVEY=1 -DPXIE_TOMIC=1 \
        -DPXIE_FIFO=1 -DPXIE_RESPONSE=1 -DPXIE_DMA_MAP=1 -DPXIE_DMA_LINK=1 \
        -DPXIE_DMA_WIDE=1 -DPXIE_DMA_STAMP=1 \
        Driver/PXIeProbe.cpp Driver/PXIeClient.cpp "$out/PXIeProbe.iig.cpp" "$out/PXIeClient.iig.cpp"
done
echo "DriverKit fleet: Swift inventory, 1/2/3 module policies, pins and trigger roles passed"
cat >> "$out/TopazTarget.h" <<'HEADER'
#define PXIE_ENTRY_A 10ULL
#define PXIE_ENTRY_B 11ULL
#define PXIE_BDF_A 0x100u
#define PXIE_BDF_B 0x200u
#define PXIE_ALLOW_A true
#define PXIE_ALLOW_B true
HEADER
bash tests/driverkit_syntax.sh "$out"

xcrun --sdk macosx swiftc -O -warnings-as-errors -module-cache-path "$out/modules" \
    -import-objc-header tests/JointFixture.h Shared/Scope.swift Shared/Acquisition.swift \
    Host/Trigger/{JointBarrier,JointGroup}.swift tests/JointGroupTest.swift -o "$out/handoff"
"$out/handoff"
