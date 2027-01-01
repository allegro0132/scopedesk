#!/usr/bin/env python3
"""Audit the JSON from a paired Live session (protocol 2).

Reconstruct both timestamp streams, DMA window counts and cross-card
handoffs. Optionally compare a preceding calibration file or stdin stream.
A matched pair of REF events does not measure the time difference between
ADC sample apertures. This tool never opens a device.
"""

import argparse
import json
import math
from pathlib import Path
from statistics import median
import sys

from verify_live_reference import (_baseline, _cycle, _header, _key, _settled, _stop_snapshot, _successor,
                                   _calibration_band, _profile, _read, _source, alignment, near, require)
from verify_live_reference import events, quiet
from verify_native_selfcal import SCAN, binding, same, unique

MASK = (1 << 61) - 1
LIMIT = 152 << 28
PERIODS = (0, 2500, 5000, 10000, 20000)
CYCLES = ("source", "listener")


def uint(x, end=1 << 64):
    return type(x) is int and 0 <= x < end


def identity(a, b):
    for k in ("switchID", "controller"):
        require(uint(a[k]) and a[k] and a[k] == b[k] and uint(b[k]), "different chassis")
    for k in ("port", "serviceID", "registryID"):
        require(a[k] != b[k] and all(uint(card[k]) and card[k] for card in (a, b)), "device identity")
    require(a["bdf"] != b["bdf"] and all(isinstance(card["bdf"], str) and card["bdf"] for card in (a, b)), "BDF")


def geometry(points, quarter):
    before = points * quarter // 4
    length = 30976 if points == 4096 else 4*points + 256
    return before, length, (length+4*before)//64, (2*length-4*before)//64 + 9


