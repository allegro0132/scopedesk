"""Offline checks for diagnostic and passive Live REF receipts."""

import base64
from copy import deepcopy
import io
import json
from pathlib import Path
from unittest.mock import patch
from itertools import permutations
import struct
import unittest

from tools.verify_live_reference import (_read, _edge_detail, transition, _baseline, _header, _stop_snapshot,
                                         alignment, bench, decode, events, quiet, session)


def receipt():
    def pack(low, high):
        return low | high << 32

    dt, ref = 280000, 1280000
    words = [pack(0x52454631, 3), 111, 0x5361000000010244, pack(2048, 2),
             pack(34000, 282000), pack(1980 | 2020 << 16, 0x80008000),
             pack(80 | 180 << 16, 0x7fff), pack(10, 1), pack(0xc03, 0x428),
             pack(2, 0x46), pack(0x3c076, 0x10df), 40, pack(4, 1100), 0, 0, ref,
             2 << 61 | ref-dt, 3 << 61 | ref, 7 << 61 | ref,
             5 << 61 | (ref-19) << 12 | 80, 4 << 61 | dt+170003, 9000000 // 64 * 64,
             pack(1400, 26500), pack(1, 4), 0, 0, pack(0x10df, 0x11df),
             pack(35, 80), 20, 0, 1, pack(1030, 255100)]
    raw = b"".join(struct.pack("<hhhh", code*64, code*64, 1*64, -1*64)*1024
                   for code in (-35, -25))
    return dict(diagnostic=True, verifiedUnmap=True, hits=1, input=0, rising=True, levelMV=-40,
                module=dict(port=7, registryID=111, serviceID=222),
                receipts=[dict(triggered=True, pointsPerInput=4096, ordinal=1, reads=2,
                               waitUS=34000, elapsedUS=282000, diagnosticStepUS=1400,
                               tdcOffsetPS=0, activeMV=-40, rearmMV=-95, reference=ref,
                               proof=list(map(hex, words)),
                               diagnosticSamples=base64.b64encode(raw).decode(),
                               diagnosticScales=[dict(input=i, columns=[2*i, 2*i+1],
                                                      offsetDAC=32768, mvPerCode=1, zeroMV=0)
                                                 for i in range(2)],
                               signals=[dict(input=0, beforeMV=-35, afterMV=-25, minMV=-35, maxMV=-25),
                                        dict(input=1, beforeMV=0, afterMV=0, minMV=-1, maxMV=1)])])


def passive():
    raw = 40_000_000_000
    words = [0x352454631, 111, 0x5464000000010240, 0, 4_225_000 << 32 | 4_001_000,
             0x8000800008880820, 0x7d7f00b40050, 0x100000005, 0x2800000c03,
             0x460003c076, 0x10df0003c076, 0, 600, raw+64, 100, 0,
             0, 0, 0, 0, 0, 0, 0, 0x300000001, 0, 0, 0x11df000010df,
             0x420000001d, 22, raw, 0, 195100 << 32]
    row = dict(triggered=False, cancelled=False, pointsPerInput=0, ordinal=1, reads=0,
               waitUS=4_001_000, elapsedUS=4_225_000, diagnosticStepUS=0,
               activeMV=39.9, rearmMV=-15.8, signals=[], proof=list(map(hex, words)))
    last = deepcopy(row)
    last.update(ordinal=2, cancelled=True, waitUS=900000, elapsedUS=1125000)
    for index, v in [(2, words[2]+65536), (4, 1125000 << 32 | 900000), (12, 130),
                     (13, 9_000_000_064), (21, 1), (24, raw+64), (29, 9_000_000_000)]:
        last["proof"][index] = hex(v)
    return dict(diagnostic=False, verifiedUnmap=True, hits=0, hold=True, input=0, rising=True,
                levelMV=40, seconds=5.38, module=dict(port=7, registryID=111, serviceID=222),
                receipts=[row, last])


def renewed_session():
    d = passive()
    d.update(batch=True, input=1, rising=False, programmedMV=50, seconds=61.2,
             correction=dict(deltaSteps=4, biasMV=-10, maximumMedianErrorMV=1))
    rows = []
    start = lease = 1000
    for n in range(1, 17):
        r = deepcopy(d["receipts"][int(n == 16)])
        # At 60 s renew in place. No new serial front-end entry.
        if n == 16:
            lease = start
        arm = start+5000+(34800 if n == 1 else 0)
        observed = arm+r["waitUS"]-22
        published = observed+2800
        t = dict(firstOrdinal=1, ordinal=n, leaseFirst=1 if n <= 15 else n,
                 leaseBeganUS=lease, renewalOffered=n == 15, diagnosticBiasUS=0,
                 beganUS=start, armedUS=arm, observedUS=observed, capturedUS=observed+2600,
                 readUS=observed+2600, publishedUS=published, readyDelayUS=1600)
        duration = observed+2000-start
        r.update(ordinal=n, cycle=t, activeMV=50, rearmMV=105, elapsedUS=duration)
        for i, word in [(0, 0x652454631), (2, 0x5964000000000253 | n << 16),
                        (4, duration << 32 | r["waitUS"]), (24, 40_000_000_064 if n > 1 else 0),
                        (27, 31 << 32 | 13 if n == 1 else 0), (31, 34800 << 32 if n == 1 else 0)]:
            r["proof"][i] = hex(word)
        rows.append(r)
        start = published+200
    d["receipts"] = rows
    return d


def armed_step():
    d = receipt()
    d["batch"] = True
    r = d["receipts"][0]
    r.update(elapsedUS=110000, waitUS=71000, diagnosticStepUS=37000,
             cycle=dict(firstOrdinal=1, ordinal=1, leaseFirst=1, leaseBeganUS=500,
                        renewalOffered=False, diagnosticBiasUS=31000, readyDelayUS=2300,
                        beganUS=1000, armedUS=40000, observedUS=110980, capturedUS=113000,
                        readUS=117500, publishedUS=117600))
    # REF about 38 ms from START, after the return-to-center command.
    ref, dt = 7000000, 6000000
    r["reference"] = ref
    for i, word in [(0, 0x652454631), (2, 0x5861000000010244), (4, 110000 << 32 | 71000),
                    (15, ref), (16, 2 << 61 | ref-dt), (17, 3 << 61 | ref), (18, 7 << 61 | ref),
                    (19, 5 << 61 | (ref-19) << 12 | 80), (20, 4 << 61 | dt+170003), (21, 352000000),
                    (22, 26500 << 32 | 37000), (27, 45 << 32 | 19), (31, 94800 << 32 | 1030)]:
        r["proof"][i] = hex(word)
    return d


def paired_step(incomplete=False):
    d = armed_step()
    d.update(segmentsPerArm=2, partialArms=int(incomplete), records=0 if incomplete else 2,
             hits=0 if incomplete else 1, incompleteTest=incomplete, shortPretriggerPercent=50,
             hysteresisPercent=0, programmedMV=-40, hold=False, traverse=False)
    r = d["receipts"][0]
    r.update(preTicks=612, postTicks=849, pretriggerPoints=2048, partial=incomplete, cancelled=False)
    p = [int(v, 16) for v in r["proof"]]+[0]*8
    p[0] = 0xa52454631
    p[2] = (0x5ca1 if incomplete else 0x5ba1) << 48 | 0x10244
    if incomplete:
        r.update(triggered=False, pointsPerInput=0, reads=0, signals=[], waitUS=201000, elapsedUS=241000)
        for key in ("diagnosticSamples", "diagnosticScales", "reference", "tdcOffsetPS"):
            del r[key]
        p[3], p[6], p[7], p[8], p[11], p[12] = 0, 0x7d7f00b40050, 0x100000005, 0x6800000c03, 0, 56
        p[15:21] = [0]*6
        p[23], p[29], p[13], p[31] = 0x300000001, 1000000000, 1000000064, 94800 << 32
    else:
        start, ref = 7000865, 17000865
        r.update(waitUS=133000, elapsedUS=173000, reads=4, firstReference=r["reference"],
                 firstTDCOffsetPS=0, firstDiagnosticSamples=r["diagnosticSamples"],
                 firstSignals=deepcopy(r["signals"]), reference=ref,
                 restartTicks=865, idleTicks=14, spacingNS=(ref-r["reference"])*6.4)
        p[3], p[11], p[15], p[20], p[27], p[30], p[31] = (4 << 32 | 2048), 80, ref, (2 << 61 | start), (
            59 << 32 | 25), 2, (154800 << 32 | 1030)
        p[32:] = [4 << 61 | 6000851, 5 << 61 | (ref-19) << 12 | 80, 7 << 61 | ref, 3 << 61 | ref,
                  4 << 61 | 10000849, 2 << 32 | 2, 322000000, 31000 << 32 | 102000]
    p[4] = r["elapsedUS"] << 32 | r["waitUS"]
    r["proof"] = list(map(hex, p))
    t = r["cycle"]
    t.update(observedUS=t["armedUS"]+r["waitUS"]-20, capturedUS=r["elapsedUS"]+2000,
             readUS=r["elapsedUS"]+7400, publishedUS=r["elapsedUS"]+7500)
    return d


