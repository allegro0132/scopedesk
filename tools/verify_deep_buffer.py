#!/usr/bin/env python3
"""Read-only check of ScopeDesk Deep Buffer v1 to v4 files. No hardware access."""
import argparse
import base64
import hashlib
import itertools
import json
import math
import mmap
from pathlib import Path
import statistics
import struct

WINDOW = 491776
MASK = (1 << 32) - 1
TAG = (1 << 61) - 1
HEADER = struct.Struct("<48Q")
V1, V2, V3, V4 = ("ScopeDesk.DeepBuffer.%d" % n for n in (1, 2, 3, 4))
# Integer ratios of 2.5 GS/s that the module can record. v3 has a ratio
# above one. The older formats have none and are always at full rate. v4 has
# the trigger away from the middle, at any rate.
DIVIDERS = {15, 16, 17, 18, 19, 20, 25, 36, 37, 38, 40, 50, 80, 125, 500, 2500}
LAYOUT = "chronological int16 LE, signed 10-bit << 6, "


def require(ok, label):
    if not ok:
        raise ValueError(label)


def legacy_shift(meta):
    """v1 began at the STOP tick. v2 already begins after the final DRAM line."""
    return (-meta["physicalStartByte"]) % 128 if meta.get("format") == V1 else 0


def rate_divider(meta):
    d = meta.get("divider", 1)
    divided = meta["format"] == V3 or meta["format"] == V4 and "divider" in meta
    require(type(d) is int and (d in DIVIDERS if divided else "divider" not in meta), "sample rate ratio")
    require(meta["sampleRateHz"] == (5000000000 + d) // (2 * d), "sample rate")
    require(meta["layout"] == LAYOUT + ("CH0[n,n+1] CH1[n,n+1]" if d == 1 else "CH0[n] CH1[n] CH0[n+1] CH1[n+1]"),
            "sample order")
    return d


def pretrigger_ticks(meta):
    """Position in 1/1000 of the record, and FPGA ticks before the trigger."""
    percent = meta["pretriggerPercent"]
    require(type(percent) in (int, float) and 0 <= percent <= 100, "trigger position")
    place = round(percent * 10)
    require(place / 10 == percent and (place != 500) == (meta["format"] == V4), "trigger position")
    # Whole ticks of 16 samples, with at least 256 on both sides.
    ticks = meta["pointsPerChannel"] // 16
    return place, min(ticks - 256, max(256, (ticks * place + 500) // 1000))


def check_handoff(meta, epoch):
    raw, records = meta["arm"][24:26]
    prior = meta.get("rolling")
    ring = 1 << 28
    if raw < 152 * ring:
        require(prior is None, "unexpected rolling handoff")
        return
    require(meta["format"] in (V2, V3, V4) and records == 0 and raw % 64 == 0 and prior and
            prior["stop"] == raw and prior["ordinal"] == meta["ordinal"] and
            prior["epoch"] == epoch and 1 <= epoch <= 65535, "unverified rolling handoff")
    method, frames = prior["method"], prior["frames"]
    require((0x3ee00 <= method <= 0x3ee10 or 0x3ee20 <= method <= 0x3ee27)
            and 1 <= frames <= 0x3fffff00, "invalid rolling selector or frame count")
    block = 491520 if method < 0x3ee04 or 0x3ee20 <= method < 0x3ee23 else 7864320
    lap, index = divmod(frames - 1, ring // block + 3)
    start = lap * ring + index * block
    require(index < ring // block and block + 256 + 64 + 4096 <= raw - start < ring - 4096,
            "rolling cursor outside final DMA window")


def inspect_record(path):
    manifest = (path / "capture.json").read_bytes()
    meta = json.loads(manifest)
    POINTS = meta["pointsPerChannel"]
    require(type(POINTS) is int and POINTS in [1 << n for n in range(18, 30)] and
            (meta["format"] != V1 or POINTS == 1 << 29), "invalid resident depth")
    SIZE = POINTS * 4
    PAGES = (SIZE - 257) // (WINDOW - 256) + 1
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
    require(meta["format"] in (V1, V2, V3, V4) and meta["rawBytes"] == SIZE, "wrong acquisition profile")
    divider = rate_divider(meta)
    place, before = pretrigger_ticks(meta)
    # Three positions have their own code in the ticket. The last one stands
    # for any other.
    code = {250: 0x5984, 500: 0x59a4, 750: 0x59c4}.get(place, 0x59e4)
    a = meta["arm"]
    require(len(a) == 34 and a[0] == 0x144425031 and a[3] == SIZE // 8 and
            a[1] == meta["binding"]["registryID"] and a[2] >> 48 == code and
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
            ((1 << 32) | 10, 40, 0, (4 << 32) | divider, 0, 1), "incomplete hardware stop")
    tags = {word >> 61: word & TAG for word in a[16:21]}
    require(a[16] >> 61 == 2 and a[20] >> 61 == 4 and set(tags) == {2, 3, 4, 5, 7} and
            a[14] < tags[2] < a[15] == tags[3] == tags[7], "tag order or identity")
    dt = tags[3] - tags[2]
    stop = tags[4]
    # Eight groups per 6.4 ns tick before division, on each side of REF. The
    # trigger window of a divided record opens after its pretrigger part.
    fill = before * divider
    tail = (POINTS // 16 - before) * divider
    window = 4000000 + (-(-fill * 4 // 625) if divider > 1 else 0)
    require(fill <= dt <= window * 157 + 512 and
            0 <= stop - (dt + tail) // divider <= 8 and a[32] == stop * 64, "stopped length")
    # Independent integer calculation, including the actual fine timing code.
    low, high = a[6] & 65535, (a[6] >> 16) & 65535
    require(60 <= low < high <= 200, "TDC range")
    phase = (tags[5] >> 8) & 15
    code = min(high, max(low, tags[5] & 255))
    ticks = ((dt * 16 + phase) * (high - low) - code + low)
    center, remainder = divmod(ticks, 2 * divider * (high - low))
    reported = 2 * (center - (stop * 8 - SIZE // 8)) + remainder / (divider * (high - low))
    end_byte = ((stop + 1) // 2) * 128
    stored = a[32] if meta["format"] == V1 else end_byte
    require(stored % SIZE == meta["physicalStartByte"], "ring rotation")
    trigger = reported - (end_byte - a[32]) // 4
    require(center == a[33] and abs(reported - before * 16) <= 132 and
            abs(meta["triggerSample"] - legacy_shift(meta) // 4 - trigger) < 1e-6, "trigger coordinate")
    witness = ((center * 8) % SIZE) // 128 * 128
    require(witness == meta["witnessByte"], "trigger witness")
    log = (path / "dma.u64le").read_bytes()
    require(len(log) == HEADER.size * (PAGES + 1) and
            proof["logSHA256"] == hashlib.sha256(log).hexdigest(), "wrong DMA log length or checksum")
    epoch = HEADER.unpack_from(log)[9] >> 32
    check_handoff(meta, epoch)
    end = shared = matched = peak = 0
    for i, w in enumerate(HEADER.iter_unpack(log)):
        start = ((i - 1) * ((SIZE - WINDOW) // 128) // (PAGES - 1) * 128
                 if i else max(0, min(SIZE - WINDOW, witness - WINDOW // 2)))
        skip = end - start if i else 0
        require((256 <= skip < WINDOW if i > 1 else skip == 0), f"page {i} overlap")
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
            size = min(SIZE // 8, 4 << 20)
            for _ in range(SIZE // 8 // size):
                chunk = f.read(size)
                require(len(chunk) == size, "short read")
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
    return meta, dict(raw_bytes=SIZE, samples_per_channel=POINTS, sample_rate_hz=2.5e9 / divider if divider > 1 else 2500000000,
                      transfer_count=PAGES + 1, overlap_checks=PAGES - 1, covered_bytes=end,
                      block_bytes=SIZE // 8, distinct_blocks=len(set(blocks)), sha256=digest.hexdigest(),
                      **({"distinct_256_MiB_blocks": len(set(blocks))} if SIZE == 1 << 31 else {}),
                      distinct_64KiB_chunks=len(unique_pages), zero_64KiB_chunks=zero_pages,
                      trigger_sample=trigger, pretrigger_percent=trigger * 100 / POINTS,
                      duration_ms=POINTS * divider / 2.5e6, physical_start_byte=meta["physicalStartByte"],
                      chronological_start_byte=end_byte % SIZE, legacy_shift_bytes=legacy_shift(meta),
                      checked_adc_words=SIZE // 2, max_master_us=peak, calibration_sha256=table["sha256"])


def check_square(path, meta):
    """Verify a 1 kHz PFI square via a 10x probe. The other input must be quiet."""
    require(meta["input"] == 0 and meta["rising"], "expected rising CH0")
    POINTS = meta["pointsPerChannel"]
    divider = rate_divider(meta)
    period = 2500000 / divider
    step = max(1, 2048 // divider, POINTS >> 22)
    require(step * 4 <= period, "too few samples per period")
    shift = legacy_shift(meta) // 4
    origin = round(meta["triggerSample"] - shift)
    with (path / "samples.i16le").open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m:
        def value(i, ch=0):
            i = (i + shift) % POINTS
            v, = struct.unpack_from("<h", m, 8 * (i // 2) + (4 * ch + 2 * (i & 1) if divider == 1 else 2 * ch + 4 * (i & 1)))
            require(v & 63 == 0, "sample alignment")
            scale = meta["scales"][ch]
            return (v >> 6) * scale["mvPerCode"] + scale["zeroMV"]

        lo, hi = [float("inf")] * 2, [-float("inf")] * 2
        edges, falls, changes = [], [], []
        state = None
        # Check both endpoints even when only a fraction of a line is
        # displaced at the wrap. Refine observed edges at full resolution.
        for i in itertools.chain(range(0, POINTS, step), [POINTS - 1]):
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
        periods = POINTS / period
        require(periods >= 2, "too short for a 1 kHz period check, at 2.5 GS/s use at least 8,388,608 points per channel")
        require(abs(len(edges) - periods) <= 1.75, f"unexpected 1 kHz edge count {len(edges)}")
        require(abs(len(falls) - periods) <= 1.75, f"unexpected falling edge count {len(falls)}")
        gaps = [b - a for a, b in zip(edges, edges[1:])]
        low_gaps = [b - a for a, b in zip(falls, falls[1:])]
        require(max(abs(n - period) for n in gaps + low_gaps) < 0.002 * period + 2, "missing or repeated time interval")
        halves = [b - a for a, b in zip(changes, changes[1:])]
        require(max(abs(n - period / 2) for n in halves) < 0.005 * period + 2, "unexpected high or low duration")
        # Use complete periods only. The first and last pulses may be partial.
        first_high = int(changes[0] != edges[0])
        highs = halves[first_high::2][:len(gaps)]
        require(len(highs) == len(gaps), "incomplete pulse pairs")
        nearest = min(edges, key=lambda i: abs(i - origin))
        near = max(4, 1024 // divider)
        require(abs(nearest - origin) < near, "edge too far from hardware reference")
        crossing = {}
        if "activeMV" in meta:
            level = meta["activeMV"]
            target = meta["triggerSample"] - shift
            for i in range(nearest - 64, nearest + 65):
                left, right = value(i-1), value(i)
                if left < level <= right:
                    sample = i - 1 + (level-left) / (right-left)
                    crossing = dict(active_level_mV=round(level, 3),
                                    crossing_minus_ref_ns=round((sample-target)*0.4*divider, 3))
                    break
        vpp = [round(b - a, 3) for a, b in zip(lo, hi)]
        require(250 < vpp[0] < 470 and vpp[1] < 100, f"check inputs, sampled mVpp {vpp}")
        return dict(sampled_input_mVpp=vpp, rising_edges=len(edges), falling_edges=len(falls),
                    duty_percent=100 * sum(highs) / sum(gaps),
                    frequency_hz=2.5e9/divider/statistics.mean(gaps), min_period_samples=min(gaps),
                    max_period_samples=max(gaps), nearest_160mV_edge_minus_trigger_samples=nearest-origin,
                    before_trigger_mV=round(value(origin-near), 3), after_trigger_mV=round(value(origin+near), 3),
                    **crossing)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path)
    parser.add_argument("--square", action="store_true", help="also require 1 kHz on CH0 and a quiet CH1")
    args = parser.parse_args()
    receipt, result = inspect_record(args.capture)
    if args.square:
        result["signal"] = check_square(args.capture, receipt)
    print(json.dumps(result, indent=2))
