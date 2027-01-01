#!/usr/bin/env python3
"""Audit disconnected Live REF self-tests, live events and no-event runs.

No IOKit or board access. Reads only explicitly supplied CLI JSON. Uses the
two per-card scales in each receipt. It cannot certify an absolute BNC
calibration or the provenance of the input file.
"""

import argparse
import base64
import json
import math
from pathlib import Path
from statistics import median
import struct
import sys


def require(condition, message):
    if not condition:
        raise ValueError(message)


def near(x, y):
    return math.isclose(x, y, rel_tol=1e-8, abs_tol=1e-7)


def _key(channel, rising, mv):
    require(type(channel) is int and channel in (0, 1) and type(rising) is bool and
            type(mv) in (int, float) and -250 <= mv <= 250 and mv % 2.5 == 0, "threshold")
    steps = int(abs(mv) / 2.5)
    side = channel | (int(not rising) << 1) | (int(mv < 0) << 2)
    if steps % 2:
        return 0xe000 | (steps << 3) | side
    n = steps // 2
    if n < 20:
        return 512 + 8*n + side
    if n % 10 == 0:
        return 1 + 8*(n//10-2) + side
    return 256 + 8*(n-20) + side


VERSION = 17
HOLDOFF = (0, 2500, 5000, 10000, 20000)


def _states(d, slots):
    # State 13 follows the first record of a passive pair while its holdoff runs.
    return 0x2468 if slots == 2 and d.get("holdoffUS") else 0x468


def _holdoff(d, version, slots):
    if version < 13:
        require("holdoffUS" not in d, "holdoff version")
        return 0
    us = d.get("holdoffUS")
    require(type(us) is int and us in HOLDOFF and (not us or slots == 2), "holdoff")
    return ((HOLDOFF.index(us)-1)*4+6) << 8 if us else 0


def _header(row):
    require(type(row["proof"]) is list and len(row["proof"]) in (32, 40), "receipt length")
    proof = [int(v, 16) for v in row["proof"]]
    require(all(0 <= v < (1 << 64) for v in proof), "header")
    version = proof[0] >> 32
    tag = proof[2] >> 56
    require(2 <= version <= VERSION, "version")
    paired = version >= 10 and (0x5a <= tag <= 0x5c or
                                (version >= 13 and 0x60 <= tag <= 0x6e and (tag & 3) != 3))
    require(len(proof) == (40 if paired else 32), "segment count")
    if version >= 10:
        require(row.get("partial") is (paired and not row["triggered"] and proof[30] == 1), "partial")
    if not paired or not row["triggered"]:
        require(all(k not in row for k in ("firstReference", "firstTDCOffsetPS", "firstSignals",
                "firstDiagnosticSamples", "restartTicks", "idleTicks", "spacingNS")), "unexpected first record")
    return proof, [v & 0xffffffff for v in proof], [v >> 32 for v in proof]


def _baseline(proof, previous=None):
    source, count = divmod(proof[25], 1 << 32)
    raw = proof[24]
    version = proof[0] >> 32
    cleared = source == 6
    depth = 2 if source else 1
    require((source == 0 or (source == 2 and version >= 10) or
             (cleared and version >= 12 and count == 0 and raw)) and count <= depth and
            (not raw or (count < depth and 64 <= raw < 152*(1 << 28) and raw % 8 == 0)),
            "predecessor")
    if previous is not None and version >= 10:
        p = _header(previous)[0]
        require((len(p) == 40) == bool(source) and
                ((p[30] == 1 and raw == p[13]) if cleared else
                 (raw, count) in ((0, 0), (p[13], p[30]))), "handoff")


def _shape(doc, slots, hits, partial=0, incomplete=False):
    require(all(type(doc[k]) is int for k in ("segmentsPerArm", "records", "partialArms")) and
            doc["segmentsPerArm"] == slots and doc["records"] == slots*hits and
            doc["partialArms"] == partial and doc["incompleteTest"] is incomplete, "run totals")


def _settled(hi):
    # The v16 wide single benchmark and DC sweep settle the initial
    # diagnostic offset before ARM. Pair and passive timing is unchanged.
    return hi[0] >= 16 and len(hi) == 32 and (hi[28] & 0xc000) in (0x4000, 0x8000)


def _cycle(row, first):
    c = row["cycle"]
    _, lo, hi = _header(row)
    keys = ["beganUS", "armedUS", "observedUS", "capturedUS", "readUS", "publishedUS"]
    ts = [c[k] for k in keys]
    require(all(type(t) is int and 0 < t < 1 << 64 for t in ts) and ts == sorted(ts) and
            ts[0] < ts[1] and ts[-1]-ts[0] <= 10_000_000 and c["firstOrdinal"] == first and
            0 < first <= row["ordinal"] and type(c["readyDelayUS"]) is int and
            0 <= c["readyDelayUS"] <= ts[2]-ts[1] and
            ts[2]-ts[1] == lo[4]-lo[28] and ts[3]-ts[0] >= hi[4], "cycle timing")
    step = row["diagnosticStepUS"] > 0
    if hi[0] >= 6:
        lease, began, offered = c["leaseFirst"], c["leaseBeganUS"], c["renewalOffered"]
        require(type(lease) is int and first <= lease <= row["ordinal"] == c["ordinal"] and
                row["ordinal"]-lease < (64 if step else 4096) and
                type(began) is int and 0 < began <= ts[0] and type(offered) is bool and
                (lease == first and not offered if step else
                 offered == (row["ordinal"]-lease+1 >= 4096 or ts[-1]-began >= 60_000_000)), "lease")
    else:
        require(row["ordinal"]-first < 4096 and not any(k in c for k in
                ("leaseFirst", "leaseBeganUS", "renewalOffered")), "unexpected lease")
    if hi[0] >= 5:
        bias = c["diagnosticBiasUS"]
        settled = step and _settled(hi)
        inside = hi[0] >= 6 and not settled
        steps = 2 if len(hi) == 40 and row["triggered"] else 1
        require(type(bias) is int and (30000 <= bias <= (40000 if hi[0] >= 6 else 500000) if step else bias == 0)
                and (not step or not inside or bias < lo[22])
                and (not settled or 0 < lo[22] < 9000 and lo[12] >= 3)
                and ts[1]-ts[0] >= hi[31]-(60000*steps if step else 0)+(0 if inside else bias), "bias timing")
    else:
        require("diagnosticBiasUS" not in c, "unexpected timing")
    return c


def _successor(previous, current):
    if previous["publishedUS"] > current["beganUS"]:
        return False
    if "leaseFirst" not in current:
        return "leaseFirst" not in previous
    if previous["renewalOffered"] or previous["firstOrdinal"] != current["firstOrdinal"]:
        return (current["leaseFirst"] == current["ordinal"] and
                current["leaseBeganUS"] >= previous["publishedUS"])
    return (current["leaseFirst"] == previous["leaseFirst"] and
            current["leaseBeganUS"] == previous["leaseBeganUS"])


def _budget(row, diagnostic, first, source=0):
    """Independently recover permitted serial costs, including omitted capacitors."""
    _, lo, hi = _header(row)
    count, writes, delay = lo[27], hi[27], hi[31]
    if diagnostic:
        steps = 2 if len(hi) == 40 and row["triggered"] else 1
        count, writes, delay = count-6*steps, writes-14*steps, delay-60000*steps
    if not first:
        return count == writes == delay == 0
    if source == 1:
        count, writes, delay = count-4, writes-9, delay-40650
    if source >= 2:
        count, writes, delay = count+6, writes+15, delay+1000
    for caps in range(4):
        commands, us = 13, 21500
        for i in range(2):
            bias = ((hi[5] >> (16*i)) & 65535) != 32768
            cap = (caps >> i) & 1
            commands += bias + cap
            us += 650 + (30000*bias + 10000*cap or 6000)
        if (count, writes, delay) == (commands, 2*commands+5, us):
            return True
    return False


def _band_sweep_budget(lo, hi):
    """A full select and release, plus three moves on the active comparator."""
    centers = [(hi[5] >> shift) & 65535 for shift in (0, 16)]
    if not all(0 < center < 65535 for center in centers):
        return False
    for caps in range(4):
        commands, wait = 21, 32500
        for i, center in enumerate(centers):
            bias, cap = center != 32768, (caps >> i) & 1
            commands += 2*(bias+cap)
            wait += 2*(650 + (30000*bias + 10000*cap or 6000))
        if (lo[27], hi[27], hi[31]) == (commands+9, 2*commands+8+21, wait+90000):
            return True
    return False


def _rounded(v):
    return int(math.copysign(math.floor(abs(v)+0.5), v))


def _interpolate(values, level):
    i = min(3, int((level+40)//20))
    return values[i]+(values[i+1]-values[i])*((level+40-20*i)/20)


def _profile(trim, requested, version):
    exact = "exactStep" in trim
    if exact:
        target = trim["exactStep"]
        require(type(target) is int and target in (-16, -8, 0, 8, 16) and
                "measurementLeadPS" in trim and type(requested) in (int, float) and
                requested == target*2.5, "unverified target")
    if "measurementLeadPS" in trim:
        lead = trim["measurementLeadPS"]
        require(version >= 16 and _calibration_band(trim) in (175, 300) and not _source(trim, version)[1]
                and type(lead) is int and 48000 < lead < 80000 and not lead % 20, "calibration timing")
    shift, bias = trim["deltaSteps"], trim["biasMV"]
    require(type(shift) is int and abs(shift) <= 8 and abs(bias) <= 22.5 and
            abs(bias+2.5*shift) <= 2.5 and 0 <= trim["maximumMedianErrorMV"] <= 3.75,
            "correction")
    if version < 7:
        require("nodeSteps" not in trim and "nodeBiasMV" not in trim, "unexpected profile")
        return shift, bias
    codes, offsets = trim["nodeSteps"], trim["nodeBiasMV"]
    require(len(codes) == len(offsets) == (1 if exact else 5) and
            all(type(n) is int and abs(n) <= 8 and abs(n-shift) <= 1 and abs(x+2.5*n) < 4.75
                for n, x in zip(codes, offsets)), "correction profile")
    if exact:
        return codes[0], offsets[0]
    return _rounded(_interpolate(codes, requested)), _interpolate(offsets, requested)


def _source(value, version):
    if version < 9:
        require("source" not in value, "legacy comparator")
        return 1, False
    source = value.get("source")
    require(type(source) is dict and type(source.get("input")) is int and source["input"] in (0, 1)
            and type(source.get("rising")) is bool, "calibration source")
    return source["input"], source["rising"]


def _calibration_band(entry):
    if "bandMHz" not in entry:
        return 20
    mhz = entry["bandMHz"]
    require(type(mhz) is int and mhz in (175, 300), "calibration bandwidth")
    return mhz


def _front_io(doc, hi):
    io = doc.get("frontIO")
    if io is None:
        require(hi[28] == 0, "unexpected front IO")
        return 0, 0, 0x11df
    require(type(io) is dict, "front IO object")
    # LiveRefIO synthesizes Encodable for both booleans, including
    # inactive flags. Actual pilots require a dedicated paired receipt.
    io = dict(io)
    require(io.pop("divider", 1) == _divider(doc), "front IO rate")
    for key in ("clockPilot", "stepPilot"):
        require(io.pop(key, False) is False, "unexpected pilot route")
    if "clockInput" in io:
        q = io["clockInput"]
        require(type(q) is dict and set(q) == {"source", "hz"} and type(q["hz"]) is int and
                hi[0] >= 15 and doc.get("hold") is True and doc.get("batch") is False and
                not doc.get("correction") and doc["diagnostic"] is False and
                doc.get("shortPretriggerPercent") in (25, 50, 75) and
                doc["segmentsPerArm"] == len(doc["receipts"]) == 1 and
                doc["triggerSource"] == f'CH {doc["input"]}' and io["clockOut"] is False and
                set(io) == {"clockInput", "source", "reject", "pin", "event", "clockOut"} and
                all(type(io[k]) is int and io[k] == 0 for k in ("source", "reject", "pin", "event")),
                "exclusive CLK IN route")
        if q["source"] == "clk10":
            require(q["hz"] == 10_000_000 and hi[28] == 0xd00a0000, "external reference")
            return 0, 0, 0x21df
        require(q["source"] == "sample" and 1_250_000_000 <= q["hz"] <= 2_500_000_000 and
                hi[28] == 0x80000000 + q["hz"] - 1_250_000_000, "sample clock")
        return 0, 0, 0x11dd
    span = doc.get("traverse") is True
    require(hi[0] >= 15 and (span or (doc.get("batch") is True and
            doc.get("shortPretriggerPercent") in (25, 50, 75))) and
            set(io) - {"bandMHz"} == {"source", "reject", "pin", "event", "clockOut"}, "front IO fields")
    band = io.get("bandMHz", 20)
    require(type(band) is int and band in (20, 175, 300), "live bandwidth")
    if span:
        require(doc.get("diagnostic") is True and doc.get("batch") is False and
                doc.get("hold") is False and doc.get("hysteresisPercent") == 0 and
                "shortPretriggerPercent" not in doc and band != 20 and
                all(not io[k] for k in ("source", "reject", "pin", "event", "clockOut")),
                "calibration route")
    src, reject, pin, event, clk = [io[k] for k in ("source", "reject", "pin", "event", "clockOut")]
    require(all(type(v) is int for v in (src, reject, pin, event)) and type(clk) is bool and
            0 <= src <= 4 and 0 <= reject <= 2 and 0 <= event <= 10 and 0 <= pin <= int(bool(event)) and
            (src < 2 or (not reject and (not event or pin != int(src == 3)))) and
            (event != 10 or src not in (2, 3)) and
            (not src or not doc["input"]) and (not (src or reject) or
            (not doc.get("correction") and not doc["diagnostic"])), "pin conflict")
    source = (f'CH {doc["input"]}', "TRIG", "PFI 0", "PFI 1", "PFI 0")[src]
    flags = ((0x1002 if src == 4 else src) | (reject << 2) | (pin << 4) |
             ((event & 7) << 5) | (clk << 8) | ((event >> 3) << 13) | ({20: 0, 175: 1, 300: 2}[band] << 14))
    require(flags and hi[28] == (0x51600000 | flags) and doc.get("triggerSource") == source, "front IO echo")
    return src, reject, (0x109f if src == 4 else 0x10df if src >= 2 else 0x11df) & ~(4 if clk else 0)


def _width(doc, row, version, level):
    if version < 9:
        require("hysteresisPercent" not in doc, "unexpected hysteresis")
        return 0
    percent = doc.get("hysteresisPercent")
    require(type(percent) is int and percent in (0, 1, 5, 10), "hysteresis")
    io = doc.get("frontIO") or {}
    if io.get("source", 0) >= 2:
        require(not percent and not level and "activeMV" not in row and "rearmMV" not in row, "digital thresholds")
        return 0
    sign = 1 if doc["rising"] else -1
    scale = 10 if io.get("source") == 1 else 1
    nominal = scale*10*(percent or 2.5)
    margin = (row["activeMV"]-row["rearmMV"])*sign-nominal
    if io.get("reject") == 1:
        margin = -margin
    require(19 <= margin/scale <= (42 if scale > 1 else 36) and abs(level-sign*nominal) <= 275*scale and
            abs(row["activeMV"]-level) <= 0.701*scale and abs(row["rearmMV"]) <= (3180 if scale > 1 else 311),
            "rearm setting")
    if doc["diagnostic"] and percent:
        require(doc.get("traverse") is True and nominal-sign*level <= 70, "traverse clearance")
    return (0, 1, 5, 10).index(percent) << 10


def _divider(doc):
    rate = doc.get("divider", (doc.get("frontIO") or {}).get("divider", 1))
    require(type(rate) is int and rate in (1, 15, 16, 17, 18, 19, 20, 25, 36, 37,
            38, 40, 50, 80, 125, 500, 2500, 2, 4, 5, 8, 10, 100, 250, 1000, 1250), "sampling divider")
    return rate


def _geometry(doc, row, version, n):
    """Derive counts independently of the receipt and the driver."""
    percent = doc.get("shortPretriggerPercent")
    quarter, before, lead, trail = 0, n//2, 160000, 170001
    divider = _divider(doc)
    require(n in (4096, 16384, 65536), "depth")
    if percent is not None:
        require(type(percent) in (int, float) and 0 <= percent <= 100 and
                int(percent*10) == percent*10 and version >= 8, "position")
        quarter = int(percent//25) if percent in (25, 50, 75) else 4
        if quarter == 4 or divider != 1:
            require(version >= 16 and doc.get("hold") and not doc["diagnostic"] and
                    not doc.get("traverse"), "free position or divider")
        before = min(n//16-1, (n//16*int(percent*10)+500)//1000)*16
        length = 30976 if n == 4096 else 4*n+256
        lead = (length+4*before)//64*divider
        trail = ((2*length-4*before)//64+8)*divider+1
    else:
        require(divider == 1, "unpositioned divider")
    for key, expected in (("pretriggerPoints", before), ("preTicks", lead), ("postTicks", trail)):
        if version >= 8:
            require(type(row.get(key)) is int and row[key] == expected, key)
        else:
            require(key not in row, "unexpected geometry")
    return quarter, before, lead, trail


def _stop_snapshot(p, lo, hi, slots, bound, aperture, holdoff, dropped):
    """Independently check the state-5 and idle count snapshots."""
    finished = p[30]
    if not p[22]:
        require(not dropped and finished < slots and 64 <= p[29] < bound and not p[29] % 8 and
                (p[13] == 0 or (p[29] <= p[13] < bound and not p[13] % 8)), "cursor or count")
        return
    # State 5 never permits DMA. A completed last record must
    # appear as a loss with both count snapshots.
    prior_count = hi[22] & 3
    spacing = max(aperture, holdoff*625//4)
    require(hi[0] >= 16 and hi[22] == (0x53544f50 | prior_count) and
            lo[4] <= lo[22] <= hi[4] and
            0 < dropped == finished <= slots and prior_count <= finished and
            (prior_count < finished or finished == slots) and
            lo[22]*157+512 >= aperture+(finished-1)*spacing and
            (p[29] == 0 if prior_count == slots else 64 <= p[29] < bound and p[29] % 8 == 0) and
            (not p[13] or (finished < slots and 64 <= p[13] < bound and p[13] % 8 == 0)),
            "late STOP evidence")


def quiet(document):
    """Check timing, 64-bit cursors and the absence of event/DMA activity."""
    return _passive(document, False)


def events(document):
    """Check at least one complete live-ref-fast hit, including its hardware tags."""
    return _passive(document, True)


def _passive(document, expect_hits, *, rolling_stop=None):
    d, rows, m = document, document["receipts"], document["module"]
    hold = d.get("hold", False)
    batch = d.get("batch", False)
    require(type(batch) is bool and (not batch or hold) and not d.get("traverse", False), "batch mode")
    require(d["diagnostic"] is False and type(hold) is bool and d["verifiedUnmap"] is True and
            type(rows) is list and 1 <= len(rows) <= 1000 and
            m["registryID"] > 0 and m["serviceID"] > 0, "passive operation")
    hits = sum(r["triggered"] is True for r in rows)
    require(type(d["hits"]) is int and d["hits"] == hits and bool(hits) == expect_hits and
            (not hits or batch and _header(rows[0])[2][0] >= 15 and d.get("shortPretriggerPercent") is not None),
            "passive hit totals")
    prior = _header(rows[0])[0][14]
    counts = []
    requested = d["levelMV"]
    level = d.get("programmedMV", requested)
    trim = d.get("correction")
    source, reject, clock = _front_io(d, _header(rows[0])[2])
    external = (d.get("frontIO") or {}).get("clockInput")
    base_clock = clock & ~0x100 if external else 0x10df
    scale = 10 if source == 1 else 1
    _key(d["input"], d["rising"], requested/scale)
    if trim is not None:
        require("quadInput" not in trim and _source(trim, _header(rows[0])[2][0]) == (d["input"], d["rising"]) and
                abs(requested) <= 40, "correction range")
        require(_calibration_band(trim) == (d.get("frontIO") or {}).get("bandMHz", 20),
                "correction bandwidth")
        shift, predicted_bias = _profile(trim, requested, _header(rows[0])[2][0])
        require(level == requested+2.5*shift, "correction setting")
    else:
        require(requested == level, "unverified level change")
    key = _key(d["input"], d["rising"], level/scale)
    limit, period, grace, strides = (4000000, 6250, 20000, 152) if hold else (200000, 2500, 10000, 9)
    bound = strides * (1 << 28)
    waited = elapsed = maximum = discarded = partials = waits = 0
    divider = _divider(d)
    config = None
    first = rows[0]["ordinal"]
    origin = first
    cycles = []
    for i, row in enumerate(rows):
        p, lo, hi = _header(row)
        no_event = (row["triggered"] is False and row["pointsPerInput"] == row["reads"] == 0 and
                    row["signals"] == [] and row["diagnosticStepUS"] == 0 and
                    all(k not in row for k in ("reference", "tdcOffsetPS", "diagnosticSamples", "diagnosticScales")))
        hit = row["triggered"] is True
        require((hit or no_event) and lo[0] == 0x52454631 and (4 if batch else 3 if hold else 2) <= hi[0] <= VERSION and
                p[1] == m["registryID"] and 0 < first+i == row["ordinal"] < 0xffffffff, "identity")
        tiles = (p[2] >> 48) & 31
        marker = (0x5960 if hi[0] >= 6 else 0x5560) if batch else 0x5460 if hold else 0x5260
        quarter, before, lead, trail = _geometry(d, row, hi[0], tiles*4096)
        slots = 2 if len(p) == 40 else 1
        if slots == 2:
            require(quarter and batch and (tiles in (1, 4) or (hi[0] >= 14 and tiles == 16)) and
                    (hit or not any(p[32:])), "pair timing")
            marker = 0x5a60
        ticket = ((marker+_holdoff(d, hi[0], slots)+quarter*32 | tiles) << 48) | ((first+i) << 16) | key | _width(d, row, hi[0], level)
        require(tiles in (1, 4, 16) and p[2] == ticket, "ticket")
        require(_front_io(d, hi) == (source, reject, clock), "route changed")
        require(prior == p[14] < 1 << 61, "last reference")
        current = (p[0], slots, tiles, p[5], lo[6], row.get("activeMV"), row.get("rearmMV"))
        if batch:
            if row["cycle"]["firstOrdinal"] == row["ordinal"]:
                origin = row["ordinal"]
            c = _cycle(row, origin)
            require(_budget(row, False, origin == row["ordinal"], source) and
                    (not cycles or _successor(cycles[-1], c)), "passive handoff")
            cycles.append(c)
        else:
            require(lo[27] > 0 and hi[27] == 2*lo[27]+8 and hi[31] > 0 and "cycle" not in row, "serial")
            current += (p[27], p[31])
        if config is None:
            config = current
        low, high = lo[5] & 65535, lo[5] >> 16
        levels = not lo[5] if source >= 2 else (
            abs(row["activeMV"]-level) < 2*scale and (trim is None or hi[0] >= 5) and
            (reject == 1 or ((row["activeMV"]-row["rearmMV"])*(1 if d["rising"] else -1) > 0 and low < high)) and
            0 < low < 4095 and 0 < high < 4095)
        require(config == current and levels and
                60 <= (lo[6] & 65535) < (lo[6] >> 16) <= 200, "setup")
        require(lo[8] == 0xc03 and
                lo[9] in (2, 0x3c076) and hi[9] == (3 if source in (2, 3) else 0x46) and
                p[10] == (base_clock << 32 | 0x3c076) and hi[26] == clock and lo[26] == base_clock, "receiver")
        if i == 0 and rolling_stop is not None:
            # session() checked this rolling run independently. Its final
            # cursor can exceed a four-second REF arm's transfer limit.
            require(p[24] == rolling_stop and p[25] == 0, "rolling STOP handoff")
        else:
            _baseline(p, rows[i-1] if i else None)
        cancelled = row.get("cancelled", False)
        dropped = row.get("discardedAtStop", 0)
        require(type(dropped) is int and 0 <= dropped <= slots and lo[23] == divider, "STOP summary or rate")
        if hit:
            require(not dropped and cancelled is False and p[21] == 0 and lo[4] < limit+grace, "event after timeout")
            _live_hit(d, row, p, lo, hi, slots, source, tiles*4096, trail)
            prior = p[15]
            counts.append(hi[3])
        else:
            finished = p[30]
            states = (_states(d, slots) & ~0x400) if slots == 2 and finished else 0x28
            require(p[3] == p[11] == hi[12] == lo[31] == 0 and
                    not any(p[15:21]) and hi[23] == 3 and hi[6] == 0x7d7f and
                    p[7] == 0x100000005 and hi[8] & 32 and not hi[8] & ~states and
                    bin(hi[8]).count("1") <= lo[12], "unexpected transfer")
            _stop_snapshot(p, lo, hi, slots, bound, lead+trail, d.get("holdoffUS", 0), dropped)
            if dropped:
                discarded += dropped
            else:
                partials += int(bool(finished))
                waits += int(not finished and not cancelled)
            reserve = (trail*4+624)//625 if divider > 1 else 0
            if hi[0] >= 17 and slots == 2 and divider > 1:
                reserve = 2*reserve + (lead*4+624)//625
            end = limit - reserve - (d.get("holdoffUS", 0) if slots == 2 else 0)
            require(type(cancelled) is bool and p[21] == int(cancelled) and
                    (hold and i+1 == len(rows) and lo[4] < end if cancelled else end <= lo[4] < limit+grace),
                    "stop or expiry")
        quick = 32 if batch else 0
        if batch and hi[0] >= 5:
            period = 5000
        require(lo[4] == row["waitUS"] and hi[4] == row["elapsedUS"] and 0 < lo[28] < 40000 and
                1 <= lo[12] <= limit//period+2+quick and
                lo[4] >= lo[28]+(lo[12]-1)*period-min(quick,lo[12]-1)*(period-1000) and
                lo[4]+hi[31] <= hi[4] <= 1500000+(lo[4] if hold else 0), "timing")
        # Same measure as LiveRefHistory, excluding the initial arm command.
        waited += lo[4] - lo[28]
        elapsed += hi[4]
        maximum = max(maximum, p[13], p[29])
    if hi[0] >= 10:
        _shape(d, slots, hits, partials)
    require(type(d.get("discardedAtStop", 0)) is int and
            d.get("discardedAtStop", 0) == discarded, "STOP losses")
    require(math.isfinite(d["seconds"]) and d["seconds"]*1000000 >= elapsed, "host duration")
    report = dict(port=m["port"], channel=d["input"], rising=d["rising"], hold=hold,
                points=tiles*4096, firstOrdinal=first, lastOrdinal=first+len(rows)-1,
                waits=waits, cancelled=cancelled, hits=hits, partialArms=partials, discardedAtStop=discarded,
                maximumCursorBytes=maximum, waitUS=waited, seconds=d["seconds"],
                waitingFraction=waited/(d["seconds"]*1000000))
    if batch:
        report.update(cycle_stats(cycles))
    if hits:
        report.update(triggerSource=d["triggerSource"], physicalReads=sum(counts),
                      records=hits*slots, timestampBytes=hits*slots*(32 if source in (2, 3) else 40))
    if external:
        report["requestedCLKIn"] = external
    report.update(segmentsPerArm=slots, holdoffUS=d.get("holdoffUS", 0))
    if quarter:
        report.update(pretriggerPoints=before, preTicks=lead, postTicks=trail)
    if trim is not None:
        report.update(requestedMV=requested, programmedMV=level,
                      estimatedTripMV=rows[0]["activeMV"]+predicted_bias)
    return report


def cycle_stats(cycles):
    pairs = list(zip(cycles, cycles[1:]))
    # A stop may arrive before the first ready observation. Preserve its
    # position with null, never substitute the ARM return for readiness.
    report = dict(readoutUS=[c["readUS"]-c["capturedUS"] for c in cycles],
                  closeUS=[c["capturedUS"]-c["observedUS"] for c in cycles],
                  handoffUS=[b["beganUS"]-a["readUS"] for a, b in pairs],
                  armUS=[c["armedUS"]-c["beganUS"] for c in cycles],
                  gapUS=[b["armedUS"]-a["observedUS"] for a, b in pairs],
                  readyDelayUS=[c["readyDelayUS"] or None for c in cycles],
                  gapToReadyUS=[b["armedUS"]+b["readyDelayUS"]-a["observedUS"]
                                if b["readyDelayUS"] else None for a, b in pairs],
                  restart=[b["firstOrdinal"] != a["firstOrdinal"] for a, b in pairs])
    if cycles and "leaseFirst" in cycles[0]:
        report["renewed"] = [a["renewalOffered"] and a["firstOrdinal"] == b["firstOrdinal"]
                             for a, b in pairs]
    elif cycles and "diagnosticBiasUS" in cycles[0]:
        report["gapWithoutBiasUS"] = [b["armedUS"]-a["observedUS"]-b["diagnosticBiasUS"] for a, b in pairs]
    return report


def decode(document, *, quad=False):
    """Recompute measurements. For a four-core receipt the unused input is empty."""
    d = document
    require(d["diagnostic"] is True and d.get("hold", False) is False and
            d.get("correction") is None and d.get("programmedMV", d["levelMV"]) == d["levelMV"] and
            d["verifiedUnmap"] is True and d["hits"] == len(d["receipts"]) == 1, "operation")
    row = d["receipts"][0]
    source, up = d["input"], d["rising"]
    require(type(source) is int and source in (0, 1) and type(up) is bool, "source")
    span, batch = d.get("traverse", False), d.get("batch", False)
    require(type(span) is bool and type(batch) is bool and not (span and batch) and
            row["triggered"] is True and row.get("cancelled", False) is False and
            (abs(d["levelMV"]) <= 60 if span else d["levelMV"] == (-40 if up else 40)), "diagnostic trigger")
    proof, lo, hi = _header(row)
    if quad:
        # The FPGA counts a group of four ADC words every 800 ps. The
        # common bounds checker works in units of two samples per group.
        require(not batch and "frontIO" not in d and hi[0] >= 17 and
                row["pointsPerInput"] == 131072 and row["pretriggerPoints"] == 65536 and
                d["shortPretriggerPercent"] == 50 and hi[28] == 0xd0050000 + source, "quad route")
        row = dict(row, pointsPerInput=65536, pretriggerPoints=32768)
        clock = 0x11df
    else:
        _, _, clock = _front_io(d, hi)
    n, ordinal = row["pointsPerInput"], row["ordinal"]
    require(n in (4096, 16384, 65536) and 0 < ordinal < 0xffffffff, "geometry")
    armed_step = batch and hi[0] >= 6
    slots = 2 if len(proof) == 40 else 1
    prefix = 0x5b60 if slots == 2 else 0x5660 if span else 0x5860 if armed_step else 0x5760 if batch else 0x5360
    quarter, pre, lead, trail = _geometry(d, row, hi[0], n)
    if span and d.get("frontIO"):
        require(n == 65536 and not quarter, "wide calibration geometry")
    if hi[0] >= 10:
        _shape(d, slots, 1)
    require(slots == 1 or (quarter and (hi[0] >= 14 or n <= 16384) and armed_step and not span), "pair configuration")
    ticket = ((prefix+_holdoff(d, hi[0], slots)+quarter*32 | (n // 4096)) << 48) | (ordinal << 16) | _key(source, up, d["levelMV"])
    ticket |= _width(d, row, hi[0], d["levelMV"])
    require(lo[0] == 0x52454631 and (4 if batch or span else 2) <= hi[0] <= VERSION and proof[2] == ticket and
            d["module"]["registryID"] == proof[1] != 0 and d["module"]["serviceID"] > 0, "ticket")
    require(0 < (lo[5] & 65535) < (lo[5] >> 16) < 4096, "comparator codes")
    require(lo[3] == n // 2 and hi[3] == row["reads"] and hi[6] == 0x7fff and
            proof[7] == 1 << 32 | 10 and lo[8] == 0xc03 and hi[8] & 0x400 and
            not hi[8] & ~0x468 and lo[9] in (2, 0x3c076) and hi[9] == 0x46 and
            proof[10] == 0x10df0003c076 and proof[11] == 40*slots and proof[13] == 0,
            "receiver, completion or DMA count")
    settled = armed_step and _settled(hi)
    in_arm = (60000*slots if armed_step else 30000) - 30000*settled
    limit, polls, period = (200000, 82, 2500) if armed_step else (40000, 81, 500)
    require(lo[4] == row["waitUS"] and hi[4] == row["elapsedUS"] and
            1 <= lo[12] <= polls and 0 < hi[12] < 50000 and 0 < lo[31] < 50000 and
            0 < lo[28] < 40000 and lo[28] + period * (lo[12]-1) <= lo[4] < limit and
            0 < lo[22] == row["diagnosticStepUS"] < (50000 if armed_step else 9000) and lo[22]+30000 <= lo[4] and
            hi[31] + lo[4] - in_arm <= hi[4] <= 1500000, "timing bounds")
    _baseline(proof)
    require(64 <= proof[21] < 1 << 29 and proof[21] % 8 == 0 and proof[23] == 0x400000001 and
            hi[26] == clock and lo[26] == 0x10df and proof[29] == 0 and proof[30] == slots,
            "front-end sequence or latch")
    if batch:
        c = _cycle(row, row["cycle"]["firstOrdinal"])
        require(_budget(row, True, ordinal == c["firstOrdinal"]), "step sequence")
    elif span and d.get("frontIO"):
        require("cycle" not in row and _band_sweep_budget(lo, hi), "band sweep timing")
    else:
        require("cycle" not in row and (lo[27], hi[27], hi[31]) ==
                ((38, 87, 285100) if span else (35, 80, 255100)), "step timing")
    if slots == 1:
        return _segment(d, row, proof[16:21], proof[14], proof[15], proof[21], hi[3], slots, quad=quad)
    require(64 <= proof[38] and not proof[38] % 8 and 30000 <= hi[39] <= 40000 and
            (proof[38] < 1 << 29 if hi[0] == 10 else proof[38] <= ((lo[39]-lo[22])*157+512)*64) and
            lo[22]+30000+hi[39] < lo[39] < lo[22]+85000 and lo[39]+30000 <= lo[4] and
            lo[37]+hi[37] == hi[3], "second step")
    return _pair_segments(d, row, proof, lo, hi, lead, trail)


def _edge_detail(x, summary):
    """Inspect the local shape. Never infer or apply a comparator trim here."""
    n = summary["pretriggerPoints"]
    offset = summary["tdcOffsetPS"]/400
    require(len(x) == n*2 == 65536 and 0 <= offset < 2 and
            all(math.isfinite(v) for v in x), "diagnostic samples")
    sign = 1 if summary["rising"] else -1
    target = summary["tripMV"]
    # Use the same two ADC columns as the saved DC calibration. The
    # centered ramp estimate removes a linear slope before finding peaks.
    fit = x[n-512:n+512]
    mean = math.fsum(fit)/1024
    slope = math.fsum((i-511.5)*v for i, v in enumerate(fit)) / (1024*(1024**2-1)/12)
    residual = [v-mean-(i-511.5)*slope for i, v in enumerate(fit)]
    rms = math.sqrt(math.fsum(v*v for v in residual)/1024)
    k = max(range(1024), key=lambda i: sign*residual[i])
    # Averaging complete pairs prevents a DC lane difference from
    # masquerading as a change in the edge level.
    windows = [8, 32, 128, 512, 1024, 4096]
    center = n+round(offset)
    biases = [math.fsum(x[center-w//2:center+w//2])/w-target for w in windows]
    require(near(mean, summary["nearRefMV"]), "calibration window")
    # Median of 16-sample groups rejects isolated samples. Locate
    # the closest crossing without assuming a globally monotonic ramp.
    blocks = [(i+7.5, median(x[n+i:n+i+16])) for i in range(-n, n, 16)]
    crossings = []
    for (i, left), (j, right) in zip(blocks, blocks[1:]):
        if sign*(left-target) < 0 <= sign*(right-target):
            crossings.append(0.4*(i+(j-i)*(target-left)/(right-left)-offset))
    return dict(slopeMVPerUS=slope*2500, linearAtTDCMV=mean+(offset+0.5)*slope,
                residualRMSMV=rms, directionalPeakMV=sign*residual[k],
                peakDelayNS=(k-512-offset)*0.4, windows=windows, residualsMV=biases,
                medianCrossings=len(crossings),
                closestCrossingNS=min(crossings, key=abs) if crossings else None)


def transition(document):
    """Only summarize an untuned full-span diagnostic at the native rate."""
    require(document.get("traverse") is True and not document.get("hysteresisPercent", 0),
            "full-span diagnostic with default hysteresis required")
    summary, inputs = decode(document)
    # The uncalibrated DAC code can trip outside the recorded range.
    # Report that fact; require a real ramp on both sides of the measured level.
    sign = 1 if summary["rising"] else -1
    mean = summary["nearRefMV"]
    require(summary["directionMatches"] and sign*(mean-summary["beforeMV"]) > 4
            and sign*(summary["afterMV"]-mean) > 4, "internal edge")
    mhz = (document.get("frontIO") or {}).get("bandMHz", 20)
    return dict(summary, bandwidthMHz=mhz, levelMV=document["levelMV"],
                edge=_edge_detail(inputs[summary["channel"]], summary))


def _live_hit(d, row, proof, lo, hi, slots, source, points, trail):
    require(row["diagnosticStepUS"] == proof[22] == 0 and
            row["pointsPerInput"] == points == 2*lo[3] and row["reads"] == hi[3] and
            hi[6] == 0x7fff and proof[7] == 0x10000000a and hi[8] & 0x400 and
            not hi[8] & ~_states(d, slots) and bin(hi[8]).count("1") <= lo[12] and
            proof[11] == slots*(32 if source in (2, 3) else 40) and 0 < hi[12] < 50000 and
            proof[13] == proof[29] == 0 and hi[23] == 4 and lo[23] == _divider(d) and
            proof[30] == slots and 0 < lo[31] < 50000 and
            not any(k in row for k in ("diagnosticSamples", "firstDiagnosticSamples", "diagnosticScales")),
            "live event state or DMA count")
    if slots == 1:
        _segment(d, row, proof[16:21], proof[14], proof[15], 0, hi[3], 1)
    else:
        require(proof[38] == proof[39] == 0 and lo[37]+hi[37] == hi[3], "pair DMA count")
        _pair_segments(d, row, proof, lo, hi, row["preTicks"], trail)


def _pair_segments(d, row, proof, lo, hi, lead, trail):
    slots = 2
    raw = proof[16:21]+proof[32:37]
    if raw[4] >> 61 == 2 and raw[5] >> 61 == 4:
        raw[4], raw[5] = raw[5], raw[4]
    a, _ = _segment(d, row, raw[:5], proof[14], row["firstReference"], proof[21], lo[37], slots, first=True)
    b, inputs = _segment(d, row, raw[5:], 0, proof[15], proof[38], hi[37], slots)
    mask = (1 << 61)-1
    start, stop, second = raw[0] & mask, raw[3 if raw[4] == 0 else 4] & mask, raw[5] & mask
    delta = second-row["firstReference"]
    idle = second-start-((stop-1)*_divider(d)+1)
    require(delta == row["restartTicks"] >= trail and idle == row["idleTicks"] >= 0 and
            proof[15]-start+trail <= lo[4]*157+512, "inter-segment timing")
    require(proof[15]-row["firstReference"] >= d.get("holdoffUS", 0)*625//4, "reference holdoff")
    lower, upper = lo[6] & 65535, lo[6] >> 16
    def phase(words):
        if words[-1] == 0:
            return 0
        fine, = [v & mask for v in words if v >> 61 == 5]
        return ((fine >> 8) & 15)-(min(max(fine & 255, lower), upper)-lower)/(upper-lower)
    spacing = (proof[15]-row["firstReference"])*6.4+(phase(raw[5:])-phase(raw[:5]))*0.4
    require(near(spacing, row["spacingNS"]), "REF spacing")
    # START2 can precede the expiration of the REF-to-REF holdoff.
    # Both the prefill and the coarse holdoff must be satisfied.
    prefilled = (delta+lead)*0.0064
    b.update(first=a, totalReads=hi[3], restartTicks=delta, idleTicks=idle, spacingNS=spacing,
             refToStartUS=delta*0.0064, prefilledUS=prefilled,
             earliestSecondRefUS=max(prefilled, d.get("holdoffUS", 0)))
    return b, inputs


def _segment(d, row, raw, previous, expected, cursor, expected_reads, slots, first=False, *, quad=False):
    _, lo, hi = _header(row)
    source, up = d["input"], d["rising"]
    n, ordinal = row["pointsPerInput"], row["ordinal"]
    quarter, pre, lead, trail = _geometry(d, row, hi[0], n)
    armed_step = d.get("batch", False) and hi[0] >= 6
    tags = [v >> 61 for v in raw]
    digital = (d.get("frontIO") or {}).get("source", 0) in (2, 3)
    if digital:
        require(tags == [2, 3, 7, 4, 0] and raw[-1] == 0 and not d["diagnostic"], "digital event order")
    else:
        require(tags[0] == 2 and tags[-1] == 4 and sorted(tags[1:-1]) == [3, 5, 7], "event order")
    words = {v >> 61: v & ((1 << 61)-1) for v in raw}
    start, ref = words[2], words[3]
    dt = ref-start
    divider = _divider(d)
    stop = (dt+trail)//divider
    require(0 < start < ref == words[7] == row["firstReference" if first else "reference"] == expected and
            (not previous or start-previous >= 170001) and
            lead <= dt and stop <= words[4] <= stop+8 and
            dt+trail <= lo[4]*(157 if armed_step else 200)+512 and cursor <= dt*64, "reference or STOP count")
    lower, upper = lo[6] & 65535, lo[6] >> 16
    require(60 <= lower < upper <= 200, "TDC endpoints")
    width = upper-lower
    field = "firstTDCOffsetPS" if first else "tdcOffsetPS"
    if digital:
        middle = dt*8//divider
        require(field not in row, "unexpected digital fine time")
    else:
        fine = words[5]
        require((fine >> 12)-ref == -19 or 0 <= (fine >> 12)-ref < 128, "TDC coarse counter")
        time = (dt*16 + ((fine >> 8) & 15))*width - (min(max(fine & 255, lower), upper)-lower)
        middle, fraction = divmod(time, 2*width*divider)
        ps = 800*fraction/(2*width)
        require(type(row.get(field)) in (float, int) and near(ps, row[field]), "fractional time")

    require(middle >= lead*8//divider, "short pretrigger")
    floor = (middle-lead*8//divider)*8
    end = floor+3*(30976 if n == 4096 else 4*n+256)
    def parts(position, length):
        written = words[4]*64
        span = (1 << 29)//slots
        require(0 <= position <= written-length and written-position <= span, "read bounds")
        boundary = (position//span+1)*span
        split = position+length > boundary
        if split:
            require(max(0, written-span) <= boundary-length and boundary+length <= written, "split bounds")
        if quarter:
            require(floor <= position and position+length <= end and
                    (not split or floor <= boundary-length and boundary+length <= end), "compact slot")
        return 1 + int(split)

    base = (middle-pre//2)//16*128
    witness = (middle // 16 * 16-1024)*8
    if quarter:
        offset = 0 if n == 4096 else min(max(0, pre//32*16-1024), n//2+32-2080)
        witness = base+offset*8
    reads = parts(witness, 16640)
    if hi[0] >= 5:
        reads += parts(base, 30976 if n == 4096 else 4*n+256)
    else:
        reads += sum(parts(base+i, 30976) for i in range(0, 4*n, 30720))
    require(reads == expected_reads, "physical reads")
    if not d["diagnostic"]:
        # Passive captures deliberately omit samples. Check consistency
        # of the ranges. Never infer a connector's amplitude from them.
        signals = row["firstSignals" if first else "signals"]
        require(len(signals) == 2, "signal count")
        for i, s in enumerate(signals):
            v = [s[k] for k in ("minMV", "beforeMV", "afterMV", "maxMV")]
            require(s["input"] == i and all(type(x) in (float, int) and math.isfinite(x) for x in v)
                    and all(v[0]-1e-6 <= x <= v[3]+1e-6 for x in v[1:3])
                    and (not (d.get("frontIO") or {}).get("source") or "nearestCrossingNS" not in s),
                    "signal summary")
        return {}, None
    samples = base64.b64decode(row["firstDiagnosticSamples" if first else "diagnosticSamples"], validate=True)
    signals = row["firstSignals" if first else "signals"]
    require(len(samples) == n*4 and len(row["diagnosticScales"]) == 2 and
            len(signals) == (1 if quad else 2), "length")
    inputs = [[], []]
    for group in struct.iter_unpack("<hhhh", samples):
        require(all(v & 63 == 0 for v in group), "10-bit format")
        if quad:
            inputs[source].extend(group[i] >> 6 for i in (0, 2, 1, 3))
        else:
            for i, code in enumerate(group):
                inputs[i//2].append(code >> 6)
    if quad:
        n, pre = 2*n, 2*pre
    levels = [None, None]
    for i, codes in enumerate(inputs):
        if quad and i != source:
            continue
        scale, measured = row["diagnosticScales"][i], signals[0 if quad else i]
        center = (hi[5] >> (i*16)) & 65535
        columns = [0, 2, 1, 3] if quad else [i*2, i*2+1]
        require(i == scale["input"] == measured["input"] and scale["columns"] == columns and
                scale["offsetDAC"] == center and 0 < scale["mvPerCode"] < 10 and
                math.isfinite(scale["zeroMV"]), "ADC layout")
        if i == source:
            require(8192 <= hi[22] <= 57344 and (center-hi[22] if up else hi[22]-center) > 500,
                    "offset direction")
        x = [code*scale["mvPerCode"]+scale["zeroMV"] for code in codes]
        count = n//8
        means = [sum(x[:count])/count, sum(x[-count:])/count]
        require(all(near(v, measured[k]) for v, k in zip(means+[min(x), max(x)],
                ("beforeMV", "afterMV", "minMV", "maxMV"))), "sample statistics")
        levels[i] = means
        inputs[i] = x
    x = inputs[source]
    frac = ps / (200 if quad else 400)
    index = pre + int(frac)
    value = x[index] + (x[index+1]-x[index]) * (frac-int(frac))
    # A local average suppresses ADC noise on the slow internal DAC ramp.
    half = 1024 if quad else 512
    window = slice(pre-half, pre+half)
    around = x[window]
    mean = sum(around)/len(around)
    # Even and odd averages use the same aperture in each mode.
    lanes = [sum(around[k::2])/half for k in range(2)]
    peer = None if quad else sum(inputs[1-source][window])/1024
    target, rearm = row["activeMV"], row["rearmMV"]
    require(abs(target-d["levelMV"]) < 2 and (target-rearm if up else rearm-target) > 0, "trip settings")
    before, after = levels[source]
    summary = dict(port=d["module"]["port"], channel=source, rising=up, points=n, ordinal=ordinal,
                   pretriggerPoints=pre, preTicks=lead, postTicks=trail, observedTailTicks=words[4]-dt,
                   order="".join(map(str, tags)), reads=reads, tdcOffsetPS=ps, tripMV=target,
                   beforeMV=before, afterMV=after, atRefMV=value, nearRefMV=mean, differenceMV=mean-target,
                   laneMeansMV=lanes, peerMeanMV=peer,
                   directionMatches=after > before if up else after < before,
                   spansTrip=min(x) <= target <= max(x))
    if quad:
        summary["quarterMeansMV"] = [sum(around[k::4])/512 for k in range(4)]
    return summary, inputs


def _incomplete(d):
    """A single controlled return step, no second edge and no host DMA."""
    _shape(d, 2, 0, partial=1, incomplete=True)
    require(d["batch"] is True and d["diagnostic"] is True and d["traverse"] is False and
            d["verifiedUnmap"] is True and not d["hold"] and not d["hits"] and
            len(d["receipts"]) == 1 and d["module"]["serviceID"] > 0 and
            "correction" not in d, "incomplete test")
    r = d["receipts"][0]
    p, lo, hi = _header(r)
    channel, rising, level = d["input"], d["rising"], d["levelMV"]
    tiles = (p[2] >> 48) & 31
    q, _, _, _ = _geometry(d, r, hi[0], 4096*tiles)
    ticket = ((0x5c60+_holdoff(d, hi[0], 2)+q*32 | tiles) << 48) | r["ordinal"] << 16 | _key(channel, rising, level)
    require(hi[0] >= 10 and lo[0] == 0x52454631 and (tiles in (1, 4) or (hi[0] >= 14 and tiles == 16)) and q and p[2] == ticket and
            d["module"]["registryID"] == p[1] > 0 and level == d["programmedMV"] == (-40 if rising else 40)
            and _width(d, r, hi[0], level) == 0, "partial ticket")
    c = _cycle(r, r["ordinal"])
    _baseline(p)
    center = (hi[5] >> (16*channel)) & 65535
    require(0 < (lo[5] & 65535) < lo[5] >> 16 < 4096 and 60 <= (lo[6] & 65535) < (lo[6] >> 16) <= 200
            and 8192 <= hi[22] <= 57344 and (center-hi[22] if rising else hi[22]-center) > 500 and
            _budget(r, True, True) and 64 <= p[21] < 1 << 29 and not p[21] % 8 and
            c["diagnosticBiasUS"] < r["diagnosticStepUS"] == lo[22] < 50000, "partial step")
    require(r["partial"] is True and r["cancelled"] is False and r["triggered"] is False and
            r["pointsPerInput"] == r["reads"] == 0 and r["signals"] == [] and
            not any(k in r for k in ("diagnosticSamples", "diagnosticScales", "reference", "tdcOffsetPS")) and
            p[3] == p[11] == hi[12] == lo[31] == 0 and not any(p[15:21]+p[32:]) and
            p[14] < 1 << 61 and p[23] == 0x300000001 and p[30] == 1, "partial DMA or data")
    require(hi[6] == 0x7d7f and p[7] == 0x100000005 and lo[8] == 0xc03 and
            hi[8] & 32 and not hi[8] & ~0x68 and lo[9] in (2, 0x3c076) and hi[9] == 0x46 and
            p[10] == 0x10df0003c076 and p[26] == 0x11df000010df and
            64 <= p[29] < 9*(1 << 28) and not p[29] % 8 and
            (not p[13] or (p[29] <= p[13] < 9*(1 << 28) and not p[13] % 8)), "partial receiver")
    require(0 < p[28] < 40000 and 1 <= lo[12] <= 82 and p[28]+2500*(lo[12]-1)+60000 <= lo[4] and
            200000 <= r["waitUS"] == lo[4] < 210000 and
            hi[31]+lo[4]-60000 <= r["elapsedUS"] == hi[4] <= 1500000, "partial timing")
    return dict(port=d["module"]["port"], ordinal=r["ordinal"], partialArms=1,
                segmentsPerArm=2, holdoffUS=d.get("holdoffUS", 0),
                steps=[], reads=0, timestampBytes=0, waitUS=lo[4])


def bench(d):
    rows = d["receipts"]
    if d.get("incompleteTest"):
        return _incomplete(d)
    require(d["batch"] is True and d["diagnostic"] is True and len(rows) == d["hits"] and
            1 <= len(rows) <= 64, "diagnostic batch")
    results, cycles = [], []
    first = rows[0]["ordinal"]
    if _header(rows[0])[2][0] >= 10:
        _shape(d, 2 if len(rows[0]["proof"]) == 40 else 1, len(rows))
    for i, row in enumerate(rows):
        stats, _ = decode(dict(d, hits=1, records=d.get("segmentsPerArm", 1), receipts=[row]))
        p, _, _ = _header(row)
        _baseline(p, rows[i-1] if i else None)
        c = _cycle(row, first)
        require(row["ordinal"] == first+i and row["proof"][0] == rows[0]["proof"][0] and (not i or
                (_successor(cycles[-1], c) and p[14] == rows[i-1]["reference"] and
                 stats["points"] == results[0]["points"] and
                 row["diagnosticScales"] == rows[0]["diagnosticScales"])), "step sequence continuity")
        results.append(stats)
        cycles.append(c)
    # The board clock runs across arms. An internal step also has a DAC
    # settling delay after REF, so show the full hardware interval as well
    # as the host's narrower completion-to-ARM interval. They are distinct.
    start = [int(r["proof"][16], 16) & ((1 << 61)-1) for r in rows]
    ticks_us = 0.0064
    ref_to_start = [(start[i+1]-r["reference"])*ticks_us for i, r in enumerate(rows[:-1])]
    clock_delta = [(start[i+1]-start[i])*ticks_us-(b["armedUS"]-a["armedUS"])
                   for i, (a, b) in enumerate(zip(cycles, cycles[1:]))]
    return dict(steps=results, segmentsPerArm=2 if "first" in results[0] else 1,
                holdoffUS=d.get("holdoffUS", 0), refToNextStartUS=ref_to_start,
                startIntervalDifferenceUS=clock_delta, **cycle_stats(cycles))


def _alignment_waveform(d, rows, i, pt, command, channel, rising, band, version, front):
    sign = 1 if rising else -1
    row = rows[i]
    level = command*2.5
    require(_source(pt, version) == (channel, rising), "alignment source")
    require(_calibration_band(pt) == band, "alignment bandwidth")
    if band != 20:
        before, _, high0 = _header(rows[0])
        actual, _, high = _header(row)
        require((high[5], actual[27], high[31]) == (high0[5], before[27], high0[31]), "band sweep changed")
    quad = "quadInput" in d["correction"]
    if quad:
        require(type(d["correction"]["quadInput"]) is int and d["correction"]["quadInput"] == channel
                and band == 20 and "timing" not in d, "quad correction")
        front = dict(shortPretriggerPercent=50)
    t, inputs = decode(dict(**front, module=d["module"], diagnostic=True, hold=False, batch=False, traverse=True,
                       hits=1, verifiedUnmap=True, input=channel, rising=rising, levelMV=level,
                       receipts=[row], segmentsPerArm=1, records=1, partialArms=0, incompleteTest=False,
                       **({"holdoffUS": 0} if version >= 13 else {}),
                       **({"hysteresisPercent": 0} if version >= 9 else {})), quad=quad)
    proof, _, hi = _header(row)
    require(5 <= hi[0] <= VERSION and row["proof"][0] == rows[0]["proof"][0] and
            pt["steps"] == command and t["points"] == (131072 if quad else 65536) and
            row["ordinal"] == pt["ordinal"] == rows[0]["ordinal"]+i and
            row["reference"] == pt["reference"] and (not i or proof[14] == rows[i-1]["reference"]) and
            row["diagnosticScales"] == rows[0]["diagnosticScales"], "alignment order")
    a, b = t["laneMeansMV"]
    if quad:
        lanes = t["quarterMeansMV"]
        require("peerMV" not in pt and len(pt["quarterMeansMV"]) == 4 and max(lanes)-min(lanes) < 6 and
                all(near(x, y) for x, y in zip(lanes, pt["quarterMeansMV"])), "quad core readings")
    else:
        require("quarterMeansMV" not in pt and near(t["peerMeanMV"], pt["peerMV"]) and
                abs(t["peerMeanMV"]) < 15, "peer reading")
    mean = t["nearRefMV"]
    require(near(a, pt["evenMV"]) and near(b, pt["oddMV"]) and near(t["tripMV"], pt["tableMV"]) and
            all(near(t[k], pt[k]) for k in ("beforeMV", "afterMV")) and
            abs(t["tripMV"]-level) < 1 and
            (-30 <= t["differenceMV"] <= 48 if "slewMVPerNS" in pt.get("internalSample", {}) else
             abs(t["differenceMV"]) <= 30) and
            abs(a-b) < 6 and
            max(abs(t["beforeMV"]), abs(t["afterMV"])) < 160 and
            (mean-t["beforeMV"])*sign > 4 and (t["afterMV"]-mean)*sign > 4, "alignment waveform")
    return t, inputs


def _timed_window(values, summary, walk=False):
    n, offset = summary["pretriggerPoints"], summary["tdcOffsetPS"]
    require(n == 32768 and len(values) == 65536 and 0 <= offset < 800, "timing window")
    y = values[n-512:n+512]
    require(all(math.isfinite(v) and abs(v) < 250 for v in y), "timing voltage")
    a, b = summary["laneMeansMV"]
    mean = (a+b)/2
    slope = math.fsum((i-511.5)*v for i, v in enumerate(y)) / (1024*(1024**2-1)/12)
    def depth(i):
        return mean+(i-511.5)*slope-y[i]
    index = max(range(272, 433), key=depth)
    peak = max(0., depth(index))
    peak_lead = (512-index)*400+math.floor(offset+.5) if peak >= 8 else None
    require(peak <= 100, "transient peak")

    def pick(ps):
        if peak < 8:
            return a, b, 0. if walk else None
        z = 512+(offset-ps)/400
        def lane(t, k):
            j = int((t-k)/2)*2+k
            return y[j]+(t-j)*(y[j+2]-y[j])/2
        if walk:
            rate = sum(lane(z+1, k)-lane(z-1, k) for k in (0, 1))/1.6
            def average(k):
                # Average the four-point Lagrange interpolant over
                # three adjacent instants, equally for both ADC lanes.
                def cubic(t):
                    j = int((t-k)/2)*2+k
                    u = (t-j)/2
                    return (-u*(u-1)*(u-2)*y[j-2] + 3*(u+1)*(u-1)*(u-2)*y[j]
                            - 3*(u+1)*u*(u-2)*y[j+2]+(u+1)*u*(u-1)*y[j+4])/6
                return (cubic(z-1)+cubic(z)+cubic(z+1))/3
            return average(0), average(1), rate
        return tuple((lane(z-1, k)+lane(z+1, k))/2 for k in (0, 1))+(None,)
    return peak, pick, peak_lead


def _timed_alignment(d):
    if __package__:
        from . import verify_native_selfcal as native
    else:
        import verify_native_selfcal as native
    rows, timing, correction = d["receipts"], d["timing"], d["correction"]
    single = "exactStep" in correction
    require(d["verifiedUnmap"] is True and len(rows) == (42 if single else 60), "timed alignment count")
    version = _header(rows[0])[2][0]
    channel, rising = _source(correction, version)
    band = _calibration_band(correction)
    require(16 <= version <= VERSION and band in (175, 300) and not rising, "timed alignment route")
    source = dict(input=channel, rising=rising)
    report = dict(source=source, points=d["points"], timing=timing)
    nodes, scan = native.NODES, native.SCAN
    if single:
        report["exactStep"] = correction["exactStep"]
        nodes, scan = (report["exactStep"],), (report["exactStep"],)*9
    calculated = native.comparator(report, source, band)
    native.same(correction, calculated, "timed correction")
    _profile(correction, nodes[0]*2.5 if single else 0, version)
    controls = native.controls(report)
    front = dict(triggerSource=f"CH {channel}",
                 frontIO=dict(source=0, reject=0, pin=0, event=0, clockOut=False, bandMHz=band))
    fit = []
    for i, pt in enumerate(controls+d["points"]):
        summary, inputs = _alignment_waveform(d, rows, i, pt, pt["steps"], channel, rising, band, version, front)
        walk = "slewMVPerNS" in pt.get("internalSample", {})
        peak, pick, peak_lead = _timed_window(inputs[channel], summary, walk)
        if i < len(controls):
            require(near(peak, timing["controls"][i]["peakMV"]), "control peak")
            continue
        sample = pt["internalSample"]
        a, b, rate = pick(timing["leadPS"])
        if walk:
            require(near(rate, sample["slewMVPerNS"]) and peak_lead == sample.get("peakLeadPS"), "ADC slew or peak position")
        require(near(peak, sample["peakMV"]) and near(a, sample["evenMV"]) and
                near(b, sample["oddMV"]), "timed level")
        if len(fit) < len(native.FIT):
            fit.append((pick, summary["tripMV"]))

    def score(ps):
        errors = []
        for pick, mv in fit:
            a, b, rate = pick(ps)
            level = (a+b)/2+(native.walk_mv(rate) if rate is not None else 0)
            errors.append(level-mv-timing["anchorMV"])
        return math.floor(sum(e*e for e in errors)/len(errors)*1e6+.5)

    coarse = [score(t) for t in range(48000, 80001, 200)]
    center = 48000+200*coarse.index(min(coarse))
    fine = [score(t) for t in range(center-180, center+181, 20)]
    require(coarse == timing["coarse"] and fine == timing["fine"], "raw timing search")
    errors = {int(t*2.5): [] for t in nodes}
    for t, p in zip(scan, d["points"][-len(scan):]):
        measured, _ = native.sample(p, p["steps"], source)
        errors[int(t*2.5)].append(measured-2.5*t)
    shifts = {int(t*2.5): 2.5*k for t, k in zip(nodes, calculated["nodeSteps"])}
    return dict(port=d["module"]["port"], channel=channel, rising=rising, bandwidthMHz=band,
                biasMV=calculated["biasMV"], shiftMV=calculated["deltaSteps"]*2.5, shiftsMV=shifts,
                comparisonCount=2*len(scan), maximumMedianErrorMV=calculated["maximumMedianErrorMV"],
                controlCount=len(controls), fitCount=len(fit), validationCount=len(scan),
                **({"exactMV": nodes[0]*5//2} if single else {}),
                measurementLeadPS=timing["leadPS"], anchorMV=timing["anchorMV"], errorsMV=errors)


def alignment(d):
    """Reconstruct the fit and every held-out error from original ADC words."""
    require(type(d.get("correction")) is dict, "alignment correction")
    if "timing" in d:
        return _timed_alignment(d)
    require("measurementLeadPS" not in d["correction"] and "exactStep" not in d["correction"] and
            all("internalSample" not in p for p in d["points"]), "missing timing")
    train = [-16, 0, 16, 0, 16, -16, 16, -16, 0]
    test = [-16, -8, 0, 8, 16, 16, 8, 0, -8, -16, 0, 16, -8, 8, -16]
    rows, points = d["receipts"], d["points"]
    require(d["verifiedUnmap"] is True and rows and len(rows) == len(points), "alignment count")
    version = _header(rows[0])[2][0]
    channel, rising = _source(d["correction"], version)
    band = _calibration_band(d["correction"])
    front = {}
    if band != 20:
        front = dict(triggerSource=f"CH {channel}",
                     frontIO=dict(source=0, reject=0, pin=0, event=0, clockOut=False, bandMHz=band))
    passes = 3 if version >= 7 else 1
    require(len(rows) == len(train)+passes*len(test), "alignment count")
    targets = sorted(set(test))
    baseline, alternatives, selection, residuals = {}, {}, {}, {}
    by_level, validation, offsets = {}, {}, []
    shift, bias = 0, 0
    for i, target in enumerate(train+test*passes):
        if i == len(train):
            bias = median(offsets)
            shift = max(-8, min(8, _rounded(-bias/2.5)))
            selection = {k: shift for k in targets}
            require(abs(bias) <= 22.5 and abs(bias+2.5*shift) <= 2.5 and
                    all(abs(median(v)-bias) <= 4 for v in by_level.values()) and
                    all(abs(v-bias) < 7 for v in offsets), "fit residuals")
        if i == len(train)+len(test):
            for k in targets:
                neighbor = shift+(1 if median(baseline[k]) < 0 else -1)
                selection[k] = neighbor if abs(neighbor) <= 8 else 2*shift-neighbor
        if i == len(train)+2*len(test):
            for k in targets:
                if median(map(abs, alternatives[k])) >= median(map(abs, baseline[k])):
                    selection[k] = shift
        pt = points[i]
        command = target+selection.get(target, 0)
        t, _ = _alignment_waveform(d, rows, i, pt, command, channel, rising, band, version, front)
        mean = t["nearRefMV"]
        if i < len(train):
            by_level.setdefault(target, []).append(t["differenceMV"])
            offsets.append(t["differenceMV"])
        elif i < len(rows)-len(test):
            group = baseline if i < len(train)+len(test) else alternatives
            group.setdefault(target, []).append(mean-target*2.5)
        else:
            error = mean-target*2.5
            require(abs(error) <= 7.5, "validation error")
            validation.setdefault(target, []).append(error)
            residuals.setdefault(target, []).append(t["differenceMV"])
    worst = max(abs(median(v)) for v in validation.values())
    correction = d["correction"]
    _profile(correction, 0, version)
    if passes == 3:
        require([selection[k] for k in targets] == correction["nodeSteps"] and
                all(near(median(residuals[k]), z) for k, z in zip(targets, correction["nodeBiasMV"])),
                "selection or measured offset")
    require(shift == correction["deltaSteps"] and near(bias, correction["biasMV"]) and
            near(worst, correction["maximumMedianErrorMV"]) and worst <= 3.75 and
            (abs(bias) < 5 or worst < abs(bias)*0.75), "reported correction")
    return dict(port=d["module"]["port"], channel=channel, rising=rising, bandwidthMHz=band,
                **({"quadInput": channel} if "quadInput" in correction else {}), biasMV=bias, shiftMV=shift*2.5,
                shiftsMV={int(k*2.5): selection[k]*2.5 for k in targets}, comparisonCount=(passes-1)*len(test),
                maximumMedianErrorMV=worst, fitCount=len(train), validationCount=len(test),
                errorsMV={int(k*2.5): v for k, v in validation.items()})


def _kind(d):
    require(type(d) is dict, "expected a JSON object")
    if "receipts" not in d:
        return "rolling"
    if "points" in d:
        require("diagnostic" not in d, "ambiguous alignment")
        return "calibration"
    if d["diagnostic"] is False:
        return "quiet"
    return "bench" if d.get("batch") else "step"


def _verified_roll(d):
    if __package__:
        from .verify_rolling import receipt
    else:
        from verify_rolling import receipt
    # These standalone module-live receipts have a registry ID but no
    # DriverKit service ID. Require both neighbouring REF calls on one service.
    info = receipt(d)
    require(d["version"] == 309 and info["Round"] == 1, "expected one module-live run")
    return info["Stop"]


def session(documents):
    """Audit consecutive REF calls from one binding, in caller-supplied order."""
    previous = module = version = centers = first = reference = stop = band = None
    calls = rolling = arms = frames = pairs = partial = empty = reads = discarded = 0
    aligned = matched = automatic = 0
    fits = {}
    for d in documents:
        kind = _kind(d)
        current = _calibration_band(d["correction"]) if kind == "calibration" else (d.get("frontIO") or {}).get("bandMHz", 20)
        require(band is None or current == band, "session input bandwidth changed")
        band = current
        if kind == "rolling":
            require(previous is not None and stop is None, "unexpected rolling run")
            stop = _verified_roll(d)
            require(d["registryID"] == hex(module["registryID"]) and
                    d["centers"] == [centers & 65535, centers >> 16], "rolling module or centers")
            rolling += 1
            continue

        m = d["module"]
        require(type(m) is dict and type(m["port"]) is int and 0 <= m["port"] <= 255 and m["port"] != 4 and
                all(type(m[k]) is int and 0 < m[k] < 1 << 64 for k in ("registryID", "serviceID")) and
                m["registryID"] != m["serviceID"] and (module is None or module == m), "binding changed")
        module = m
        calls += 1
        rows = d["receipts"]
        require(type(rows) is list and rows, "empty run")
        if version is None:
            p = _header(rows[0])[0]
            version, centers = p[0] >> 32, p[5] >> 32
            first, reference = rows[0]["ordinal"], p[14]
            require(version >= 12 and 0 < (centers & 65535) < 65535 and
                    0 < centers >> 16 < 65535, "session version or centers")
        check = None
        if kind == "calibration":
            checked = alignment(d)
            aligned += len(rows)
            # Only the final independent pass establishes the expected DAC
            # codes. A single level has nine observations, a sweep has 15.
            count = checked["validationCount"]
            codes = {}
            for r, point in zip(rows[-count:], d["points"][-count:]):
                dac = _header(r)[1][5]
                require(codes.setdefault(point["steps"], dac) == dac, "unstable calibration DAC")
            source = (*_source(d["correction"], version), d["correction"].get("quadInput"))
            # A newer full sweep supersedes all earlier single levels on
            # this comparator. A single level supersedes only its target.
            if "exactMV" not in checked:
                fits[source] = {}
            fits.setdefault(source, {})[checked.get("exactMV")] = (d["correction"], codes)
        elif kind == "quiet":
            # A successful hardware trigger after a STOP is part of the
            # same journal. Validate the actual hits as strictly as --events.
            _passive(d, any(r["triggered"] is True for r in rows), rolling_stop=stop)
            known = fits.get((d["input"], d["rising"], None), {})
            fit = known.get(d["levelMV"], known.get(None))
            if fit and d.get("correction") is not None:
                require(d["correction"] == fit[0], "calibration changed")
                check = fit[1].get(d["programmedMV"]/2.5)
        elif kind == "bench":
            bench(d)
        else:
            decode(d)

        for r in rows:
            p, lo, hi = _header(r)
            require(hi[0] == version and hi[5] == centers and type(r["ordinal"]) is int and
                    0 < r["ordinal"] == first+arms < 0xffffffff, "session sequence")
            require(p[14] == reference and (not p[15] or p[15] > reference), "last REF changed")
            if stop is not None:
                require(p[24] == stop and p[25] == 0, "rolling STOP handoff")
                stop = None
            else:
                _baseline(p, previous)
            if check is not None:
                # Rising uses the upper comparator, falling the lower.
                mask = (0xffff0000 if d["rising"] else 0xffff) if d["hysteresisPercent"] else 0xffffffff
                require((lo[5] ^ check) & mask == 0, "calibration DAC mismatch")
                matched += 1
                automatic += int(d["hysteresisPercent"] == 0)
            if r["triggered"]:
                reference = p[15]
                frames += p[30]
                pairs += int(p[30] == 2)
                reads += r["reads"]
            elif r.get("discardedAtStop"):
                discarded += r["discardedAtStop"]
            elif r["partial"]:
                partial += 1
            else:
                empty += 1
            arms += 1
            previous = r
    require(calls >= 2 and stop is None, "provide at least two REF runs and end on REF")
    return dict(port=module["port"], firstOrdinal=first, lastOrdinal=first+arms-1,
                refCalls=calls, rollingTransitions=rolling, arms=arms, deliveredFrames=frames,
                twoEdgeArms=pairs, partialArms=partial, emptyArms=empty, discardedAtStop=discarded,
                alignmentArms=aligned, otherSingleArms=frames-2*pairs-aligned,
                waveformDMAs=reads, matchedCalibrationArms=matched, matchedAutomaticRearmArms=automatic)


# A maximal batch has 64 arms x two 65,536-point, dual-input records.
# The binary samples alone occupy 32 MiB before Base64 and proofs.
_LIMIT_MIB = dict(step=1, quiet=4, calibration=24, bench=48, rolling=1)


def _read(path, kind=None):
    def unique(pairs):
        d = dict(pairs)
        require(len(d) == len(pairs), "duplicate JSON key")
        return d
    limit = _LIMIT_MIB[kind or "bench"] << 20
    if path is None:
        require(kind in ("step", "calibration"), "stdin requires a bounded step or calibration receipt")
        data = sys.stdin.buffer.read(limit+1)
    else:
        require(path.stat().st_size <= limit, "oversized receipt")
        with path.open("rb") as stream:
            data = stream.read(limit+1)
    size = len(data)
    require(size <= limit, "oversized receipt")
    d = json.loads(data.decode("utf-8"), object_pairs_hook=unique)
    if kind is None:
        require(size <= _LIMIT_MIB[_kind(d)] << 20, "oversized session receipt")
    return d


def quad_step(d):
    """Audit the fixed midpoint self-test, never an ordinary held record."""
    row, source = d["receipt"], d["input"]
    require(type(source) is int and source in (0, 1) and d["triggered"] is True
            and d["restoredTwoInput"] is True and d["samples"] == 131072
            and d["sampleRateHz"] == 5000000000 and d["bandwidthMHz"] == 20
            and d["provisionalCSVOrder"] == [0, 2, 1, 3] and d["timebaseVerified"] is False
            and d["voltageVerified"] is False and d["physicalCoreIdentityVerified"] is False, "quad step")
    rising = not (_header(row)[0][2] & 2)
    return decode(dict(module=d["module"], diagnostic=True, hold=False, batch=False,
                       hits=1, verifiedUnmap=True, input=source, rising=rising, levelMV=-40 if rising else 40,
                       receipts=[row], segmentsPerArm=1, records=1, partialArms=0, incompleteTest=False,
                       shortPretriggerPercent=50, holdoffUS=0, hysteresisPercent=0), quad=True)


def load(filename):
    d = _read(Path(filename), "step")
    return quad_step(d) if "receipt" in d and "receipts" not in d else decode(d)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--quiet-run", action="store_true", help="require zero hits in every passive arm")
    mode.add_argument("--events", action="store_true", help="verify live-ref-fast hardware event receipts")
    mode.add_argument("--bench", action="store_true", help="verify every step of a disconnected batch")
    mode.add_argument("--transition", action="store_true", help="profile the internal edge on a 65536-point span (use - for stdin)")
    mode.add_argument("--calibration", action="store_true", help="recompute the selected comparator fit and independent checks (use - for stdin)")
    mode.add_argument("--session", action="store_true", help="audit consecutive calls for one binding in given order, including intervening module-live JSON")
    parser.add_argument("receipts", nargs="+", type=Path)
    args = parser.parse_args()
    if (args.transition or args.calibration) and args.receipts.count(Path("-")) > 1:
        parser.error("only one receipt can come from stdin")
    results = []
    path = None
    def stream():
        nonlocal path
        for path in args.receipts:
            yield _read(path)
    try:
        if args.session:
            results.append(session(stream()))
        else:
            for path in args.receipts:
                if args.quiet_run:
                    results.append(quiet(_read(path, "quiet")))
                elif args.events:
                    results.append(events(_read(path)))
                elif args.transition:
                    results.append(transition(_read(None if path == Path("-") else path, "step")))
                elif args.calibration:
                    results.append(alignment(_read(None if path == Path("-") else path, "calibration")))
                elif args.bench:
                    results.append(bench(_read(path, "bench")))
                else:
                    results.append(load(path)[0])
    except (KeyError, TypeError, ValueError, OverflowError, OSError, IndexError) as exc:
        print(f"{path}: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(results, allow_nan=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