def mixed_session():
    partial = paired_step(True)
    partial["holdoffUS"] = 0
    before = partial["receipts"][0]["proof"]
    before[0], before[14] = "0xe52454631", "0x64"
    size = 491520
    roll = dict(card="A", registryID="0x6f", version=309, round=1, rate=4,
                capacityBytes=1 << 24, retainedBytes=size, acquiredBytes=size,
                firstGroup=0, droppedFromHistory=0, frames=1, laps=0,
                peakOutstanding=1, maximumMasterUS=241, startCursor=64, previousStop=0,
                finalCursor=size+4608, stopCursor=size+4672, backlog=dict(latestBytes=64, peakBytes=64),
                elapsedUS=122880, elapsedHostUS=123880, nominalBytesPerSecond=4000000,
                measuredBytesPerSecond=4000000, sampleIntervalNS=1000, centers=[32768, 32768],
                restored=True)
    after = passive()
    after.update(segmentsPerArm=1, records=0, partialArms=0, incompleteTest=False,
                 hysteresisPercent=0, holdoffUS=0)
    after["receipts"].pop()
    r = after["receipts"][0]
    r.update(ordinal=2, partial=False, pretriggerPoints=8192, preTicks=160000, postTicks=170001)
    p = r["proof"]
    p[0], p[2], p[24] = before[0], "0x5464000000020240", hex(roll["stopCursor"])
    return partial, roll, after


def external_hit(src, slots):
    d = paired_step()
    digital = src >= 2
    d.update(hold=True, seconds=.25, diagnostic=False, holdoffUS=0,
             segmentsPerArm=slots, records=slots, triggerSource=["", "TRIG", "PFI 0", "PFI 1", "PFI 0"][src],
             frontIO=dict(source=src, pin=0, event=0, reject=0, clockOut=False),
             programmedMV=0 if digital else -400, levelMV=0 if digital else -400)
    r = d["receipts"][0]
    r.update(diagnosticStepUS=0, reads=slots*2, elapsedUS=223000)
    for key in ("firstDiagnosticSamples", "diagnosticSamples", "diagnosticScales"):
        del r[key]
    r["cycle"]["diagnosticBiasUS"] = 0
    for key in ("armedUS", "observedUS", "capturedUS", "readUS", "publishedUS"):
        r["cycle"][key] += 50000
    p = [int(x, 16) for x in r["proof"]]
    p[0] = 0xf52454631
    p[2] = (0x5aa1 if slots == 2 else 0x59a1) << 48 | (0x10200 if digital else 0x10244)
    p[3], p[4] = slots*2 << 32 | 2048, 223000 << 32 | r["waitUS"]
    p[21], p[22], p[38], p[39] = 0, 0, 0, 0
    p[28] = (0x51600000 | (0x1002 if src == 4 else src)) << 32 | 20
    p[11], p[30] = (32 if src in (2, 3) else 40)*slots, slots
    if src == 4:
        del r["activeMV"], r["rearmMV"]
        p[5], p[9], p[26] = 0x8000800000000000, 0x46 << 32 | 2, 0x109f000010df
        p[27], p[31] = 16 << 32 | 7, 33800 << 32 | 1030
        p[20], p[32] = p[32], p[20]
    elif digital:
        for key in ("tdcOffsetPS", "firstTDCOffsetPS", "activeMV", "rearmMV"):
            del r[key]
        p[5], p[9], p[26] = 0x8000800000000000, 3 << 32 | 2, 0x10df000010df
        p[27], p[31] = 16 << 32 | 7, 33800 << 32 | 1030
        p[19], p[20], p[32], p[33], p[35], p[36] = p[32], 0, p[20], p[35], p[36], 0
    else:
        r.update(activeMV=-400, rearmMV=-950)
        p[27], p[31] = 40 << 32 | 17, 75450 << 32 | 1030
        p[20], p[32] = p[32], p[20]
    if slots == 1:
        p = p[:32]
        r["reference"] = p[15] = r.pop("firstReference")
        for key in ("firstSignals", "idleTicks", "spacingNS", "restartTicks", "firstTDCOffsetPS"):
            r.pop(key, None)
    r["proof"] = list(map(hex, p))
    return d


def wide_hit(band, mask):
    d = external_hit(1, 1)
    d["frontIO"].update(source=0, bandMHz=band)
    d.update(triggerSource="CH 0", levelMV=-30, programmedMV=-40,
             correction=dict(deltaSteps=-4, biasMV=10, maximumMedianErrorMV=0,
                             source=dict(input=0, rising=True), nodeSteps=[-4]*5,
                             nodeBiasMV=[10]*5, bandMHz=band))
    r = d["receipts"][0]
    r.update(activeMV=-40, rearmMV=-95)
    p = r["proof"]
    p[27], p[31] = hex(31 << 32 | 13), hex(34800 << 32 | 1030)
    p[28] = hex((0x51600000 | mask) << 32 | 20)
    return d


