#!/usr/bin/env python3
"""Cross-codec paired Live evidence. No hardware, user data or saved waveforms."""

from copy import deepcopy
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from verify_live_bus import Handoffs, audit, audit_after_calibration, recent_timing, require


def pair(lo, hi):
    return hi << 32 | lo


def arm(i, n, slots=1, hit=True, stop=False, shift=0):
    row = dict(hit=hit, partial=False, cancelled=stop, sequence=i if hit else 0,
               tickErrors=[0]*(slots-(i == 1)) if hit else [], sourceTripMV=40, listenerLeadUS=900)
    t = 5000000*i
    row["a"] = dict(code=0x53ac0000, ordinal=i, peerOrdinal=i+35, peerReadyUS=t+2100,
                    readyUS=0, counter=0, enabledUS=t+3000, idleChecks=2, enableRead=0x2322, releasedUS=0)
    row["b"] = dict(code=0x53ca0000, ordinal=i+35, peerOrdinal=0, peerReadyUS=0, readyUS=t+2100,
                    counter=512, enabledUS=0, idleChecks=0, enableRead=0, releasedUS=0)
    for side, rx in (("source", False), ("listener", True)):
        offset = 35*rx
        route = row["ab"[int(rx)]]
        a = t+(2000 if rx else 4000)
        end = t+(25000 if hit or stop else 3702000)
        if not hit and not rx:
            end += 5000
        if not rx:
            row["a"]["releasedUS"] = end+100
        begin = t + (2200 if i==1 and not rx else 0)
        cycle = dict(ordinal=i+offset, firstOrdinal=offset+1, leaseFirst=offset+1,
                     beganUS=begin, leaseBeganUS=begin if i==1 else (5000000 if rx else 5002200), renewalOffered=False, diagnosticBiasUS=0,
                     readyDelayUS=16, armedUS=a, observedUS=end, capturedUS=end+1000,
                     readUS=end+1200, publishedUS=end+1400)
        row[side+"Cycle"] = cycle
        h = [0]*(40 if slots == 2 else 32)
        h[0] = 0xf52454631
        h[1] = 888+rx
        h[2] = ((0x59 if slots == 1 else 0x5a) << 56) | ((160+n//4096) << 48) | ((i+offset) << 16) | (512 if rx else 579)
        h[4] = pair(end-a+25, end-begin)
        h[5] = pair(0 if rx else pair_dac(), 0x81007f00)
        h[6] = pair(70+180*65536, 0x7fff if hit else 0x7d7f)
        h[7] = pair(10 if hit else 5, 1)
        h[8] = pair(0xc03, 0x420 if hit else 0x20)
        h[9] = pair(2, 0x3c077 if rx else 0x46)
        h[10] = pair(0x3c076, 0x10df)
        h[12] = pair(4, 111 if hit else 0)
        h[23] = pair(1, 4 if hit else 3)
        h[25] = pair(0, 2 if slots == 2 and i > 1 else 0)
        h[26] = pair(0x10df, 0x10df if rx else 0x11df)
        h[28] = pair(25, route["code"])
        if hit:
            h[3] = pair(n//2, 2*slots)
            h[11] = (32 if rx else 40)*slots
            h[30], h[31] = slots, 800
            length = 30976 if n == 4096 else 4*n+256
            trail = (2*length-2*n)//64+9
            epoch = i*10000000+970000*rx
            if i > 1:
                h[14] = epoch-10000000+(slots-1)*800000+300000
            for j in range(slots):
                start = epoch+j*800000+(shift if rx and i == 2 else 0)
                ref = start+300000
                stop_value = (4 << 61) | (300000+trail)
                fine = (5 << 61) | (ref << 12) | 93
                k = 32 if j else 16
                h[k:k+5] = [(2 << 61) | start, (3 << 61) | ref, (7 << 61) | ref] + (
                    [stop_value, 0] if rx else [fine, stop_value])
                row[side+("First" if j+1 < slots else "REF")] = ref
                h[15] = ref
            if slots == 2:
                h[37] = pair(2, 2)
        else:
            h[13] = h[29] = 512
            h[21] = 1 if stop else (0 if rx else 2)
        row[side+"Header"] = [hex(x) for x in h]
    return row


def pair_dac():
    return 2050 | (2150 << 16)


def session(n=4096, slots=1, hit=True, stop=False, shift=0):
    def board(k):
        return dict(bdf=f"{7+k}:0:0", controller=8, switchID=7, port=4+k, registryID=888+k, serviceID=912+k)
    return dict(source=board(0), listener=board(1), diagnostic=False, input="CH 1", rising=False, programmedMV=40,
                samplePhaseVerified=False, reference="PXI_Clk10", route="PXI_Trig0", points=n, bandMHz=20,
                segments=slots, arms=[arm(i, n, slots, hit, stop, shift) for i in range(1, 2 if stop else 3)])


def reject(d):
    try:
        audit(d)
    except (KeyError, TypeError, ValueError, ArithmeticError, IndexError):
        return
    raise AssertionError("accepted a damaged pair")


def traced(d):
    n, slots = d["points"], d["segments"]
    for r in d["arms"]:
        for side in ("source", "listener"):
            c = r[side+"Cycle"]
            windows = []
            if r["hit"]:
                for i in range(2*slots):
                    width = 16640 if i % 2 == 0 else 30976 if n == 4096 else n*4+256
                    t = c["capturedUS"] + 48*i + (1 if side == "source" else 4)
                    windows.append(dict(index=i, bytes=width, issuedUS=t, firstBytes=256,
                                        firstUS=t+7, lastUS=t+27, doneUS=t+36, lastBytes=768, masterUS=111))
            r[side+"DMA"] = dict(ordinal=c["ordinal"], releasedUS=0, windows=windows)
        if r["hit"]:
            r["dmaProgressOverlapUS"] = slots*2*17
    return d


def check_trace(doc):
    d = traced(deepcopy(doc))
    pairs = len(d["arms"]) if d["arms"][0]["hit"] else 0
    result = audit(d)
    require(result["concurrentDMAPairs"] == pairs and
            result["progressWindows"] == result["physicalWindowReads"], "observed intervals")
    cases = 0
    if pairs:
        changed = deepcopy(d)
        for w in changed["arms"][0]["sourceDMA"]["windows"]:
            w["firstBytes"] = w["lastBytes"] = w["firstUS"] = w["lastUS"] = 0
        changed["arms"][0]["dmaProgressOverlapUS"] = 0
        require(audit(changed)["concurrentDMAPairs"] == pairs-1, "no progress observed")
        for side in ("sourceDMA", "listenerDMA"):
            for index, window in enumerate(d["arms"][0][side]["windows"]):
                for k in window:
                    bad = deepcopy(d)
                    bad["arms"][0][side]["windows"][index][k] = -1
                    reject(bad)
                    cases += 1
                for k, v in (("index", 8), ("firstBytes", 900), ("bytes", 512),
                             ("firstUS", window["doneUS"]), ("lastUS", window["issuedUS"]),
                             ("lastBytes", window["bytes"]), ("masterUS", 112)):
                    bad = deepcopy(d)
                    bad["arms"][0][side]["windows"][index][k] = v
                    reject(bad)
                    cases += 1
        for k, v in (("ordinal", 0), ("releasedUS", 1), ("windows", [])):
            bad = deepcopy(d)
            bad["arms"][0]["sourceDMA"][k] = v
            reject(bad)
            cases += 1
        bad = deepcopy(d)
        bad["arms"][0]["dmaProgressOverlapUS"] += 1
        reject(bad)
        cases += 1
    for side in ("sourceDMA", "listenerDMA"):
        bad = deepcopy(d)
        del bad["arms"][-1][side]
        reject(bad)
        cases += 1
    return cases


def passive_checks():
    d = traced(session(16384, 1))
    trim = dict(source=dict(input=1, rising=False), biasMV=-10., deltaSteps=4,
                maximumMedianErrorMV=1., nodeSteps=[4]*5, nodeBiasMV=[-10.]*5)
    d.update(requestedMV=30, correction=trim)
    for row in d["arms"]:
        row.update(sourceTableMV=40, sourceTripMV=30)
        for side in ("source", "listener"):
            row[side+"DMA"].update(passiveGate=True, releasedUS=row[side+"Cycle"]["capturedUS"]+1)
    result = audit(d)
    require(result["gatedReadout"] and result["estimatedTripMV"] == 30 and result["requestedMV"] == 30 and
            result["programmedMV"] == 40, "passive readout with correction")
    for key, bad in (("sourceTripMV", 40), ("sourceTableMV", 30)):
        damaged = deepcopy(d)
        damaged["arms"][1][key] = bad
        reject(damaged)
    for key in ("requestedMV", "correction"):
        damaged = deepcopy(d)
        del damaged[key]
        reject(damaged)
    for key, bad in (("releasedUS", 0), ("passiveGate", False), ("passiveGate", 1)):
        damaged = deepcopy(d)
        damaged["arms"][1]["listenerDMA"][key] = bad
        reject(damaged)
    reject(dict(d, requestedMV=40))
    reject(dict(d, correction=dict(trim, source=dict(input=0, rising=False))))
    reject(dict(d, correction=dict(trim, bandMHz=175)))
    # A single target can change the source DAC, but only at its own level.
    level = deepcopy(d)
    narrow = dict(trim, measurementLeadPS=63200, bandMHz=300, exactStep=8, deltaSteps=8,
                  biasMV=-20., nodeSteps=[8], nodeBiasMV=[-20.])
    level.update(requestedMV=20, correction=narrow, bandMHz=300)
    for row in level["arms"]:
        row.update(sourceTripMV=20)
        for side, k in (("source", "a"), ("listener", "b")):
            row[k]["code"] |= 0x8000
            header = row[side+"Header"]
            header[0] = hex(pair(0x52454631, 16))
            header[28] = hex(pair(25, row[k]["code"]))
    result = audit(level)
    require(result["estimatedTripMV"] == result["requestedMV"] == 20 and
            result["programmedMV"] == 40, "passive readout with exact trim")
    for bad in ({"exactStep": True}, {"exactStep": 8.}, {"exactStep": 16},
                {"nodeSteps": [8]*5, "nodeBiasMV": [-20.]*5}, {"bandMHz": 175},
                {"measurementLeadPS": 63201}, {"source": dict(input=1, rising=True)}):
        reject(dict(level, correction=dict(narrow, **bad)))
    for omit in ("measurementLeadPS", "exactStep"):
        reject(dict(level, correction={k: v for k, v in narrow.items() if k != omit}))
    for points in (4096, 16384, 65536):
        for segments in (1, 2):
            for stop in (False, True):
                quiet = traced(session(points, segments, False, stop))
                for row in quiet["arms"]:
                    for side in ("source", "listener"):
                        row[side+"DMA"]["passiveGate"] = True
                if points == 4096:
                    reject(quiet)
                else:
                    require(audit(quiet)["gatedReadout"], "quiet passive handoff")
                    quiet["arms"][-1]["sourceDMA"]["releasedUS"] = 1
                    reject(quiet)


def check_renewal():
    # At t=65 s the thirteenth expiry offers renewal. The fourteenth
    # arm accepts. An offer at the end of a run is not evidence.
    d = session(16384, 1, False)
    d["arms"] = [arm(i, 16384, 1, False) for i in range(1, 15)]
    for side in ("sourceCycle", "listenerCycle"):
        cycles = [r[side] for r in d["arms"]]
        cycles[12]["renewalOffered"] = True
        cycles[13].update(leaseFirst=cycles[13]["ordinal"], leaseBeganUS=cycles[13]["beganUS"])
    require(audit(d)["renewals"] == dict(source=[dict(afterArm=13, observedToRearmUS=1297000)],
                                           listener=[dict(afterArm=13, observedToRearmUS=1300000)]),
            "completed renewal on both modules")
    for side in ("sourceCycle", "listenerCycle"):
        for key, value in (("leaseFirst", 1), ("leaseBeganUS", 1), ("firstOrdinal", 2)):
            broken = deepcopy(d)
            broken["arms"][-1][side][key] = value
            reject(broken)
    d["arms"].pop()
    require(audit(d)["renewals"] == dict(source=[], listener=[]), "an offer alone is not a renewal")


def calibration_checks():
    # Start from a true raw synthetic fit, including all held-out ADC words.
    # The source continues immediately. Listener ordinals are independent.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from test_live_reference import TestLiveReference
    for exact in (False, True):
        raw = TestLiveReference()._wide_timed_data(exact=exact)
        d = traced(session(16384, 1, False))
        d["source"].update(raw["module"])
        raw["module"] = dict(d["source"])
        last = raw["receipts"][-1]
        d.update(bandMHz=175, correction=deepcopy(raw["correction"]), requestedMV=40, programmedMV=50)
        for i, row in enumerate(d["arms"], 1):
            n = last["ordinal"]+i
            row.update(sourceTableMV=50, sourceTripMV=40)
            row["sourceCycle"].update(firstOrdinal=last["ordinal"]+1, leaseFirst=last["ordinal"]+1, ordinal=n)
            row["a"]["ordinal"] = n
            row["sourceDMA"]["ordinal"] = n
            for side, k in (("source", "a"), ("listener", "b")):
                row[side+"DMA"]["passiveGate"] = True
                row[k]["code"] |= 0x4000
                h = row[side+"Header"]
                h[0] = last["proof"][0]
                h[28] = hex(pair(25, row[k]["code"]))
            h = row["sourceHeader"]
            h[1] = hex(d["source"]["registryID"])
            h[2] = hex(0x59a4000000000000 | n << 16 | 595)
            h[5] = last["proof"][5]
            h[6] = hex(pair(int(last["proof"][6], 16) & 0xffffffff, 0x7d7f))
            h[14] = hex(last["reference"])
        receipt = audit_after_calibration(d, raw)["calibrationHandoff"]
        require(receipt == dict(singleLevel=exact, frames=42 if exact else 60, matchingArms=2,
                                independentChecks=9 if exact else 3, maximumMedianErrorMV=0), "witnesses")
        for bad in ("DAC", "rearm", "TDC", "centers", "binding", "reference", "correction", "manual"):
            damaged = deepcopy(d)
            if bad == "binding":
                damaged["source"]["serviceID"] += 1
            elif bad == "correction":
                damaged["correction"]["maximumMedianErrorMV"] = 1
            else:
                index, bit = {"DAC": (5, 0), "rearm": (5, 16), "centers": (5, 32), "manual": (2, 10),
                              "reference": (14, 1), "TDC": (6, 0)}[bad]
                for row in damaged["arms"]:
                    h = row["sourceHeader"]
                    h[index] = hex(int(h[index], 16) ^ (1 << bit))
            audit(damaged)  # Valid on its own, invalid next to this fit.
            try:
                audit_after_calibration(damaged, raw)
            except ValueError:
                continue
            raise AssertionError(bad)
    print("Full and exact comparator calibration to paired Normal, 16 inconsistent handoffs rejected")


def late_stop_checks():
    for slots in (1, 2):
        for solo in (False, True):
            for send, receive in ((slots, slots-1), (slots-1, slots)):
                d = session(slots=slots, hit=False, stop=True)
                row = d["arms"][0]
                row.update(sourceDiscarded=slots, listenerDiscarded=slots)
                for side, count in (("source", send), ("listener", receive)):
                    if side == "source" and solo:
                        # One independently stopped TX completes its DMA.
                        # It did not provide a matched pair to the user.
                        tx = arm(1, 4096, slots)
                        for k in ("a", "sourceCycle", "sourceHeader", "sourceREF", "sourceFirst"):
                            if k in tx:
                                row[k] = tx[k]
                        row["sourceHeader"][0] = "0x1052454631"
                        continue
                    h = row[side+"Header"]
                    h[0] = "0x1052454631"
                    h[13] = "0x0"
                    h[22] = hex(pair((int(h[4], 16) & 0xffffffff)+5, 0x53544f50 | count))
                    if count == slots:
                        h[29] = "0x0"
                    h[30] = hex(slots)
                result = audit(d)
                require(result["completedPairs"] == result["recordsPerModule"] == 0 and
                        result["sourceDiscarded"] == result["listenerDiscarded"] == slots,
                        "unpaired STOP totals")
                # New CLI call, same two services. The listener always
                # carries its final count and TX alone may advance REF.
                next_doc = session(slots=slots, hit=False, stop=True)
                next_row = next_doc["arms"][0]
                for side, key in (("source", "a"), ("listener", "b")):
                    c = next_row[side+"Cycle"]
                    for k in ("firstOrdinal", "leaseFirst", "ordinal"):
                        c[k] += 1
                    next_row[key]["ordinal"] += 1
                    h = next_row[side+"Header"]
                    h[0] = "0x1052454631"
                    h[2] = hex(int(h[2], 16) + 65536)
                    h[25] = hex(pair(slots, 2 if slots == 2 else 0))
                    if solo and side == "source":
                        h[14] = row["sourceHeader"][15]
                next_row["a"]["peerOrdinal"] += 1
                chain = Handoffs()
                chain.accept(d)
                chain.accept(next_doc)
                require(chain.links == chain.between == 2, "cross-call handoffs")
                for side in ("source", "listener"):
                    bad = deepcopy(next_doc)
                    h = bad["arms"][0][side+"Header"]
                    h[24], h[25] = "0x200", hex(pair(0, 2 if slots == 2 else 0))
                    audit(bad)
                    chain = Handoffs()
                    chain.accept(d)
                    try:
                        chain.accept(bad)
                    except ValueError:
                        pass
                    else:
                        raise AssertionError("accepted stale STOP cursor")
                for k in ("sourceDiscarded", "listenerDiscarded", "hit"):
                    forged = deepcopy(d)
                    forged["arms"][0][k] = True if k == "hit" else 0
                    reject(forged)
                for index in (13, 22, 29, 30):
                    forged = deepcopy(d)
                    forged["arms"][0]["listenerHeader"][index] = "0x1f"
                    reject(forged)
    print("RX-first STOP: 8 one/two-segment races, solo TX reads and 56 damaged pairs rejected")


def main():
    late_stop_checks()
    calibration_checks()
    passive_checks()
    check_renewal()
    require(recent_timing([]) is None and recent_timing([100]*5 + list(range(32, 0, -1))) ==
            dict(count=32, last=1, median=16.5, p95=31), "recent timings window")
    mixed = session()
    mixed["arms"] = [arm(i, 4096, hit=i == 1, stop=i == 4) for i in range(1, 5)]
    for row in mixed["arms"][1:]:
        row["sequence"] = 1
        for side in ("sourceHeader", "listenerHeader"):
            row[side][14] = mixed["arms"][0][side][15]
    samples = audit(mixed)["recentTiming"]
    require(samples["observedToBothPublishedUS"] == dict(count=1, last=1400, median=1400, p95=1400)
            and samples["observedToNextSourceArmUS"]["last"] == 4979000
            and samples["observedToNextSourceArmUS"]["count"] == 1
            and samples["listenerExpiryToArmUS"] == dict(count=2, last=1302000, median=1302000, p95=1302000)
            and samples["listenerPublishedToSourceStopUS"] == dict(count=2, last=3600, median=3600, p95=3600)
            and samples["emptyToNextSourceArmUS"] == dict(count=2, last=1297000, median=1297000, p95=1297000),
            "empty polls must preserve the last rearm after a hit")
    cases = 0
    for n in (4096, 16384, 65536):
        for slots in (1, 2):
            for hit, stop in ((True, False), (False, False), (False, True)):
                d = session(n, slots, hit, stop)
                cases += check_trace(d)
                result = audit(d)
                require(result["physicalWindowReads"] == 8*slots*int(hit), "read count")
                for key, val in (("samplePhaseVerified", True), ("reference", "CLK IN"), ("route", "PXI_Trig1"),
                                 ("segments", 3-slots), ("programmedMV", 10), ("input", "CH 0"), ("bandMHz", 175)):
                    reject(dict(d, **{key: val}))
                    cases += 1
                for side in ("source", "listener"):
                    for idx in [0, 1, 2, 3, 7, 8, 10, 11, 15, 16, 17, 18, 23, 26, 28, 30]:
                        bad = deepcopy(d)
                        bad["arms"][-1][side+"Header"][idx] = "0xdeadbeef"
                        reject(bad)
                        cases += 1
                for role, key in (("a", "peerOrdinal"), ("a", "enabledUS"), ("b", "counter"),
                                  ("b", "readyUS"), ("a", "releasedUS"), ("b", "code")):
                    bad = deepcopy(d)
                    bad["arms"][-1][role][key] = 0
                    reject(bad)
                    cases += 1
                if not hit:
                    bad = deepcopy(d)
                    r = bad["arms"][-1]
                    r["listenerCycle"]["publishedUS"] = r["sourceCycle"]["observedUS"]+1
                    reject(bad)
                    cases += 1
    for shift in (-1, 1):
        d = session(shift=shift)
        d["arms"][1]["tickErrors"] = [shift]
        result = audit(d)
        require(result["concurrentPreparations"]==1 and result["preparationOverlapUS"]["median"]==2100, "overlap")
        require(result["intervalErrorTicks"]["max"] == shift and result["nonzeroIntervals"] == 1, "one tick")
        require(result["relativeToFirstPS"]["median"] == shift*3200 and
                result["outsideTimingWindow"] == 0, "signed timing change")
        h = d["arms"][1]["sourceHeader"]
        index = next(i for i in range(16, 21) if int(h[i], 0) >> 61 == 5)
        h[index] = f"0x{int(h[index], 0)+0x100:016x}"
        require(audit(d)["relativeToFirstPS"]["median"] == shift*3200-200, "TDC contribution")
    for event in (0, 1):
        for raw in (0, 69, 70, 180, 181, 255):
            d = session()
            h = d["arms"][event]["sourceHeader"]
            index = next(i for i in range(16, 21) if int(h[i], 0) >> 61 == 5)
            h[index] = hex((int(h[index], 0) & ~255) | raw)
            result = audit(d)
            clipped = raw < 70 or raw > 180
            require(result["sourceClippedCodes"] == int(clipped) and not result["outsideTimingWindow"] and
                    result["firstFineInRange"] == (not clipped or event == 1) and
                    result["relativeMeasurements"] == (event if clipped else 2) and
                    (result["relativeToFirstPS"] is None) == (clipped and event == 0),
                    "invalid fine timing must not produce a relative axis")
    for shift in (-2, 2):
        d = session(shift=shift)
        d["arms"][1]["tickErrors"] = [shift]
        reject(d)
        cases += 1
    print(f"Live bus audit · 3 lengths, 2 segment counts, idle and STOP, {cases} damaged pairs rejected")


if __name__ == "__main__":
    main()
