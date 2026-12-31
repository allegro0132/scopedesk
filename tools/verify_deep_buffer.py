#!/usr/bin/env python3
"""Read-only check of a ScopeDesk.DeepBuffer.1 directory. No hardware access."""
import argparse
import base64
import hashlib
import json
import math
import mmap
from pathlib import Path
import statistics
import struct

SIZE = 1 << 31
POINTS = SIZE // 4
WINDOW = 491776
PAGES = 4370
MASK = (1 << 32) - 1
TAG = (1 << 61) - 1
HEADER = struct.Struct("<48Q")


def require(ok, label):
    if not ok:
        raise ValueError(label)


def inspect_record(path):
    manifest = (path / "capture.json").read_bytes()
    meta = json.loads(manifest)
    proof = json.loads((path / "evidence.json").read_bytes())
    table = proof["table"]
    numeric = base64.b64decode(table["numeric"], validate=True)
    require(proof["manifestSHA256"] == hashlib.sha256(manifest).hexdigest() and
            table["registryID"] == hex(meta["binding"]["registryID"]) and
            table["pageRestored"] and table["pciRestored"] and table["failure"] == "none" and
            table["matched"] == 63 and table["expected"] == table["actual"] and
            table["count"] == len(numeric) == 28672 and
            not any(numeric[:388] + numeric[7816:8040]) and
            table["sha256"] == meta["calibrationSHA256"] == hashlib.sha256(numeric).hexdigest(),
            "damaged manifest or redacted calibration table")
    for index, section in [(3, numeric[388:7816]), (5, numeric[8040:])]:
        require(len(set(section)) > 1 and sum(section) % 65536 == table["actual"][index],
                "calibration section checksum")
    require((meta["format"], meta["sampleRateHz"], meta["rawBytes"],
             meta["pointsPerChannel"], meta["pretriggerPercent"]) ==
            ("ScopeDesk.DeepBuffer.1", 2500000000, SIZE, POINTS, 50), "wrong acquisition profile")
    a = meta["arm"]
    require(len(a) == 34 and a[0] == 0x144425031 and a[3] == SIZE // 8 and
            a[1] == meta["binding"]["registryID"] and a[2] >> 48 == 0x59a4 and
            (a[2] >> 16) & MASK == meta["ordinal"] and 0 < meta["ordinal"] < MASK,
            "arm ticket")
    key = a[2] & 65535
    # Historical 100, 150, 200 and 250 mV keys are one-based.
    direction = key - 1 if (key & 1023) <= 32 and key < 0xe000 else key
    require(meta["input"] in (0, 1) and isinstance(meta["rising"], bool) and
            (direction & 3) == meta["input"] + 2 * int(not meta["rising"]) and
            (key >> 10) & 3 == meta["hysteresis"], "comparator source, edge or hysteresis")
    require(len(meta["scales"]) == 2 and len(bytes.fromhex(meta["calibrationSHA256"])) == 32,
            "missing calibration")
    for ch, scale in enumerate(meta["scales"]):
        require(scale["input"] == ch and scale["columns"] == [2 * ch, 2 * ch + 1] and
                scale["offsetDAC"] == (a[5] >> (32 + ch * 16)) & 65535 and
                math.isfinite(scale["zeroMV"]) and 0 < scale["mvPerCode"] < math.inf,
                f"channel {ch} calibration")
    require((a[7], a[11], a[13], a[23], a[29], a[30]) ==
            ((1 << 32) | 10, 40, 0, (4 << 32) | 1, 0, 1), "incomplete hardware stop")
    tags = {word >> 61: word & TAG for word in a[16:21]}
    require(a[16] >> 61 == 2 and a[20] >> 61 == 4 and set(tags) == {2, 3, 4, 5, 7} and
            a[14] < tags[2] < a[15] == tags[3] == tags[7], "tag order or identity")
    dt = tags[3] - tags[2]
    stop = tags[4]
    require((1 << 24) <= dt <= 4000000 * 157 + 512 and
            0 <= stop - dt - (1 << 24) <= 8 and a[32] == stop * 64, "stopped length")
    # Independent integer calculation, including the actual fine timing code.
    low, high = a[6] & 65535, (a[6] >> 16) & 65535
    require(60 <= low < high <= 200, "TDC range")
    phase = (tags[5] >> 8) & 15
    code = min(high, max(low, tags[5] & 255))
    ticks = ((dt * 16 + phase) * (high - low) - code + low)
    center, remainder = divmod(ticks, 2 * (high - low))
    trigger = 2 * (center - (stop * 8 - SIZE // 8)) + remainder / (high - low)
    require(center == a[33] and abs(meta["triggerSample"] - trigger) < 1e-6
            and abs(trigger - POINTS / 2) <= 132, "trigger coordinate")
    require(a[32] % SIZE == meta["physicalStartByte"], "ring rotation")
    witness = ((center * 8) % SIZE) // 128 * 128
    require(witness == meta["witnessByte"], "trigger witness")
    log = (path / "dma.u64le").read_bytes()
    require(len(log) == HEADER.size * (PAGES + 1) and
            proof["logSHA256"] == hashlib.sha256(log).hexdigest(), "wrong DMA log length or checksum")
    epoch = HEADER.unpack_from(log)[9] >> 32
    end = shared = matched = peak = 0
    for i, w in enumerate(HEADER.iter_unpack(log)):
        start = ((i - 1) * ((SIZE - WINDOW) // 128) // (PAGES - 1) * 128
                 if i else max(0, min(SIZE - WINDOW, witness - WINDOW // 2)))
        skip = end - start if i else 0
        require(skip in ((256, 384) if i > 1 else (0,)), f"page {i} overlap")
        if i:
            shared += skip
            end = start + WINDOW
            if end > witness:
                matched = 1
        peak = max(peak, w[35] >> 32)
        require(w[:9] == (a[0], a[1], (meta["ordinal"] << 32) | i,
                          (skip << 32) | start, a[32], a[33], a[15], ((i + 1) << 32) | end,
                          (matched << 32) | witness), f"page {i} position")
        require(w[9] == (epoch << 32) | peak and w[10] == (PAGES << 32) | SIZE and
                w[11] == (48 << 32) | WINDOW and w[12:16] == (0, 0, 0, 0), f"page {i} receipt")
        require(w[16] & MASK == 4095 and w[16] >> 32 == ((start // 128) << 8) | 1 and
                w[23] == WINDOW << 32 and w[26] == WINDOW << 32 and w[27] >> 32 == WINDOW // 8 and
                w[31] == (524288 << 32) | WINDOW and w[32] & MASK == 0 and w[33] >> 32 == 1 and
                w[34] == (3 << 32) | 3 and w[43] == WINDOW and 0 < w[35] >> 32 < 50000,
                f"page {i} DMA status")
    require(end == PAGES * WINDOW - shared == SIZE and matched and
            (meta["overlapChecks"], meta["pageCount"], meta["maxMasterUS"]) ==
            (PAGES - 1, PAGES, peak), "coverage")
    final = list(HEADER.unpack_from(log, PAGES * HEADER.size)[:16])
    final[2] = (meta["ordinal"] << 32) | (PAGES + 1)
    final[3] = 0
    require(proof["commit"] == final, "missing or invalid final receipt")
    raw = path / "samples.i16le"
    require(raw.stat().st_size == SIZE, "wrong raw file size")
    digest = hashlib.sha256()
    blocks = []
    unique_pages = set()
    zero_pages = 0
    blank = bytes(1 << 16)
    # Check the six padding bits of every signed ADC word, including tails.
    padding = int.from_bytes(b"\x3f\x00" * (2 << 20), "little")
    with raw.open("rb") as f:
        for _ in range(8):
            part = hashlib.sha256()
            for _ in range(64):
                chunk = f.read(4 << 20)
                require(len(chunk) == 4 << 20, "short read")
                require(not (int.from_bytes(chunk, "little") & padding), "non-ADC word in payload")
                part.update(chunk)
                digest.update(chunk)
                # Report fine-grained repetitions without deciding whether
                # identical samples reflect a constant source or a transfer.
                view = memoryview(chunk)
                for offset in range(0, len(view), len(blank)):
                    page = view[offset:offset + len(blank)]
                    unique_pages.add(hashlib.sha256(page).digest())
                    zero_pages += page == blank
            blocks.append(part.hexdigest())
    require(len(set(blocks)) == 8 and blocks == meta["blockSHA256"] and
            digest.hexdigest() == meta["sha256"], "data checksum or duplicate banks")
    return meta, dict(raw_bytes=SIZE, samples_per_channel=POINTS, sample_rate_hz=2500000000,
                      transfer_count=PAGES + 1, overlap_checks=PAGES - 1, covered_bytes=end,
                      distinct_256_MiB_blocks=len(set(blocks)), sha256=digest.hexdigest(),
                      distinct_64KiB_chunks=len(unique_pages), zero_64KiB_chunks=zero_pages,
                      trigger_sample=trigger, pretrigger_percent=trigger * 100 / POINTS,
                      duration_ms=POINTS / 2.5e6, physical_start_byte=meta["physicalStartByte"],
                      checked_adc_words=SIZE // 2, max_master_us=peak, calibration_sha256=table["sha256"])


def check_square(path, meta):
    """Verify a 1 kHz PFI square via a 10x probe. The other input must be quiet."""
    require(meta["input"] == 0 and meta["rising"], "expected rising CH0")
    origin = round(meta["triggerSample"])
    with (path / "samples.i16le").open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m:
        def value(i, ch=0):
            v, = struct.unpack_from("<h", m, 8 * (i // 2) + 4 * ch + 2 * (i & 1))
            require(v & 63 == 0, "sample alignment")
            scale = meta["scales"][ch]
            return (v >> 6) * scale["mvPerCode"] + scale["zeroMV"]

        lo, hi = [float("inf")] * 2, [-float("inf")] * 2
        edges, falls, changes = [], [], []
        state = None
        for i in range(0, POINTS, 2048):
            for ch in (0, 1):
                v = value(i, ch)
                lo[ch], hi[ch] = min(v, lo[ch]), max(v, hi[ch])
                if ch == 0 and (v < 70 or v > 210):
                    high = v > 210
                    if state is not None and high != state:
                        j = i
                        while j and (value(j - 1) >= 160) == high:
                            j -= 1
                        (edges if high else falls).append(j)
                        changes.append(j)
                    state = high
        require(213 <= len(edges) <= 216, f"unexpected 1 kHz edge count {len(edges)}")
        require(213 <= len(falls) <= 216, f"unexpected falling edge count {len(falls)}")
        gaps = [b - a for a, b in zip(edges, edges[1:])]
        low_gaps = [b - a for a, b in zip(falls, falls[1:])]
        require(max(abs(n - 2500000) for n in gaps + low_gaps) < 5000, "missing or repeated time interval")
        halves = [b - a for a, b in zip(changes, changes[1:])]
        require(max(abs(n - 1250000) for n in halves) < 12500, "unexpected high or low duration")
        # Use complete periods only. The first and last pulses may be partial.
        first_high = int(changes[0] != edges[0])
        highs = halves[first_high::2][:len(gaps)]
        require(len(highs) == len(gaps), "incomplete pulse pairs")
        nearest = min(edges, key=lambda i: abs(i - origin))
        require(abs(nearest - origin) < 1024, "edge too far from hardware reference")
        vpp = [round(b - a, 3) for a, b in zip(lo, hi)]
        require(250 < vpp[0] < 470 and vpp[1] < 100, f"check inputs, sampled mVpp {vpp}")
        return dict(sampled_input_mVpp=vpp, rising_edges=len(edges), falling_edges=len(falls),
                    duty_percent=100 * sum(highs) / sum(gaps),
                    frequency_hz=2.5e9/statistics.mean(gaps), min_period_samples=min(gaps),
                    max_period_samples=max(gaps), nearest_160mV_edge_minus_trigger_samples=nearest-origin,
                    before_trigger_mV=round(value(origin-1024), 3), after_trigger_mV=round(value(origin+1024), 3))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path)
    parser.add_argument("--square", action="store_true", help="also require 1 kHz on CH0 and a quiet CH1")
    args = parser.parse_args()
    receipt, result = inspect_record(args.capture)
    if args.square:
        result["signal"] = check_square(args.capture, receipt)
    print(json.dumps(result, indent=2))