class TestLiveReference(unittest.TestCase):
    def test_corrected_live_band(self):
        for band, mask in ((175, 0x4000), (300, 0x8000)):
            d = wide_hit(band, mask)
            self.assertEqual(events(d)["estimatedTripMV"], -30)
            for stale in (20, None, str(band), float(band), 475-band):
                d["correction"]["bandMHz"] = stale
                self.assertRaises(ValueError, events, d)
            del d["correction"]["bandMHz"]
            self.assertRaises(ValueError, events, d)
            del d["frontIO"]
            d["receipts"][0]["proof"][28] = hex(20)
            self.assertEqual(events(d)["estimatedTripMV"], -30)
            d["correction"]["bandMHz"] = band
            self.assertRaises(ValueError, events, d)


    def test_external_live_events(self):
        for src in (1, 2, 3, 4):
            for slots in (1, 2):
                d = external_hit(src, slots)
                r = events(d)
                self.assertEqual(r["physicalReads"], 2*slots)
                self.assertEqual(r["timestampBytes"], (40 if src in (1, 4) else 32)*slots)
                self.assertRaises(ValueError, quiet, d)
                for n in [3, 7, 11, 15, 16, 17, 18, 20, 21, 26, 28, 30] + ([37, 38] if slots == 2 else []):
                    bad = deepcopy(d)
                    p = bad["receipts"][0]["proof"]
                    p[n] = hex(int(p[n], 16) ^ (1 << (32 if n == 28 else 62 if n in (16, 17, 18, 20) else 0)))
                    self.assertRaises(ValueError, events, bad)
                if src in (2, 3):
                    d["receipts"][0]["tdcOffsetPS"] = 0
                    self.assertRaises(ValueError, events, d)

    def test_holdoff_state(self):
        # State 13 belongs to a pair with a holdoff, on a hit or an expiry.
        for src in (1, 2, 3, 4):
            for slots in (1, 2):
                for hold in (False, True):
                    d = external_hit(src, slots)
                    p = d["receipts"][0]["proof"]
                    if hold:
                        d["holdoffUS"] = 2500
                        p[2] = hex(int(p[2], 16) + (6 << 56))
                    for state, good in ((0, True), (1 << 13, slots == 2), (1 << 12, False), (1 << 14, False)):
                        q = deepcopy(d)
                        w = q["receipts"][0]["proof"]
                        w[8] = hex(int(w[8], 16) | state << 32)
                        w[12] = hex(int(w[12], 16) + 2)
                        if hold and slots == 1:
                            self.assertRaisesRegex(ValueError, "holdoff", events, q)
                        elif good and (hold or not state):
                            self.assertEqual(events(q)["segmentsPerArm"], slots)
                        else:
                            self.assertRaisesRegex(ValueError, "live event state", events, q)

    def test_pfi_fine_and_extended_outputs(self):
        for src in (1, 2, 3, 4):
            for pin in (0, 1):
                for event in (8, 9, 10, 11):
                    d = external_hit(src, 1)
                    d["frontIO"].update(pin=pin, event=event)
                    p = d["receipts"][0]["proof"]
                    p[28] = hex(int(p[28], 16) | ((0x2000 | (pin << 4) | ((event-8) << 5)) << 32))
                    if (event == 11 or (event == 10 and src in (2, 3)) or
                            (src in (2, 4) and pin == 0) or (src == 3 and pin == 1)):
                        self.assertRaises(ValueError, events, d)
                    else:
                        self.assertEqual(events(d)["physicalReads"], 2)
                        d["frontIO"]["event"] -= 8
                        self.assertRaises(ValueError, events, d)
        d = external_hit(4, 1)
        del d["receipts"][0]["tdcOffsetPS"]
        self.assertRaises(ValueError, events, d)
        d = external_hit(4, 1)
        d["frontIO"]["source"] = 2
        self.assertRaises(ValueError, events, d)

    def test_prepared_input_band(self):
        for source in (1, 2, 3, 4):
            for band, mask in ((175, 0x4000), (300, 0x8000)):
                d = external_hit(source, 1)
                d["frontIO"]["bandMHz"] = band
                self.assertRaises(ValueError, events, d)
                p = d["receipts"][0]["proof"]
                p[28] = hex(int(p[28], 16) | (mask << 32))
                self.assertEqual(events(d)["physicalReads"], 2)
                for wrong in (500, 20, None, str(band), float(band), 475-band):
                    d["frontIO"]["bandMHz"] = wrong
                    self.assertRaises(ValueError, events, d)
                del d["frontIO"]["bandMHz"]
                self.assertRaises(ValueError, events, d)

    def test_session_with_intervening_rolling_stop(self):
        before, roll, after = mixed_session()
        result = session(iter([before, roll, after]))
        self.assertEqual(result, dict(port=7, firstOrdinal=1, lastOrdinal=2, refCalls=2,
                                     rollingTransitions=1, arms=2, deliveredFrames=0, twoEdgeArms=0,
                                     partialArms=1, emptyArms=1, discardedAtStop=0, waveformDMAs=0, alignmentArms=0,
                                     otherSingleArms=0, matchedCalibrationArms=0, matchedAutomaticRearmArms=0))
        for docs in ([], [before], [roll, after], [before, roll], [before, roll, roll, after],
                     [before, after], [before, before], [after, before]):
            with self.assertRaises(ValueError):
                session(docs)
        for key, value in (("registryID", "0x70"), ("centers", [32769, 32768]), ("restored", False),
                           ("retainedBytes", 0), ("stopCursor", roll["stopCursor"]+64)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                session([before, dict(roll, **{key: value}), after])
        for i, changed in ((0, "0xd52454631"), (5, "0x8001800008880820"), (14, "0x65"),
                           (24, "0x0"), (25, "0x200000000")):
            bad = deepcopy(after)
            bad["receipts"][0]["proof"][i] = changed
            quiet(bad)  # locally consistent, incompatible with the previous run
            with self.subTest(i=i), self.assertRaises(ValueError):
                session([before, roll, bad])
        for key, value in (("port", 8), ("serviceID", 223), ("serviceID", 222.0)):
            bad = dict(after, module=dict(after["module"], **{key: value}))
            with self.assertRaisesRegex(ValueError, "binding"):
                session([before, roll, bad])
        for port in (0, 255, -1, 4, 256, False):
            identity = dict(before["module"], port=port)
            docs = [dict(before, module=identity), roll, dict(after, module=identity)]
            if type(port) is int and port in (0, 255):
                self.assertEqual(session(docs)["port"], port)
            else:
                with self.assertRaisesRegex(ValueError, "binding"):
                    session(docs)
        bad = deepcopy(after)
        r = bad["receipts"][0]
        r["ordinal"], r["proof"][2] = 3, "0x5464000000030240"
        quiet(bad)
        with self.assertRaisesRegex(ValueError, "sequence"):
            session([before, roll, bad])

    def test_long_rolling_handoff_requires_matching_stop(self):
        before, roll, after = mixed_session()
        total = 121395740672
        retained = 1 << 27
        elapsed = 606978704
        roll.update(rate=200, capacityBytes=retained, retainedBytes=retained, acquiredBytes=total,
                    firstGroup=(total-retained)//8, droppedFromHistory=total-retained,
                    frames=16732, laps=452, finalCursor=121400783872, stopCursor=121400799552,
                    elapsedUS=elapsed, elapsedHostUS=elapsed+1000, nominalBytesPerSecond=200000000,
                    measuredBytesPerSecond=total*1e6/elapsed, sampleIntervalNS=20)
        p = after["receipts"][0]["proof"]
        p[24] = hex(roll["stopCursor"])
        self.assertEqual(session([before, roll, after])["rollingTransitions"], 1)
        with self.assertRaises(ValueError):
            quiet(after)
        for index, delta in [(24, 64), (25, 1), (25, 2 << 32)]:
            bad = deepcopy(after)
            bad["receipts"][0]["proof"][index] = hex(int(p[index], 16) + delta)
            with self.assertRaisesRegex(ValueError, "rolling STOP handoff"):
                session([before, roll, bad])

    def test_session_pair_handoff(self):
        before, _, after = mixed_session()
        p = after["receipts"][0]["proof"]
        p[24], p[25] = before["receipts"][0]["proof"][13], "0x600000000"
        self.assertEqual(session([before, after])["partialArms"], 1)
        p[24] = hex(int(p[24], 16)+64)
        with self.assertRaisesRegex(ValueError, "handoff"):
            session([before, after])
        hit = paired_step()
        hit["holdoffUS"] = 0
        hit["receipts"][0]["proof"][0] = "0xe52454631"
        p[14], p[24], p[25] = hex(hit["receipts"][0]["reference"]), "0x0", "0x200000002"
        result = session([hit, after])
        self.assertEqual((result["twoEdgeArms"], result["deliveredFrames"], result["waveformDMAs"]), (1, 2, 4))
        p[14] = hex(hit["receipts"][0]["firstReference"])
        with self.assertRaisesRegex(ValueError, "last REF"):
            session([hit, after])

    def test_session_matches_measured_automatic_and_custom_width_codes(self):
        for up in (True, False):
            fit = self._fit_data(14, 0, up)
            _, _, wait = mixed_session()
            wait.update(rising=up, programmedMV=50, correction=deepcopy(fit["correction"]))
            r = wait["receipts"][0]
            r.update(ordinal=55, activeMV=50, rearmMV=-5 if up else 105)
            p = r["proof"]
            p[2] = hex(0x5464000000370250 | (0 if up else 2))
            p[5], p[14], p[24], p[25] = fit["receipts"][-1]["proof"][5], hex(54*1280000), "0x0", "0x1"
            custom = deepcopy(wait)
            custom["hysteresisPercent"] = 1
            q = custom["receipts"][0]
            q.update(ordinal=56, rearmMV=10 if up else 90)
            words = q["proof"]
            words[2], words[24], words[25] = hex(int(p[2], 16)+0x10400), p[13], "0x0"
            words[5] = hex(int(p[5], 16) ^ (1 if up else 65536))
            result = session([fit, wait, custom])
            self.assertEqual(result["matchedCalibrationArms"], 2)
            self.assertEqual(result["matchedAutomaticRearmArms"], 1)
            self.assertEqual((result["alignmentArms"], result["otherSingleArms"]), (54, 0))
            words[5] = hex(int(words[5], 16) ^ (65536 if up else 1))
            quiet(custom)
            with self.assertRaisesRegex(ValueError, "calibration DAC"):
                session([fit, wait, custom])
            p[5] = hex(int(p[5], 16) ^ (1 if up else 65536))
            quiet(wait)
            with self.assertRaisesRegex(ValueError, "calibration DAC"):
                session([fit, wait])
            wait["correction"]["nodeBiasMV"][0] += 0.1
            with self.assertRaisesRegex(ValueError, "calibration changed"):
                session([fit, wait])

    def test_two_long_records_with_holdoff(self):
        # First STOP and second START appear in the reversed wire order.
        # Exercise both independent 256 MiB slots and all four DMA reads.
        d = paired_step()
        d["holdoffUS"] = 5000
        r = d["receipts"][0]
        raw = base64.b64decode(r["diagnosticSamples"])
        data = base64.b64encode(raw[:8192]*16 + raw[8192:]*16).decode()
        start = r["firstReference"]+6163+280
        ref = start+10_000_000
        r.update(pretriggerPoints=32768, preTicks=6148, postTicks=6161,
                 pointsPerInput=65536, reference=ref, restartTicks=6443, idleTicks=280,
                 diagnosticSamples=data, firstDiagnosticSamples=data,
                 spacingNS=(ref-r["firstReference"])*6.4)
        p = [int(w, 16) for w in r["proof"]]
        p[0], p[2], p[3] = 0xe52454631, 0x65b0000000010244, 4 << 32 | 32768
        p[15], p[20], p[32] = ref, 2 << 61 | start, 4 << 61 | 6006163
        p[33:37] = [5 << 61 | (ref-19) << 12 | 80, 7 << 61 | ref,
                    3 << 61 | ref, 4 << 61 | 10006163]
        r["proof"] = list(map(hex, p))
        out = bench(d)["steps"][0]
        self.assertEqual((out["points"], out["first"]["points"], out["totalReads"]), (65536, 65536, 4))
        self.assertAlmostEqual(out["prefilledUS"], 80.5824)
        self.assertEqual(out["earliestSecondRefUS"], 5000)
        for name in ("diagnosticSamples", "firstDiagnosticSamples"):
            r[name] = data[:-4]
            with self.assertRaisesRegex(ValueError, "length"):
                bench(d)
            r[name] = data
        r["proof"][0] = "0xd52454631"
        with self.assertRaisesRegex(ValueError, "pair configuration"):
            bench(d)

    def test_long_pair_requires_its_own_page(self):
        # Same engine, same per-slot DMA envelope. The combined 524,608-byte
        # receipt only fits the dedicated read-only page introduced in v14.
        d = paired_step(True)
        d["holdoffUS"] = 0
        r = d["receipts"][0]
        r.update(pretriggerPoints=32768, preTicks=6148, postTicks=6161)
        p = r["proof"]
        p[2] = hex(int(p[2], 16)+(15 << 48))
        p[0] = "0xd52454631"
        with self.assertRaisesRegex(ValueError, "partial ticket"):
            bench(d)
        p[0] = "0xe52454631"
        self.assertEqual(bench(d)["partialArms"], 1)
        for key, value in (("records", False), ("partialArms", True), ("segmentsPerArm", 2.0)):
            with self.assertRaisesRegex(ValueError, "run totals"):
                bench(dict(d, **{key:value}))
        for k in ("pretriggerPoints", "preTicks", "postTicks"):
            r[k] += 1
            with self.assertRaises(ValueError):
                bench(d)
            r[k] -= 1

    def test_pair_reference_holdoff(self):
        for partial in (False, True):
            for index, us in enumerate((0, 2500, 5000, 10000, 20000)):
                d = paired_step(partial)
                d["holdoffUS"] = us
                p = d["receipts"][0]["proof"]
                p[0] = "0xd52454631"
                if us:
                    p[2] = hex(int(p[2], 16) + ((6+4*(index-1)) << 56))
                result = bench(d)
                self.assertEqual((result["segmentsPerArm"], result["holdoffUS"]), (2, us))
                steps = result["steps"]
                self.assertEqual(len(steps), int(not partial))
                if not partial:
                    self.assertAlmostEqual(steps[0]["prefilledUS"], (865+612)*0.0064)
                    self.assertEqual(steps[0]["earliestSecondRefUS"], us or steps[0]["prefilledUS"])
                for broken in (-1, 1, 2501, 20001, False, (0 if us else 10000)):
                    d["holdoffUS"] = broken
                    with self.assertRaises(ValueError):
                        bench(d)
        # Place the second REF one tick inside a nominal 20 ms holdoff.
        d = paired_step()
        d["holdoffUS"] = 20000
        r = d["receipts"][0]
        p = r["proof"]
        p[0] = "0xd52454631"
        p[2] = hex(int(p[2], 16)+(18 << 56))
        for delta in (3125000, 3124999):
            ref = r["firstReference"] + delta
            r.update(reference=ref, spacingNS=delta*6.4)
            p[15] = hex(ref)
            p[33:37] = list(map(hex, [5 << 61 | (ref-19) << 12 | 80, 7 << 61 | ref, 3 << 61 | ref,
                                      4 << 61 | delta-865+849]))
            p[38] = hex(100000000)
            if delta == 3125000:
                self.assertEqual(bench(d)["steps"][0]["spacingNS"], 20000000)
            else:
                with self.assertRaisesRegex(ValueError, "reference holdoff"):
                    bench(d)

    def test_partial_counter_reset(self):
        half = paired_step(True)["receipts"][0]
        half["proof"][0] = "0xc52454631"
        cursor = 40009229376
        half["proof"][13] = hex(cursor)
        q = [int(x, 16) for x in paired_step()["receipts"][0]["proof"]]
        q[0], q[24], q[25] = 0xc52454631, cursor, 6 << 32
        _baseline(q, half)
        for i, mask in ((0, 7 << 32), (24, cursor), (24, 8), (24, 1 << 32), (25, 1), (25, 4 << 32)):
            bad = q.copy()
            bad[i] ^= mask
            with self.assertRaises(ValueError):
                _baseline(bad, half)
        half["proof"][30] = "0x0"
        half["partial"] = False
        with self.assertRaises(ValueError):
            _baseline(q, half)

    def test_passive_hit_handoff_across_calls(self):
        # A held external event followed by a quiet arm in the same binding.
        for slots in (1, 2):
            hit = external_hit(1, slots)
            _, _, after = mixed_session()
            h = hit["receipts"][0]["proof"]
            p = after["receipts"][0]["proof"]
            p[0], p[14], p[24] = h[0], h[15], "0x0"
            p[25] = hex((2 << 32 if slots == 2 else 0) | slots)
            result = session([hit, after])
            self.assertEqual((result["deliveredFrames"], result["emptyArms"]), (slots, 1))
            self.assertRaises(ValueError, quiet, hit)
            for document, word in ((hit, 15), (after, 14), (after, 25)):
                field = document["receipts"][0]["proof"]
                original = field[word]
                field[word] = hex(int(original, 16) ^ 4)
                self.assertRaises(ValueError, session, [hit, after])
                field[word] = original

    def test_divided_pair_expiry_at_the_last_safe_poll(self):
        # 16,384 points at 1 MS/s. The margin for the second slot is
        # present only on protocol 17. Exercise both sides of each cutoff.
        for version, cutoff in ((16, 4_000_000-24_833), (17, 4_000_000-2*24_833-24_640)):
            for cancelled in (True, False):
                for when in (cutoff-1, cutoff):
                    d = renewed_session()
                    del d["correction"]
                    d.update(segmentsPerArm=2, records=0, partialArms=1, incompleteTest=False,
                             shortPretriggerPercent=50, levelMV=50, hysteresisPercent=0, holdoffUS=0,
                             divider=2500)
                    r = d["receipts"][0]
                    d["receipts"] = [r]
                    elapsed = when + r["elapsedUS"] - r["waitUS"]
                    for field in ("observedUS", "capturedUS", "readUS", "publishedUS"):
                        r["cycle"][field] += when - r["waitUS"]
                    r.update(waitUS=when, elapsedUS=elapsed, pretriggerPoints=8192,
                             preTicks=3850000, postTicks=3880001, partial=True, cancelled=cancelled)
                    p = r["proof"]
                    p[0] = hex(version << 32 | 0x52454631)
                    p[2], p[4] = "0x5aa4000000010253", hex(elapsed << 32 | when)
                    p[8], p[21] = "0x6800000c03", hex(int(cancelled))
                    p[13], p[29], p[30] = "0x140", "0x100", "0x1"
                    p[23] = hex(3 << 32 | 2500)
                    p.extend(["0x0"]*8)
                    if cancelled == (when < cutoff):
                        self.assertEqual(quiet(d)["partialArms"], 1)
                    else:
                        with self.assertRaisesRegex(ValueError, "stop or expiry"):
                            quiet(d)

    def test_late_stop_both_latch_windows(self):
        for slots in (1, 2):
            for before in range(slots-1, slots+1):
                for index in (0, 1):  # expiry, then cancellation
                    d = renewed_session()
                    del d["correction"]
                    d.update(segmentsPerArm=slots, records=0, partialArms=0, discardedAtStop=slots,
                             incompleteTest=False, shortPretriggerPercent=50, levelMV=50,
                             hysteresisPercent=0, holdoffUS=0)
                    rows = d["receipts"]
                    for i, r in enumerate(rows):
                        r.update(pretriggerPoints=8192, preTicks=1540, postTicks=1553, partial=False)
                        p = r["proof"]
                        p[0] = "0x1052454631"
                        p[2] = hex((0x5aa4000000000253 if slots == 2 else 0x59a4000000000253) | (i+1) << 16)
                        if slots == 2:
                            p.extend(["0x0"]*8)
                            if i:
                                p[25] = "0x200000000"
                    j = index*(len(rows)-1)
                    r = rows[j]
                    p = r["proof"]
                    p[22] = hex((0x53544f50 | before) << 32 | (r["waitUS"]+30))
                    p[13], p[30] = "0x0", hex(slots)
                    if before == slots:
                        p[29] = "0x0"
                    r["discardedAtStop"] = slots
                    if j == 0:
                        q = rows[1]["proof"]
                        q[24] = "0x0"
                        q[25] = hex(int(q[25], 16) | slots)
                    result = quiet(d)
                    self.assertEqual((result["hits"], result["discardedAtStop"], result["waits"]),
                                     (0, slots, len(rows)-2+index))
                    for k, mask in [(22, 1 << 35), (22, 0xffffffff), (13, 64), (29, 1),
                                    (30, 4), (7, 3), (8, 1), (11, 40)]:
                        bad = deepcopy(d)
                        bad["receipts"][j]["proof"][k] = hex(int(p[k], 16) ^ mask)
                        with self.assertRaises(ValueError):
                            quiet(bad)
                    bad = deepcopy(d)
                    bad["discardedAtStop"] = 0
                    with self.assertRaises(ValueError):
                        quiet(bad)
                    if j == 0:
                        bad = deepcopy(d)
                        bad["receipts"][1]["proof"][25] = hex(int(q[25], 16) ^ 3)
                        with self.assertRaises(ValueError):
                            quiet(bad)
                    if slots == 2 and j:
                        r.update(discardedAtStop=1, partial=True)
                        d["discardedAtStop"] = 1
                        p[13], p[30] = "0x80", "0x1"
                        p[22] = hex(0x53544f5000000000 | (r["waitUS"]+30))
                        p[29] = "0x40000000"
                        self.assertEqual(quiet(d)["discardedAtStop"], 1)
                        # A stable incomplete pair retains its ordinary status.
                        p[22], p[29] = "0x0", "0x40"
                        r["discardedAtStop"] = d["discardedAtStop"] = 0
                        d["partialArms"] = 1
                        self.assertEqual(quiet(d)["partialArms"], 1)

    def test_real_stop_and_rearm(self):
        # Manual stops before and after replacing the host in the same
        # binding. Only the registry ID in the headers has been replaced.
        docs = Path(__file__).resolve().parents[1] / "docs"
        examples = json.loads((docs / "v417-stop.json").read_bytes())["lateStopSnapshots"]
        refresh = json.loads((docs / "v417-multi-record.json").read_bytes())["hostRefresh"]
        examples += refresh["rapid"]["lateStopSnapshots"]
        self.assertEqual({case["ordinal"] for case in examples}, {165, 415, 806})
        self.assertEqual({case["segmentsPerArm"] for case in examples}, {1, 2})
        for case in examples:
            with self.subTest(arm=case["ordinal"]):
                slots = case["segmentsPerArm"]
                row = dict(proof=case["stopHeader"], triggered=False, partial=slots == 2)
                p, lo, hi = _header(row)
                n = case["points"]
                length = 30976 if n == 4096 else 4*n+256
                aperture = 3*length//64+9
                self.assertEqual((p[7], p[3], p[11], p[21], p[30]), (0x100000005, 0, 0, 1, 1))
                self.assertEqual((hi[22], lo[4], lo[22]), (0x53544f50, case["observedUS"], case["sealedUS"]))
                _stop_snapshot(p, lo, hi, slots, 152 << 28, aperture, case["holdoffUS"], 1)
                with self.assertRaises(ValueError):
                    _stop_snapshot(p, lo, hi, slots, 152 << 28, aperture, case["holdoffUS"], 0)
                arm, _, _ = _header(dict(proof=case["nextHeader"], triggered=True, partial=False))
                self.assertEqual((arm[2] >> 16 & 0xffffffff, arm[7], arm[14]),
                                 (case["ordinal"]+1, 0x10000000a, p[14]))
                self.assertGreater(arm[15], arm[14])
                _baseline(arm, row)
                # Reusing the pre-STOP cursor instead must be rejected.
                arm[24] = p[29]
                with self.assertRaises(ValueError):
                    _baseline(arm, row)

    def test_pair_expiry_cancel_reuse(self):
        d = renewed_session()
        del d["correction"]
        d.update(segmentsPerArm=2, records=0, partialArms=0, incompleteTest=False,
                 shortPretriggerPercent=50, levelMV=50, hysteresisPercent=0)
        for i, r in enumerate(d["receipts"]):
            r.update(pretriggerPoints=8192, preTicks=1540, postTicks=1553, partial=False)
            p = r["proof"]
            p.extend(["0x0"]*8)
            p[0] = "0xa52454631"
            p[2] = hex(0x5aa4000000000253 | (i+1) << 16)
            if i:
                p[25] = "0x200000000"
        self.assertTrue(quiet(d)["cancelled"])
        for index, mask in ((25, 2 << 32), (24, 128), (32, 1), (11, 80), (2, 3 << 56)):
            bad = deepcopy(d)
            p = bad["receipts"][1]["proof"]
            p[index] = hex(int(p[index], 16) ^ mask)
            with self.assertRaises(ValueError):
                quiet(bad)

    def test_pair_wire_order_and_partial_stop(self):
        d = paired_step()
        b = bench(d)["steps"][0]
        self.assertEqual((b["restartTicks"], b["idleTicks"], b["totalReads"]), (865, 14, 4))
        self.assertEqual((b["first"]["nearRefMV"], b["nearRefMV"]), (-30, -30))
        for key in ("restartTicks", "idleTicks", "spacingNS", "firstTDCOffsetPS", "firstReference"):
            bad = deepcopy(d)
            bad["receipts"][0][key] += 1
            with self.assertRaises(ValueError):
                bench(bad)
        for q in (d, paired_step(True)):
            for index, mask in ((0, 2 << 32), (2, 1 << 56), (25, 1 << 32), (11, 1), (27, 1), (30, 1),
                                (32, 1 << 61), (35, 1), (36, 128), (37, 1), (38, 1), (39, 1 << 50)):
                bad = deepcopy(q)
                p = bad["receipts"][0]["proof"]
                p[index] = hex(int(p[index], 16) ^ mask)
                with self.assertRaises(ValueError, msg=str(index)):
                    bench(bad)
        q = paired_step(True)
        self.assertEqual(bench(q)["timestampBytes"], 0)
        q["receipts"][0]["diagnosticSamples"] = ""
        with self.assertRaises(ValueError):
            bench(q)
        d["receipts"][0]["firstSignals"][0]["beforeMV"] += 1
        with self.assertRaises(ValueError):
            bench(d)

    def test_second_slot_progress_during_two_dac_settles(self):
        d = paired_step()
        proof = d["receipts"][0]["proof"]
        proof[38] = hex(640000000)
        with self.assertRaises(ValueError):
            bench(d)  # v10 allowed less than 512 MiB.
        proof[0] = "0xb52454631"
        self.assertEqual(bench(d)["steps"][0]["idleTicks"], 14)
        for cursor in (640000008, 900000000):
            proof[38] = hex(cursor)
            with self.assertRaises(ValueError):
                bench(d)
        proof[38] = hex(640000000)
        proof[39] = hex(31000 << 32 | 99000)
        with self.assertRaises(ValueError):
            bench(d)  # fits START to REF but exceeds the observed DAC interval
        q = paired_step(True)
        q["receipts"][0]["proof"][0] = "0xb52454631"
        self.assertEqual(bench(q)["timestampBytes"], 0)

    def test_short_record_uses_the_received_reference_position(self):
        for q in (1, 2, 3):
            doc = receipt()
            doc["shortPretriggerPercent"] = 25*q
            r = doc["receipts"][0]
            r.update(pretriggerPoints=q*1024, preTicks=484+q*64, postTicks=977-q*64)
            r["proof"][0] = hex((8 << 32) | 0x52454631)
            r["proof"][2] = hex(int(r["proof"][2], 16)+(q << 53))
            r["proof"][20] = hex(4 << 61 | (280000+977-q*64))
            result, _ = decode(doc)
            self.assertEqual(result["nearRefMV"], (-35, -30, -25)[q-1])
            self.assertEqual(result["atRefMV"], (-35, -25, -25)[q-1])
            self.assertEqual(result["observedTailTicks"], r["postTicks"])
            for key in ("pretriggerPoints", "preTicks", "postTicks"):
                r[key] += 1
                with self.assertRaises(ValueError):
                    decode(doc)
                r[key] -= 1
            for word, mask in [(0, 1 << 32), (2, 1 << 53), (20, 1024)]:
                original = r["proof"][word]
                r["proof"][word] = hex(int(original, 16) ^ mask)
                with self.assertRaises(ValueError):
                    decode(doc)
                r["proof"][word] = original
            quiet_doc = passive()
            quiet_doc["shortPretriggerPercent"] = 25*q
            for row in quiet_doc["receipts"]:
                row["proof"][0] = r["proof"][0]
                row["proof"][2] = hex(int(row["proof"][2], 16)+(q << 53))
                row.update(pretriggerPoints=q*4096, preTicks=1028+q*256, postTicks=2065-q*256)
            self.assertEqual(quiet(quiet_doc)["pretriggerPoints"], q*4096)
            quiet_doc["shortPretriggerPercent"] = 0
            with self.assertRaises(ValueError):
                quiet(quiet_doc)

    def test_fit_and_held_out_traversals_from_original_adc(self):
        self._fit(6)
        self._fit(7)
        self._fit(8)
        self._fit(9, 0, True)

    def test_explicit_reset_and_comparator_identity(self):
        for index, width in enumerate([0, 1, 5, 10]):
            d = passive()
            d.update(hysteresisPercent=width)
            for r in d["receipts"]:
                r.update(pretriggerPoints=8192, preTicks=160000, postTicks=170001,
                         rearmMV=39.9-30-(width*10 or 25))
                r["proof"][0] = hex(9 << 32 | 0x52454631)
                r["proof"][2] = hex(int(r["proof"][2], 16) | index << 10)
            self.assertEqual(quiet(d)["waits"], 1)
            for wrong in [v for v in (0, 1, 2, 5, 10, True, "1") if type(v) is not int or v != width]:
                with self.assertRaises(ValueError):
                    quiet(dict(d, hysteresisPercent=wrong))
            for source in [dict(input=1, rising=True), dict(input=0, rising=False), dict(input=0, rising=1)]:
                profile = dict(deltaSteps=0, biasMV=0, maximumMedianErrorMV=1, nodeSteps=[0]*5,
                               nodeBiasMV=[0]*5, source=source)
                with self.assertRaisesRegex(ValueError, "calibration source|correction range"):
                    quiet(dict(d, correction=profile))
            d["receipts"][0]["rearmMV"] -= 10
            with self.assertRaisesRegex(ValueError, "rearm setting"):
                quiet(d)

    def _fit_data(self, version, channel, rising, extra=None, exact=False, prior=0):
        d = dict(module=receipt()["module"], verifiedUnmap=True, receipts=[], points=[],
                 correction=dict(deltaSteps=4, biasMV=-10, maximumMedianErrorMV=0))
        fit = [-16, 0, 16, 0, 16, -16, 16, -16, 0]
        checks = [-16, -8, 0, 8, 16, 16, 8, 0, -8, -16, 0, 16, -8, 8, -16]
        cycles = 3 if version >= 7 else 1
        source = dict(input=channel, rising=rising)
        if version >= 9:
            d["correction"].update(source=source)
        if cycles == 3:
            d["correction"].update(nodeSteps=[4]*5, nodeBiasMV=[-10]*5)
        if exact:
            checks = [16]*9
            d["correction"].update(exactStep=16, nodeSteps=[4], nodeBiasMV=[-10])
        controls = extra or []
        for n, target in enumerate(controls+fit+checks*cycles, 1):
            index = n-len(controls)
            n += prior
            steps = target+(0 if index <= 9 else 3 if 9+len(checks) < index <= 9+2*len(checks) else 4)
            mv = steps*5//2
            side = channel + (0 if rising else 2) + (4 if steps < 0 else 0)
            key = (0xe000+abs(steps)*8 if steps % 2 else 512+abs(steps)*4)+side
            ref = n*1280000
            r = receipt()["receipts"][0]
            if version >= 8:
                r.update(pretriggerPoints=32768, preTicks=160000, postTicks=170001)
            if version >= 10:
                r.update(partial=False)
            r.update(pointsPerInput=65536, elapsedUS=310000, ordinal=n, reference=ref,
                     activeMV=mv, rearmMV=mv+(-55 if rising else 55))
            # The neighboring code can lie halfway between two ADC codes.
            for i, w in [(0, version << 32 | 0x52454631), (2, 0x5670000000000000 | n << 16 | key),
                         (3, 2 << 32 | 32768), (4, 310000 << 32 | 34000), (14, ref-1280000),
                         (15, ref), (16, 2 << 61 | ref-280000), (17, 3 << 61 | ref),
                         (18, 7 << 61 | ref), (19, 5 << 61 | (ref-19) << 12 | 80),
                         (22, (26000 if rising else 42000) << 32 | 1400), (27, 87 << 32 | 38),
                         (31, 285100 << 32 | 1030)]:
                r["proof"][i] = hex(w)
            before, after = (mv-20, mv) if rising else (mv, mv-20)
            r["signals"] = [dict(input=i, beforeMV=0, afterMV=0, minMV=-1, maxMV=1) for i in (0, 1)]
            r["signals"][channel] = dict(input=channel, beforeMV=before, afterMV=after, minMV=mv-20, maxMV=mv)
            samples = b"".join(struct.pack("<hhhh", *((64, -64, v*64, v*64) if channel
                                                      else (v*64, v*64, 64, -64)))*16384 for v in (before, after))
            r["diagnosticSamples"] = base64.b64encode(samples).decode()
            d["receipts"].append(r)
            d["points"].append(dict(ordinal=n, steps=steps, reference=ref, tableMV=mv, beforeMV=before,
                                    afterMV=after, evenMV=mv-10, oddMV=mv-10, peerMV=0))
            if version >= 9:
                d["points"][-1].update(source=source)
        return d

    def test_quad_comparator_and_single_step(self):
        from tools.verify_live_reference import quad_step
        d = self._fit_data(17, 1, False)
        d["correction"]["quadInput"] = 1
        for row, pt in zip(d["receipts"], d["points"]):
            # Same STOP geometry and byte count, four samples per group.
            row.update(pointsPerInput=131072, pretriggerPoints=65536, preTicks=6148, postTicks=6161)
            h = row["proof"]
            h[2] = hex(int(h[2], 16) + (2 << 53))
            h[20] = hex((4 << 61) + 280000 + 6163)
            h[28] = hex((0xd0050001 << 32) + 20)
            row["signals"] = row["signals"][1:]
            row["diagnosticScales"][1]["columns"] = [0, 2, 1, 3]
            raw = b"".join(struct.pack("<h", pt[k]*64)*65536 for k in ("beforeMV", "afterMV"))
            row["diagnosticSamples"] = base64.b64encode(raw).decode()
            pt.pop("peerMV")
            pt["quarterMeansMV"] = [pt["evenMV"]]*4
        self.assertEqual(alignment(d)["quadInput"], 1)
        d["points"][0]["quarterMeansMV"][1] += 1
        with self.assertRaisesRegex(ValueError, "quad core readings"):
            alignment(d)
        # The fixed +40 mV check has its own selector and timing bounds.
        row = d["receipts"][2]
        h = row["proof"]
        h[2] = hex((int(h[2], 16) & ((1 << 56)-1)) | (0x53 << 56))
        h[27], h[31] = hex(80 << 32 | 35), hex(255100 << 32 | 1030)
        doc = dict(receipt=row, module=d["module"], input=1, triggered=True, restoredTwoInput=True,
                   samples=131072, sampleRateHz=5000000000, bandwidthMHz=20, provisionalCSVOrder=[0, 2, 1, 3],
                   timebaseVerified=False, voltageVerified=False, physicalCoreIdentityVerified=False)
        summary, samples = quad_step(doc)
        self.assertEqual((len(samples[0]), len(samples[1]), summary["nearRefMV"]), (0, 131072, 30))
        for change in (dict(input=0), dict(samples=65536), dict(restoredTwoInput=False),
                       dict(provisionalCSVOrder=[0, 1, 2, 3])):
            with self.assertRaises(ValueError):
                quad_step(dict(doc, **change))
        row["diagnosticScales"][1]["columns"] = [2, 3]
        with self.assertRaisesRegex(ValueError, "ADC layout"):
            quad_step(doc)

    def test_slew_at_fractional_adc_pair(self):
        from tools.verify_live_reference import _timed_window
        for offset in (0., 40., 400., 750.):
            y = [0.]*65536
            k = 32768-154
            for i in range(k-10, k+12):
                y[i] = -35-2*(i-k)+(1 if i % 2 else -1)
            stats = dict(pretriggerPoints=32768, tdcOffsetPS=offset, laneMeansMV=[0., 0.])
            peak, pickup, position = _timed_window(y, stats, True)
            even, odd, slew = pickup(61600)
            self.assertGreater(peak, 8)
            self.assertEqual(position, 61600-4400+int(offset))
            self.assertAlmostEqual(even, -36-2*offset/400)
            self.assertAlmostEqual(odd, even+2)
            self.assertAlmostEqual(slew, -5.)
            # Equal physical bandwidth. A curved dip midway through
            # the grids must not induce a spurious odd/even mismatch.
            for i in range(k-7, k+8):
                y[i] = -55+3*(i-k)**2
            _, curved, position = _timed_window(y, stats, True)
            even, odd, slew = curved(61600)
            self.assertAlmostEqual(even, odd)
            self.assertAlmostEqual(even, -53+3*(offset/400)**2)
            self.assertAlmostEqual(slew, 6*(offset/400)/.4)
        _, calm, position = _timed_window([0.]*65536, stats, True)
        self.assertEqual(calm(61600), (0., 0., 0.))

    def _wide_timed_data(self, exact=False, prior=0):
        # Hardware-independent. Construct both the scalar cache evidence and
        # the raw interleaved words, including six quiet control acquisitions.
        d = self._fit_data(16, 1, False, extra=[24, 22, 20, 24, 20, 22], exact=exact, prior=prior)
        d["correction"].update(bandMHz=175, measurementLeadPS=62000)
        training = []
        for i, (r, pt) in enumerate(zip(d["receipts"], d["points"])):
            h = r["proof"]
            h[28] = hex(int(h[28], 16) | 0x51604000 << 32)
            h[27] = hex(71 << 32 | 30)
            h[31] = hex(149100 << 32 | 1030)
            pt["bandMHz"] = 175
            mv = pt["tableMV"]
            slope = 0 if pt["steps"] >= 16 else 2+i%2
            base = mv-10+slope*6
            end = 11+i%5
            y = [base]*1024
            for k in range(2*end+1):
                y[351+k] -= slope*min(k, 2*end-k)
            before, after = base+16, base-20
            def constant(v):
                return struct.pack("<hhhh", 64, -64, v*64, v*64)*16128
            mid = b"".join(struct.pack("<hhhh", 64, -64, a*64, b*64) for a, b in zip(y[::2], y[1::2]))
            r["diagnosticSamples"] = base64.b64encode(constant(before)+mid+constant(after)).decode()
            r["signals"][1].update(beforeMV=before, afterMV=after, minMV=min(after, min(y)), maxMV=before)
            pt.update(beforeMV=before, afterMV=after, evenMV=sum(y[::2])/512, oddMV=sum(y[1::2])/512)
            trend = sum((j-511.5)*v for j, v in enumerate(y))/89478400
            peak = max(sum(y)/1024+(j-511.5)*trend-y[j] for j in range(272, 433))
            if i >= 6:
                pt["internalSample"] = dict(leadPS=62000, peakMV=peak, evenMV=mv-10, oddMV=mv-10)
            if 6 <= i < 15:
                training.append((y, mv-10))
        def cost(lead):
            j = 512-lead/400
            def interp(y, column, position):
                k = column+int((position-column)//2)*2
                f = (position-k)*.5
                return y[k]*(1-f)+y[k+2]*f
            def error(y, goal):
                return sum(interp(y, c, j+x) for c in (0, 1) for x in (-1, 1))/4-goal
            return int(sum(error(y, m)**2 for y, m in training)*1e6/9+.5)
        controls = [dict(point=p, peakMV=0.0) for p in d["points"][:6]]
        d["points"] = d["points"][6:]
        d["timing"] = dict(leadPS=62000, anchorMV=-10., controls=controls,
                           coarse=list(map(cost, range(48000, 80001, 200))),
                           fine=list(map(cost, range(61820, 62181, 20))))
        return d

    def test_timed_selection_in_one_session(self):
        full = self._wide_timed_data()
        one = self._wide_timed_data(exact=True, prior=60)
        later = self._wide_timed_data(prior=102)

        def wait(fit, target, after):
            n, command = after+1, target+10
            d = renewed_session()
            r = d["receipts"][0]
            d.update(receipts=[r], module=fit["module"], correction=deepcopy(fit["correction"]),
                     segmentsPerArm=1, partialArms=0, incompleteTest=False, records=0,
                     hysteresisPercent=0, shortPretriggerPercent=50, holdoffUS=0,
                     levelMV=target, programmedMV=command, triggerSource="CH 1",
                     frontIO=dict(source=0, reject=0, pin=0, event=0, clockOut=False, bandMHz=175))
            r.update(ordinal=n, activeMV=command, rearmMV=command+55,
                     partial=False, pretriggerPoints=8192, preTicks=1540, postTicks=1553)
            r["cycle"].update(firstOrdinal=n, ordinal=n, leaseFirst=n)
            p = r["proof"]
            p[0] = hex(16 << 32 | 0x52454631)
            p[2] = hex(0x59a4000000000000 | n << 16 | (515+8*(command//5)))
            p[5] = fit["receipts"][-1]["proof"][5]
            p[14] = hex(after*1280000)
            p[28] = hex(0x51604000 << 32 | 22)
            return d

        # A new +40 mV check overrides the sweep only at +40 mV.
        for fit, target in ((full, 20), (one, 40)):
            result = session([full, one, wait(fit, target, 102)])
            self.assertEqual(result["matchedCalibrationArms"], 1)
            self.assertEqual(result["alignmentArms"], 102)
        with self.assertRaisesRegex(ValueError, "calibration changed"):
            session([full, one, wait(full, 40, 102)])
        self.assertEqual(session([full, one, later, wait(later, 40, 162)])["matchedCalibrationArms"], 1)
        with self.assertRaisesRegex(ValueError, "calibration changed"):
            session([full, one, later, wait(one, 40, 162)])

    def test_timed_calibration_stdin(self):
        from tools.verify_live_reference import main
        source = io.TextIOWrapper(io.BytesIO(json.dumps(self._wide_timed_data(exact=True)).encode()))
        with patch("sys.argv", ["verify_live_reference", "--calibration", "-"]), \
                patch("sys.stdin", source), patch("sys.stdout", io.StringIO()) as output:
            self.assertEqual(main(), 0)
            self.assertEqual(json.loads(output.getvalue())[0]["exactMV"], 40)

    def test_exact_timed_alignment(self):
        from tools.verify_live_reference import _profile
        d = self._wide_timed_data(exact=True)
        result = alignment(d)
        self.assertEqual(result["comparisonCount"], 18)
        self.assertEqual(result["validationCount"], 9)
        self.assertEqual(result["exactMV"], 40)
        self.assertEqual(result["errorsMV"], {40: [0.]*9})
        c = d["correction"]
        self.assertEqual(_profile(c, 40, 16), (4, -10))
        for mv in (-40, 0, 30, 37.5, 42.5):
            self.assertRaises(ValueError, _profile, c, mv, 16)
        for key, bad in [("exactStep", 8), ("exactStep", 16.), ("exactStep", True), ("exactStep", None),
                         ("nodeSteps", [4]*5), ("nodeBiasMV", [-10]*5), ("measurementLeadPS", 62020)]:
            old, c[key] = c[key], bad
            self.assertRaises(ValueError, alignment, d)
            c[key] = old
        del c["exactStep"]
        self.assertRaises(ValueError, alignment, d)

    def test_wide_timed_alignment(self):
        d = self._wide_timed_data()
        result = alignment(d)
        self.assertEqual(result["measurementLeadPS"], 62000)
        self.assertEqual(result["controlCount"], 6)
        self.assertEqual(result["maximumMedianErrorMV"], 0)
        for part, key, bad in [(d["timing"], "leadPS", 62020), (d["timing"], "anchorMV", -9.75),
                               (d["timing"]["controls"][0], "peakMV", 1),
                               (d["correction"], "measurementLeadPS", True),
                               (d["points"][0]["internalSample"], "peakMV", 30),
                               (d["points"][0], "ordinal", 33), (d["timing"]["coarse"], 0, 999999999)]:
            old, part[key] = part[key], bad
            self.assertRaises(ValueError, alignment, d)
            part[key] = old
        del d["timing"]
        self.assertRaises(ValueError, alignment, d)

    def test_step_input_size_and_duplicates(self):
        def read(data):
            with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(data))):
                return _read(None, "step")
        with self.assertRaisesRegex(ValueError, "duplicate JSON"):
            read(b'{"a": 1, "a": 2}')
        with self.assertRaisesRegex(ValueError, "oversized"):
            read(b" "*(1<<20)+b"{}")
        self.assertEqual(read(b" "*(2**20-2)+b"{}"), {})
        with self.assertRaises(ValueError):
            _read(None, "bench")

    def test_internal_transition(self):
        with self.assertRaises(ValueError):
            transition(receipt())
        for up in (False, True):
            q = self._fit_data(16, 1, up)
            row = q["receipts"][0]
            doc = dict(module=q["module"], diagnostic=True, hold=False, batch=False, traverse=True,
                       hits=1, verifiedUnmap=True, input=1, rising=up, levelMV=-40, receipts=[row],
                       segmentsPerArm=1, records=1, partialArms=0, incompleteTest=False, holdoffUS=0,
                       hysteresisPercent=0)
            with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(json.dumps(doc).encode()))):
                result = transition(_read(None, "step"))
            self.assertEqual(result["edge"]["windows"], [8, 32, 128, 512, 1024, 4096])
            self.assertEqual(result["edge"]["medianCrossings"], int(up))
            self.assertEqual(result["edge"]["closestCrossingNS"] is None, not up)
            self.assertEqual(result["differenceMV"], -10)
            # An actual internal transition can lie below the nominal trip
            # when the comparator is uncalibrated. Keep this outcome visible.
            biased = deepcopy(doc)
            b = biased["receipts"][0]
            b["diagnosticScales"][1]["zeroMV"] = -2
            for key in ("beforeMV", "afterMV", "minMV", "maxMV"):
                b["signals"][1][key] -= 2
            self.assertFalse(transition(biased)["spansTrip"])
            for direction, levels in ((False, [-40., -60.]), (True, [-45., -40.])):
                detail = dict(result, directionMatches=direction, beforeMV=levels[0], afterMV=levels[1])
                with patch("tools.verify_live_reference.decode", return_value=(detail, [])):
                    self.assertRaises(ValueError, transition, doc)
            self.assertRaises(ValueError, transition, dict(doc, hysteresisPercent=1))
            self.assertRaises(ValueError, transition, dict(doc, traverse=False))
            for band, flags in ((175, 0x51604000), (300, 0x51608000)):
                wide = deepcopy(doc)
                wide.update(frontIO=dict(bandMHz=band, source=0, reject=0, pin=0, event=0, clockOut=False),
                            triggerSource="CH 1")
                h = wide["receipts"][0]["proof"]
                h[28] = hex(int(h[28], 16) | flags << 32)
                h[27] = hex(71 << 32 | 30)
                h[31] = hex(149100 << 32 | 1030)
                self.assertEqual(transition(wide)["bandwidthMHz"], band)
                for key in ("clockPilot", "stepPilot"):
                    wide["frontIO"][key] = False
                    self.assertEqual(transition(wide)["bandwidthMHz"], band)
                    for bad in (True, 0, None):
                        wide["frontIO"][key] = bad
                        self.assertRaises(ValueError, transition, wide)
                    wide["frontIO"][key] = False
                wide["frontIO"]["source"] = 1
                self.assertRaises(ValueError, transition, wide)

    def test_internal_ramps(self):
        for up in (False, True):
            sign = 1 if up else -1
            for tdc in (0, 160, 400, 774):
                x = [sign*(i-32768-tdc/400)/256 for i in range(65536)]
                summary = dict(pretriggerPoints=32768, tdcOffsetPS=tdc, rising=up, tripMV=0,
                               nearRefMV=sum(x[32768-512:32768+512])/1024)
                a = _edge_detail(x, summary)
                self.assertAlmostEqual(a["closestCrossingNS"], 0)
                self.assertAlmostEqual(a["linearAtTDCMV"], 0)
                self.assertAlmostEqual(a["slopeMVPerUS"], sign*2500/256)
                self.assertAlmostEqual(a["residualRMSMV"], 0)
                x[32768+5] += sign*20
                summary["nearRefMV"] += sign*20/1024
                b = _edge_detail(x, summary)
                self.assertAlmostEqual(b["closestCrossingNS"], 0, delta=0.4)
                self.assertGreater(b["directionalPeakMV"], 19.9)
                self.assertAlmostEqual(b["peakDelayNS"], 2-tdc/1000)
                self.assertGreater(b["residualRMSMV"], 0.6)
                self.assertRaises(ValueError, _edge_detail, x[1:], summary)
                self.assertRaises(ValueError, _edge_detail, x, dict(summary, tdcOffsetPS=800))

    def test_wide_comparator_calibration(self):
        for band, flags in ((175, 0x51604000), (300, 0x51608000)):
            for channel in (0, 1):
                for up in (True, False):
                    d = self._fit_data(15, channel, up)
                    d["correction"]["bandMHz"] = band
                    for r, pt in zip(d["receipts"], d["points"]):
                        p = r["proof"]
                        p[28] = hex(int(p[28], 16) | flags << 32)
                        p[27] = hex(71 << 32 | 30)
                        p[31] = hex(149100 << 32 | 1030)
                        pt["bandMHz"] = band
                    self.assertEqual(alignment(d)["bandwidthMHz"], band)
                    # The 20 MHz profile cannot substitute its serial budget.
                    original = d["receipts"][3]["proof"][27]
                    d["receipts"][3]["proof"][27] = hex(87 << 32 | 38)
                    self.assertRaises(ValueError, alignment, d)
                    d["receipts"][3]["proof"][27] = original
                    for wrong in (None, 20, 475-band, 500, float(band)):
                        d["points"][0]["bandMHz"] = wrong
                        self.assertRaises(ValueError, alignment, d)
                    d["points"][0]["bandMHz"] = band
                    p = d["receipts"][0]["proof"]
                    valid = int(p[28], 16)
                    for bit in range(16):
                        p[28] = hex(valid ^ (1 << (32+bit)))
                        self.assertRaises(ValueError, alignment, d)
                    p[28] = hex(valid)
                    ordinary = self._fit_data(15, channel, up)
                    with self.assertRaisesRegex(ValueError, "session input bandwidth"):
                        session([d, ordinary])

    def _fit(self, version, channel=1, rising=False):
        cycles = 3 if version >= 7 else 1
        source = dict(input=channel, rising=rising)
        d = self._fit_data(version, channel, rising)
        result = alignment(d)
        self.assertEqual((result["channel"], result["rising"]), (channel, rising))
        if version >= 9:
            d["points"][0]["source"] = dict(input=1-channel, rising=rising)
            with self.assertRaisesRegex(ValueError, "alignment source"):
                alignment(d)
            d["points"][0]["source"] = source
        self.assertEqual((result["biasMV"], result["shiftMV"], result["maximumMedianErrorMV"]), (-10, 10, 0))
        self.assertEqual(result["errorsMV"][20], [0, 0, 0])
        self.assertEqual(result["comparisonCount"], (cycles-1)*15)
        self.assertEqual(result["shiftsMV"][-40], 10)
        d["points"][0]["oddMV"] += 2
        with self.assertRaisesRegex(ValueError, "alignment waveform"):
            alignment(d)

    def test_in_place_renewal_and_correction(self):
        d = renewed_session()
        stats = quiet(d)
        self.assertEqual(stats["estimatedTripMV"], 40)
        self.assertEqual((stats["segmentsPerArm"], stats["holdoffUS"]), (1, 0))
        self.assertEqual(stats["gapUS"], [8000]*15)
        self.assertEqual(stats["readyDelayUS"], [1600]*16)
        self.assertEqual(stats["gapToReadyUS"], [9600]*15)
        stopped = deepcopy(d)
        stopped["receipts"][-1]["cycle"]["readyDelayUS"] = 0
        self.assertEqual(quiet(stopped)["gapToReadyUS"], [9600]*14+[None])
        self.assertEqual(stats["renewed"], [False]*14+[True])
        self.assertFalse(any(stats["restart"]))
        for n, key, value in [(0, "leaseFirst", 0), (1, "leaseFirst", 2), (3, "renewalOffered", True),
                              (14, "renewalOffered", False), (15, "leaseBeganUS", 1000),
                              (15, "leaseFirst", 1), (15, "ordinal", 15), (4, "readyDelayUS", 4001000)]:
            wrong = deepcopy(d)
            wrong["receipts"][n]["cycle"][key] = value
            with self.subTest(key=key, n=n), self.assertRaises(ValueError):
                quiet(wrong)
        for changed in [dict(correction=None), dict(input=0), dict(rising=True), dict(levelMV=42.5),
                        dict(programmedMV=47.5), dict(correction=dict(d["correction"], biasMV=-13))]:
            with self.subTest(fields=changed), self.assertRaises(ValueError):
                quiet(dict(d, **changed))

    def test_step_inside_arm_and_span(self):
        d = armed_step()
        stats = bench(d)
        self.assertEqual(stats["readoutUS"], [4500])
        self.assertEqual(stats["refToNextStartUS"], [])
        self.assertNotIn("gapWithoutBiasUS", stats)
        for key, value in [("diagnosticBiasUS", 37000), ("diagnosticBiasUS", 29000),
                           ("renewalOffered", True), ("armedUS", 0)]:
            wrong = deepcopy(d)
            wrong["receipts"][0]["cycle"][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                bench(wrong)
        for i, w in [(2, 0x5761000000010244), (21, 1 << 29), (27, 31 << 32 | 13), (31, 34800 << 32 | 1030)]:
            wrong = deepcopy(d)
            wrong["receipts"][0]["proof"][i] = hex(w)
            with self.subTest(index=i), self.assertRaises(ValueError):
                bench(wrong)
        span = dict(receipt(), traverse=True)
        row = span["receipts"][0]
        row.update(elapsedUS=310000)
        for i, w in [(0, 0x652454631), (2, 0x5661000000010244), (4, 310000 << 32 | 34000),
                     (27, 87 << 32 | 38), (31, 285100 << 32 | 1030)]:
            row["proof"][i] = hex(w)
        self.assertEqual(decode(span)[0]["tripMV"], -40)
        with self.assertRaises(ValueError):
            decode(dict(span, levelMV=-62.5))
        with self.assertRaises(ValueError):
            alignment(dict(span, points=[]))

    def test_scoped_clock_input(self):
        for source, hz, clock, key in (("clk10", 10_000_000, 0x20df, 0xd00a0000),
                                       ("sample", 1_250_000_001, 0x10dd, 0x80000001)):
            d = passive()
            q = dict(source=source, hz=hz)
            d.update(batch=False, segmentsPerArm=1, holdoffUS=0, partialArms=0, records=0,
                     incompleteTest=False, shortPretriggerPercent=50, hysteresisPercent=0,
                     triggerSource="CH 0", frontIO=dict(source=0, pin=0, event=0, reject=0,
                                                     clockOut=False, clockInput=q))
            d["receipts"] = d["receipts"][:1]
            row = d["receipts"][0]
            row.update(pretriggerPoints=8192, preTicks=1540, postTicks=1553, partial=False)
            for k, v in [(0, 0xf52454631), (2, 0x54a4000000010240), (10, clock << 32 | 0x3c076),
                         (26, (clock | 0x100) << 32 | clock), (28, key << 32 | 22)]:
                row["proof"][k] = hex(v)
            self.assertEqual(quiet(d)["requestedCLKIn"], q)
            for name, wrong in [("clockOut", True), ("source", 1), ("event", 3),
                                ("clockInput", dict(source=source, hz=hz+1))]:
                bad = deepcopy(d)
                bad["frontIO"][name] = wrong
                with self.assertRaises(ValueError):
                    quiet(bad)

    def test_quiet_wrap_cancel_and_reject(self):
        document = passive()
        stats = quiet(document)
        self.assertEqual((stats["points"], stats["waits"], stats["lastOrdinal"]), (16384, 1, 2))
        self.assertEqual(stats["maximumCursorBytes"], 40_000_000_064)
        self.assertAlmostEqual(stats["waitingFraction"], (4_901_000 - 2*22) / 5_380_000)
        self.assertTrue(stats["cancelled"])
        for index in range(32):
            changed = deepcopy(document)
            p = changed["receipts"][1]["proof"]
            # A neighbouring poll count or arm time can still be valid.
            p[index] = hex(0 if index in (12, 28) else int(p[index], 16) ^ 1)
            with self.subTest(index=index), self.assertRaises(ValueError):
                quiet(changed)
        for field, value in (("pointsPerInput", 1), ("ordinal", 3), ("cancelled", False),
                             ("diagnosticSamples", "AA=="), ("triggered", True), ("signals", [0])):
            changed = deepcopy(document)
            changed["receipts"][1][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                quiet(changed)
        for field, value in (("seconds", 4), ("verifiedUnmap", False), ("hits", 1), ("levelMV", 42.5)):
            with self.subTest(field=field), self.assertRaises(ValueError):
                quiet(dict(document, **{field: value}))

    def test_wire_order_and_estimate(self):
        document = receipt()
        proof = document["receipts"][0]["proof"]
        for triplet in permutations(proof[17:20]):
            proof[17:20] = triplet
            reading, data = decode(document)
            self.assertEqual(reading["nearRefMV"], -30)
            self.assertEqual(reading["laneMeansMV"], [-30, -30])
            self.assertEqual(reading["peerMeanMV"], 0)
            self.assertTrue(reading["directionMatches"])
            self.assertFalse(reading["spansTrip"])
            self.assertEqual(data[1][:4], [1, -1, 1, -1])

    def test_rejects_stale_or_damaged(self):
        original = receipt()
        for index in (0, 1, 2, 3, 4, 7, 8, 9, 10, 11, 13, 15, 17, 18, 21, 22, 23, 26, 27, 29, 30):
            document = deepcopy(original)
            proof = document["receipts"][0]["proof"]
            proof[index] = hex(int(proof[index], 16) ^ 1)
            with self.subTest(word=index), self.assertRaises(ValueError):
                decode(document)
        for field, value in (("triggered", False), ("diagnosticSamples", "AA=="),
                             ("reads", 3), ("reference", 1280001), ("tdcOffsetPS", 100)):
            document = deepcopy(original)
            document["receipts"][0][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                decode(document)
