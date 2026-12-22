#!/bin/bash
# Isolated Buffer tests. Temp recordings contain only generated ADC codes.
source "$(dirname "$0")/../swift.sh"
cc=(xcrun --sdk macosx clang++ -std=c++17 -O2 -Wall -Wextra -Werror -DPXIE_TEST_BACKPLANE=1)
"${cc[@]}" tests/segment_geometry.cpp -o "$out/check-buffer-geometry"
"$out/check-buffer-geometry"
"${cc[@]}" -Itests/driverkit_dma -DPXIE_TEST_PAGES=1 tests/local_slots.cpp -o "$out/pooled-segments"
"${cc[@]}" tests/buffer_replay.cpp -o "$out/buffer-replay-segments"
"${compiler[@]}" "${base[@]}" -O -whole-module-optimization "${sd200[@]}" \
    ScopeDesk/Acquisition/*.swift ScopeDesk/Tests/SegmentBufferTests.swift -o "$out/test-SegmentBuffer"
python3 -B - "$out" <<'PY'
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

root = Path(sys.argv[1]).resolve(strict=True)
with TemporaryDirectory(prefix="synthetic-multi-", dir=root) as tmp:
    with subprocess.Popen([root/"pooled-segments", "--buffer", "-"], stdout=subprocess.PIPE) as producer:
        try:
            subprocess.run([root/"test-SegmentBuffer", tmp], stdin=producer.stdout, check=True)
        finally:
            producer.stdout.close()
        if producer.wait() != 0:
            raise SystemExit("incomplete simulated transfer")
    subprocess.run([sys.executable, "-B", "tests/verify_local_slots.py", tmp, "--buffer"], check=True)
PY