def ticket(doc, rx, test, ordinal, value):
    points, slots = doc["points"], doc["segments"]
    quarter = (value >> 53 & 7) - 3
    tag = 0x58 if test else 0x59
    hold = 0
    if slots == 2:
        tag = 0x5b if test else 0x5a
        delta = (value >> 56) - tag
        require(delta in (0, 6, 10, 14, 18), "holdoff index")
        tag += delta
        hold = PERIODS[0 if not delta else (delta-2)//4]
    require(quarter in (1, 2, 3), "position")
    chan = int(doc["input"] == "CH 1")
    factor = 10 if doc["input"] == "TRIG" else 1
    mv = doc["programmedMV"]
    key = _key(0, True, 0) if rx else _key(chan, doc["rising"], mv / factor)
    require(not test or mv == (-40 if doc["rising"] else 40), "step target")
    expected = (tag << 56) | ((3+quarter) << 53) | ((points//4096) << 48) | (ordinal << 16) | key
    width = 0 if rx or test else value & 0xc00
    require(value == expected | width, "arm ticket")
    return quarter, hold


def parts(middle, points, quarter, slots, stop):
    before, length, lead, _ = geometry(points, quarter)
    start = (middle-lead*8)*8
    base = (middle-before//2)//16*128
    witness = base if points == 4096 else (middle//16*16-1024)*8
    written = stop*64
    span = (1 << 29)//slots

    def count(pos, n):
        require(0 <= start <= pos and pos+n <= start+3*length and
                pos+n <= written <= pos+span, "DMA bounds")
        boundary = (pos//span+1)*span
        if pos+n <= boundary:
            return 1
        require(max(start, written-span) <= boundary-n and
                boundary+n <= min(start+3*length, written), "split DMA")
        return 2
    require(base <= witness and witness+16640 <= base+length, "witness")
    return [16640]*count(witness, 16640) + [length]*count(base, length)


def segments(p, lo, hi, row, side, q, hold, points):
    rx = side == "listener"
    slots = 2 if len(p) == 40 else 1
    _, _, lead, trail = geometry(points, q)
    raw = p[16:21]+p[32:37]
    if slots == 2 and raw[4] >> 61 == 2 and raw[5] >> 61 == 4:
        raw[4], raw[5] = raw[5], raw[4]
    refs, fine_ps, sizes = [], [], []
    lower, upper = lo[6] & 65535, lo[6] >> 16
    reads = [lo[37], hi[37]] if slots == 2 else [hi[3]]
    require(sum(reads) == hi[3], "total reads")
    stop_at = origin = 0
    for i in range(slots):
        words = raw[i*5:i*5+5]
        tags = [x >> 61 for x in words]
        if rx:
            require(tags == [2, 3, 7, 4, 0] and not words[-1], "listener events")
        else:
            require(tags[0] == 2 and tags[-1] == 4 and sorted(tags[1:-1]) == [3, 5, 7], "source events")
        values = {x >> 61: x & MASK for x in words}
        start, ref, stop = values[2], values[3], values[4]
        key = side + ("First" if i+1 < slots else "REF")
        dt = ref-start
        cursor = p[38 if i else 21]
        require(0 < start < ref == values[7] == row[key] and uint(row[key]) and
                dt >= lead and dt+trail <= stop <= dt+trail+8 and cursor <= dt*64, "timestamp")
        if not i:
            origin = start
            require(not p[14] or start-p[14] >= 170001, "prior record")
        else:
            require(start >= stop_at and start-refs[-1] >= trail and
                    ref-refs[-1] >= hold*625//4, "segment spacing")
        stop_at = start + stop
        require(ref-origin+trail <= lo[4]*157+512, "time bound")
        middle = dt*8
        if not rx:
            fine = values[5]
            coarse = (fine >> 12)-ref
            require(coarse == -19 or 0 <= coarse < 128, "TDC")
            width = upper-lower
            fraction = min(max(fine & 255, lower), upper)-lower
            require(0 < width <= 255, "fine clock range")
            phase = (fine >> 8 & 15)*width - fraction
            # Clamping is only for reconstructing physical DMA addresses.
            # It does not recover a missing inter-module timing measurement.
            fine_ps.append(400*phase/width if lower <= (fine & 255) <= upper else None)
            middle = (dt*16*width + phase)//(2*width)
        sizes_here = parts(middle, points, q, slots, stop)
        require(len(sizes_here) == reads[i], "physical reads")
        sizes.extend(sizes_here)
        refs.append(ref)
    require(p[15] == refs[-1] and (slots > 1 or side+"First" not in row), "last reference")
    return refs, fine_ps, sizes


def transfer(meta, ordinal, cycle, sizes, maximum, gated):
    release = meta["releasedUS"]
    require(uint(meta["ordinal"]) and meta["ordinal"] == ordinal and uint(release), "DMA identity")
    start, end = cycle["capturedUS"], cycle["readUS"]
    require(start <= release <= end and release-start < 135000 if gated and sizes else release == 0,
            "DMA barrier")
    slots = meta["windows"]
    require(type(slots) is list and len(slots) == len(sizes) <= 8, "DMA count")
    previous = max(start, release)
    peak = 0
    interior = []
    for index, (s, width) in enumerate(zip(slots, sizes)):
        require(all(uint(v) for v in s.values()) and s["index"] == index and s["bytes"] == width,
                "DMA geometry")
        issued, done, master = s["issuedUS"], s["doneUS"], s["masterUS"]
        require(previous <= issued < done <= end and done-issued <= master < 30000, "DMA clocks")
        minimum, last = s["firstBytes"], s["lastBytes"]
        a, b = s["firstUS"], s["lastUS"]
        require((0 < minimum <= last < width and issued <= a <= b <= done) or
                not (minimum or last or a or b), "DMA byte progress")
        if minimum < last and a < b:
            interior.append((a, b))
        previous = done
        peak = max(peak, master)
    require(peak == maximum, "DMA master duration")
    return interior


def local(doc, row, side, prior, first):
    rx = side == "listener"
    stamp = row["b" if rx else "a"]
    test = doc["diagnostic"] and not rx
    slots, points = doc["segments"], doc["points"]
    dropped = row.get(side+"Discarded", 0)
    proof = row[side+"Header"]
    lost = row.get("sourceDiscarded", 0) > 0
    solo = lost and not rx and bool(int(proof[3], 16) & 0xffffffff)
    hit, cancel = row["hit"] or solo, row["cancelled"] and not solo
    partial = (slots == 2 and not hit and int(proof[30], 16) == 1) if lost else row["partial"]
    n = stamp["ordinal"]
    c = row[side+"Cycle"]
    aux = dict(proof=proof, triggered=hit, partial=partial,
               cycle=c, ordinal=n, diagnosticStepUS=int(test))
    p, lo, hi = _header(aux)
    require(hi[0] in (15,16,17) and lo[0] == 0x52454631 and len(p) == (40 if slots == 2 else 32) and
            p[1] == doc[side]["registryID"] and 0 < n < 0xffffffff, "header")
    quarter, hold = ticket(doc, rx, test, n, p[2])
    _baseline(p, prior and prior["frame"])
    _cycle(aux, first)
    if prior:
        require(n == prior["frame"]["ordinal"]+1 and p[14] == prior["last"] and
                _successor(prior["frame"]["cycle"], c) and p[5] == prior["levels"] and
                p[2] == prior["ticket"] + (1 << 16) and stamp["code"] == prior["route"], "sequence")
    require(p[14] <= MASK and 60 <= lo[6] & 65535 < lo[6] >> 16 <= 200 and
            lo[8] == 0xc03 and lo[9] in (2, 0x3c076) and hi[9] in ((0x3c076, 0x3c077) if rx else (0x46,)) and
            p[10] == 0x10df0003c076 and hi[28] == stamp["code"] and
            p[26] == (0x10df000010df if rx else 0x11df000010df), "routing or clock")
    require((not lo[5]) if rx else (0 < lo[5] & 65535 < 4095 and 0 < lo[5] >> 16 < 4095), "DAC")
    bound = 3700000 if rx else 4000000
    # A pair waits out a holdoff. Its state is 13 meanwhile.
    spacing = hold if slots == 2 else 0
    waiting = 0x2000 if spacing else 0
    require(0 < lo[28] < 40000 and 0 < lo[12] <= bound//5000+34 and
            lo[4] >= lo[28]+(lo[12]-1)*5000-min(32, lo[12]-1)*4000 and
            lo[4] < bound+20000+(spacing if rx else 0) and hi[4] >= lo[4] and hi[4] <= 1500000+lo[4], "timing")
    if test:
        require(hit and 64 <= p[21] < 1 << 29 and not p[21] % 8 and
                (0 < lo[22] < 9000 if _settled(hi) else c["diagnosticBiasUS"] < lo[22] < 50000) and
                lo[22]+30000 <= lo[4] and
                8192 <= hi[22] <= 57344, "step")
        if slots == 2:
            require(64 <= p[38] and not p[38] % 8 and 30000 <= hi[39] <= 40000 and
                    lo[22]+30000+hi[39] < lo[39] < lo[22]+85000 and lo[39]+30000 <= lo[4], "second step")
    else:
        require((not p[22] or (not hit and dropped)) and not any(p[38:]) and
                p[21] == (1 if cancel else 0 if rx or hit else 2), "stop cause")
    if hit:
        require(not cancel and not row["partial"] and lo[3] == points//2 and hi[6] == 0x7fff and
                p[7] == 0x10000000a and hi[8] & 0x400 and not hi[8] & ~(0x468 | waiting) and
                p[11] == (32 if rx else 40)*slots and 0 < hi[12] < 50000 and not p[13] and
                p[23] == 0x400000001 and not p[29] and p[30] == slots and 0 < lo[31] < 50000, "transfer")
        refs, fine_ps, sizes = segments(p, lo, hi, row, side, quarter, hold, points)
    else:
        require(p[3] == p[11] == hi[12] == lo[31] == 0 and not any(p[15:21]+p[32:]) and
                p[23] == 0x300000001 and hi[6] == 0x7d7f and p[7] == 0x100000005 and
                hi[8] & 32 and not hi[8] & ~(0x68 | waiting if slots == 2 and p[30] else 0x28) and
                bin(hi[8]).count("1") <= lo[12] and
                not any(side+k in row for k in ("First", "REF")), "quiet state")
        _stop_snapshot(p, lo, hi, slots, LIMIT, sum(geometry(points, quarter)[2:]),
                       hold, dropped if p[22] else 0)
        require(lo[4] < bound if cancel else (3700000 <= lo[4] if rx else 3430000 <= lo[4] < bound), "expiry")
        refs, fine_ps, sizes = [], [], []
    require(not lost or dropped == p[30], "lost count")
    return dict(frame=aux, late=not hit and bool(p[22]), sizes=sizes, maximum=hi[12], refs=refs, fine=fine_ps, last=p[15] if hit else p[14], levels=p[5],
                ticket=p[2], route=stamp["code"], layout=(quarter, hold), reads=hi[3])


def recent_timing(values):
    """Nearest-rank P95 over the last 32 observations, as in the desktop history."""
    if not values:
        return None
    window = sorted(values[-32:])
    n = len(window)
    return dict(count=n, last=values[-1], median=median(window), p95=window[(19*n-1)//20])


def renewals(rows):
    """Count completed handoffs only. A final offer may not be accepted."""
    result = {}
    for side in CYCLES:
        cycles = [row[side+"Cycle"] for row in rows]
        renewed = []
        for i, (old, new) in enumerate(zip(cycles, cycles[1:]), 1):
            if not old["renewalOffered"]:
                continue
            require(new["firstOrdinal"] == old["firstOrdinal"] and
                    new["leaseFirst"] == new["ordinal"] == old["ordinal"]+1 and
                    old["publishedUS"] <= new["leaseBeganUS"] <= new["beganUS"], "renewal boundary")
            renewed.append(dict(afterArm=i, observedToRearmUS=new["armedUS"]-old["observedUS"]))
        result[side] = renewed
    return result


def audit(doc):
    identity(doc["source"], doc["listener"])
    rows = doc["arms"]
    diag = doc["diagnostic"]
    trig = doc["input"] == "TRIG"
    band = doc["bandMHz"]
    require(type(diag) is bool and type(doc["rising"]) is bool and
            doc["samplePhaseVerified"] is False and doc["reference"] == "PXI_Clk10" and
            doc["route"] == "PXI_Trig0" and doc["input"] in ("CH 0", "CH 1", "TRIG") and
            not (trig and diag) and uint(band) and band in (20, 175, 300) and
            uint(doc["points"]) and doc["points"] in (4096, 16384, 65536) and
            uint(doc["segments"]) and doc["segments"] in (1, 2) and
            type(doc["programmedMV"]) in (int, float) and
            isinstance(rows, list) and 0 < len(rows) <= (64 if diag else 1000), "session")
    flags = (20, 175, 300).index(band) << 14
    permitted = [0x53ac0000 | flags | int(trig) | (n << 2) for n in range(1 if diag else 3)]
    sequence = reads = partial = cancelled = 0
    leads, errors, tails, gaps, idle = [], [], [], [], []
    listener_idle, response = [], []
    setup_overlap, ready_to_arm, read_overlap = [], [], []
    progress, counts, releases = [], [], []
    detailed = "sourceDMA" in rows[0]
    first_meta = rows[0].get("sourceDMA", {})
    passive = "passiveGate" in first_meta
    gated = passive or bool(detailed and first_meta["releasedUS"])
    require(not gated or (diag and not passive) or
            (passive and not diag and doc["points"] in (16384, 65536)), "paired readout mode")
    requested = doc.get("requestedMV", doc["programmedMV"])
    _key(int(doc["input"] == "CH 1"), doc["rising"], requested/(10 if trig else 1))
    bias = 0.
    tables = "sourceTableMV" in rows[0]
    if "correction" in doc:
        trim = doc["correction"]
        version = int(rows[0]["sourceHeader"][0], 16) >> 32
        require(type(trim) is dict and not diag and not trig and abs(requested) <= 40 and
                "requestedMV" in doc and tables and _calibration_band(trim) == band and
                _source(trim, version) == (int(doc["input"] == "CH 1"), doc["rising"]), "comparator source")
        shift, bias = _profile(trim, requested, version)
        require(doc["programmedMV"] == requested+2.5*shift, "comparator command")
    else:
        require(requested == doc["programmedMV"], "missing correction")
    first = None
    movements, changes = [], []
    clipped = lost_tx = lost_rx = 0
    prior = [None, None]
    last = None
    for i, row in enumerate(rows):
        a, b = row["a"], row["b"]
        lost, peer = (row.get(side+"Discarded", 0) for side in CYCLES)
        require(uint(lost) and uint(peer) and peer <= lost <= doc["segments"] and
                (not lost or not (diag or row["hit"] or row["partial"])), "unpaired STOP")
        lost_tx += lost
        lost_rx += peer
        require(all(uint(v) for m in (a, b) for v in m.values()) and
                all(type(row[k]) is bool for k in ("hit", "cancelled", "partial")) and
                (not row["cancelled"] or i+1 == len(rows)), "arm")
        require(a["code"] in permitted and b["code"] == 0x53ca0000 | flags and
                a["peerOrdinal"] == b["ordinal"] and a["peerReadyUS"] == b["readyUS"] and
                (a["readyUS"], a["counter"], a["idleChecks"]) == (0, 0, 2) and
                a["enableRead"] in (0, 0x2322) and 64 <= b["counter"] < LIMIT and not b["counter"] % 8 and
                all(not b[k] for k in ("peerOrdinal", "peerReadyUS", "enabledUS", "releasedUS",
                                       "enableRead", "idleChecks")), "bus ownership")
        tx, rx = [local(doc, row, side, prior[j], rows[0]["ab"[j]]["ordinal"]) for j, side in enumerate(CYCLES)]
        solo = lost and bool(tx["refs"])
        require(tx["layout"] == rx["layout"] and (solo or len(tx["refs"]) == len(rx["refs"])) and
                (not lost or tx["late"] or rx["late"] or lost > peer), "pair geometry")
        require(row["sourceHeader"][0] == row["listenerHeader"][0] == rows[0]["sourceHeader"][0],
                "mixed Live protocols")
        x, y = row["sourceCycle"], row["listenerCycle"]
        require(all((key+"DMA" in row) == detailed for key in CYCLES) and
                ("dmaProgressOverlapUS" in row) == (detailed and row["hit"]), "paired DMA metadata")
        if detailed:
            for side in CYCLES:
                meta = row[side+"DMA"]
                require(meta.get("passiveGate") is True if passive else "passiveGate" not in meta,
                        "paired readout mode changed")
            spans = [transfer(row[side+"DMA"], row[side+"Cycle"]["ordinal"], row[side+"Cycle"],
                              channel["sizes"], channel["maximum"], gated)
                     for side, channel in zip(CYCLES, (tx, rx))]
            if row["hit"]:
                if gated:
                    left, right = (row[side+"DMA"]["releasedUS"] for side in CYCLES)
                    require(min(left, right) >= max(x["capturedUS"], y["capturedUS"]), "early gate")
                    releases.append(abs(left-right))
                overlap = sum(max(0, min(j, l)-max(i, k))
                              for i, j in spans[0] for k, l in spans[1])
                require(uint(row["dmaProgressOverlapUS"]) and row["dmaProgressOverlapUS"] == overlap,
                        "DMA overlap")
                progress.append(overlap)
                counts.extend(map(len, spans))
        lead = a["enabledUS"]-b["readyUS"]
        require(y["armedUS"] <= b["readyUS"] <= y["observedUS"] and
                x["beganUS"] <= a["enabledUS"] <= x["armedUS"] and
                0 <= lead == row["listenerLeadUS"] <= x["armedUS"]-b["readyUS"] < 250000 and
                (x["armedUS"] <= y["observedUS"] or row["cancelled"]) and
                x["observedUS"] <= a["releasedUS"] <= x["capturedUS"] and
                a["releasedUS"] < b["readyUS"]+4000000, "listener handoff")
        require(row["hit"] or solo or y["publishedUS"] <= x["observedUS"], "source released while listener armed")
        if solo:
            if not rx["late"]:
                ticks = tx["refs"][-1] - (int(row["sourceHeader"][16], 16) & MASK)
                require(x["armedUS"] + ticks*4//625 >= y["observedUS"] and
                        x["observedUS"] >= y["observedUS"], "earlier unpaired trigger")
            if passive:
                require(row["sourceDMA"]["releasedUS"] >= y["publishedUS"], "TX before RX closure")
            last = None
        if i:
            previous = rows[i-1]
            released = max(previous[k+"Cycle"]["publishedUS"] for k in CYCLES)
            require(min(x["beganUS"], y["beganUS"]) >= released, "new setup before previous pair")
            setup_overlap.append(max(0, min(b["readyUS"], a["enabledUS"])-max(x["beganUS"], y["beganUS"])))
            ready_to_arm.append(x["armedUS"]-b["readyUS"])
        else:
            require(x["beganUS"] >= b["readyUS"], "first arm must wait for receiver")
        if row["hit"]:
            # This is overlap of complete acquisition windows, including
            # validation. It is not an observation of individual PCIe TLPs.
            read_overlap.append(max(0, min(x["readUS"], y["readUS"])-max(x["capturedUS"], y["capturedUS"])))
        trip = row["sourceTripMV"]
        table = row.get("sourceTableMV", trip)
        require(("sourceTableMV" in row) == tables and type(trip) in (float, int) and
                type(table) in (float, int) and math.isfinite(trip) and math.isfinite(table) and
                abs(table-doc["programmedMV"]) <= (20 if trig else 2) and near(trip, table+bias) and
                table == rows[0].get("sourceTableMV", rows[0]["sourceTripMV"]), "comparator estimate")
        if "correction" in doc:
            require(a["code"] == 0x53ac0000 | flags, "filtered comparator calibration")
        delta = []
        require(len(tx["fine"]) == len(tx["refs"]) and (solo or len(tx["refs"]) == len(rx["refs"])), "event geometry")
        for segment, pair in enumerate(zip(tx["refs"], rx["refs"])):
            ticks = pair[1]-pair[0]
            phase = tx["fine"][segment]
            if first is None:
                first = ticks, phase
            dt = ticks-first[0]
            movements.append(dt)
            clipped += int(phase is None)
            if abs(dt) <= 1 and phase is not None and first[1] is not None:
                changes.append(6400*dt-(phase-first[1]))
            if last is not None:
                left, right = (now-old for now, old in zip(pair, last))
                require(left > 0 and right > 0 and abs(right-left) <= 1, "relative REF drift")
                delta.append(right-left)
            last = pair
        sequence += int(row["hit"])
        partial += int(row["partial"])
        cancelled += int(row["cancelled"])
        require(uint(row["sequence"]) and row["sequence"] == sequence and
                all(type(k) is int for k in row["tickErrors"]) and row["tickErrors"] == delta, "pair count")
        leads.append(lead)
        errors.extend(delta)
        reads += tx["reads"] + rx["reads"]
        if row["hit"]:
            tails.append(max(x["publishedUS"], y["publishedUS"])-x["observedUS"])
        if i:
            delay = x["armedUS"]-previous["sourceCycle"]["observedUS"]
            if previous["hit"]:
                gaps.append(delay)
            elif not previous["partial"] and not previous["cancelled"] and not previous.get("sourceDiscarded"):
                idle.append(delay)
                listener_idle.append(x["armedUS"]-previous["listenerCycle"]["observedUS"])
                response.append(previous["sourceCycle"]["observedUS"]-previous["listenerCycle"]["publishedUS"])
        prior = tx, rx

    def stats(values):
        return dict(min=min(values), median=median(values), max=max(values)) if values else None

    return dict(sourcePort=doc["source"]["port"], listenerPort=doc["listener"]["port"],
                input=doc["input"], edge="rising" if doc["rising"] else "falling",
                requestedMV=requested, programmedMV=doc["programmedMV"], estimatedTripMV=rows[0]["sourceTripMV"],
                bandMHz=band, testStep=diag, renewals=renewals(rows),
                points=doc["points"], segments=doc["segments"], pretriggerPercent=25*tx["layout"][0],
                holdoffUS=tx["layout"][1], arms=len(rows), completedPairs=sequence, partialPairs=partial,
                cancellations=cancelled, recordsPerModule=sequence*doc["segments"],
                sourceDiscarded=lost_tx, listenerDiscarded=lost_rx,
                physicalWindowReads=reads, intervals=len(errors),
                intervalErrorTicks=stats(errors), listenerLeadUS=stats(leads),
                nonzeroIntervals=sum(error != 0 for error in errors), ticksSinceFirst=stats(movements),
                relativeToFirstPS=stats(changes), outsideTimingWindow=sum(abs(dt)>1 for dt in movements),
                sourceClippedCodes=clipped, relativeMeasurements=len(changes),
                firstFineInRange=first[1] is not None if first else None,
                observedToBothPublishedUS=stats(tails), observedToNextSourceArmUS=stats(gaps),
                emptyToNextSourceArmUS=stats(idle), listenerExpiryToArmUS=stats(listener_idle),
                listenerPublishedToSourceStopUS=stats(response),
                recentTiming=dict(observedToBothPublishedUS=recent_timing(tails),
                                  observedToNextSourceArmUS=recent_timing(gaps),
                                  emptyToNextSourceArmUS=recent_timing(idle),
                                  listenerExpiryToArmUS=recent_timing(listener_idle),
                                  listenerPublishedToSourceStopUS=recent_timing(response)),
                concurrentPreparations=sum(v>0 for v in setup_overlap), preparationOverlapUS=stats(setup_overlap),
                listenerReadyToArmUS=stats(ready_to_arm), readoutOverlapUS=stats(read_overlap),
                dmaTrace=detailed, gatedReadout=gated, readReleaseDifferenceUS=stats(releases),
                progressWindows=sum(counts) if detailed else None, progressOverlapUS=stats(progress),
                concurrentDMAPairs=sum(x > 0 for x in progress) if detailed else None,
                samplePhaseMeasured=False)


def audit_after_calibration(doc, calibration):
    """Compare the *next* paired run with independent source DAC witnesses.

    This verifies a continuous source history only. The listener may have
    a different ordinal and does not use the source's analog comparator.
    Interpolated targets have no direct witnesses and cannot pass this test.
    """
    stats = audit(doc)
    require(not doc["diagnostic"] and "correction" in doc, "expected corrected Normal")
    binding(doc["source"])
    binding(calibration["module"])
    same(doc["source"], calibration["module"], "calibration binding")
    same(doc["correction"], calibration["correction"], "calibration parameters")
    last = calibration["receipts"][-1]
    prev, low, high = _header(last)
    first = doc["arms"][0]
    active = [int(v, 16) for v in first["sourceHeader"]]
    require(not (active[2] & 0xc00), "DAC witnesses require automatic hysteresis")
    require(active[0] == prev[0] and active[5] >> 32 == high[5] and
            active[6] & 0xffffffff == low[6], "source protocol, centers or TDC changed")
    require(type(last["ordinal"]) is int and type(last["reference"]) is int and
            first["a"]["ordinal"] == last["ordinal"]+1 and
            active[14] == last["reference"] == prev[15], "calibration handoff")
    _baseline(active, last)
    evidence = alignment(calibration)
    count = evidence["validationCount"]
    single = "exactMV" in evidence
    targets = (evidence["exactMV"],)*count if single else tuple(2.5*t for t in SCAN)
    require(len(targets) == count and stats["requestedMV"] in targets, "unmeasured target")
    witnesses = [r for mv, r in zip(targets, calibration["receipts"][-count:])
                 if mv == stats["requestedMV"]]
    require(len(witnesses) == (9 if single else 3), "incomplete level verification")
    dac = active[5] & 0xffffffff
    for r in witnesses:
        require(_header(r)[1][5] == dac and near(r["activeMV"], first["sourceTableMV"]),
                "source trip or rearm DAC differs from validation")
    # audit() has already checked each subsequent header's DAC pair,
    # source table voltage, comparator, route and ordinal continuity.
    stats["calibrationHandoff"] = dict(singleLevel=single, frames=len(calibration["receipts"]),
                                       independentChecks=len(witnesses), matchingArms=stats["arms"],
                                       maximumMedianErrorMV=evidence["maximumMedianErrorMV"])
    return stats


class Handoffs:
    """Audit STOP -> ARM across CLI calls and role changes, once per card."""

    def __init__(self):
        self.cards = {}
        self.links = self.between = 0

    def _follow(self, device, ordinal, proof):
        port = device["port"]
        ids = (device["registryID"], device["serviceID"])
        require(uint(port, 256) and all(uint(k) and k for k in ids), "binding")
        p = [int(word, 16) for word in proof]
        # local() or the passive verifier already validated the whole row.
        # A solo source read advances its journal even though it is not
        # delivered as a matched pair. An uncredited late STOP does not.
        hit = bool(p[3] & 0xffffffff)
        frame = dict(proof=proof, triggered=hit, partial=len(p) == 40 and not hit and p[30] == 1)
        shape = (ids, p[0], p[5] >> 32)
        if port in self.cards:
            identity, last, prior, ref = self.cards[port]
            require(shape == identity and ordinal == last+1 and ref == p[14],
                    f"P{port} binding, ordinal or previous REF changed")
            _baseline(p, prior)
            self.links += 1
        self.cards[port] = shape, ordinal, frame, p[15] if hit else p[14]

    def accept(self, doc):
        ports = [doc[side]["port"] for side in CYCLES] if "arms" in doc else [doc["module"]["port"]]
        self.between += sum(port in self.cards for port in ports)
        if "arms" in doc:
            stats = audit(doc)
            for row in doc["arms"]:
                for side in CYCLES:
                    self._follow(doc[side], row[side+"Cycle"]["ordinal"], row[side+"Header"])
        else:
            stats = (events if doc["hits"] else quiet)(doc)
            for row in doc["receipts"]:
                self._follow(doc["module"], row["ordinal"], row["proof"])
        return stats


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--session", action="store_true",
                      help="cross-check consecutive live-bus and passive live-ref calls per card, in order")
    mode.add_argument("--after-calibration", type=Path, metavar="CALIBRATION",
                        help="verify the source's immediately preceding live-ref-calibrate-disconnected "
                             "report against one paired run (use - for a calibration on stdin)")
    parser.add_argument("receipts", type=Path, nargs="+")
    args = parser.parse_args()
    if args.after_calibration and len(args.receipts) != 1:
        parser.error("supply exactly one paired run after calibration")
    result = []
    chain = Handoffs() if args.session else None
    for path in args.receipts:
        try:
            doc = json.loads(path.read_bytes(), object_pairs_hook=unique)
            if args.after_calibration:
                source = args.after_calibration
                cal = _read(None if source == Path("-") else source, "calibration")
                result.append(audit_after_calibration(doc, cal))
            else:
                result.append(chain.accept(doc) if chain else audit(doc))
        except (KeyError, ValueError, TypeError, IndexError, ArithmeticError, OSError) as e:
            sys.exit(f"{path.name} rejected: {e}")
    if chain:
        if not chain.between:
            parser.error("provide consecutive calls on the same device")
        result = dict(handoffs=chain.links, betweenCalls=chain.between, ports=sorted(chain.cards), calls=result)
    print(json.dumps(result, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
