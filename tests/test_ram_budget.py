"""Cross-check volatile Stream timing receipts against independent rows."""
import copy
import unittest

from tools import verify_ring as ring
from tools.verify_ram import MODES, timing
from tools.verify_stream_budget import summarize
from tools.stream_cadence import compare, profile, report, table


LAPS = {655:1,817:1,1021:1,1634:2,518:3,691:4,829:5,1039:7,108:2,219:5,276:7,91:2}


def cutoffs(units):
    if units == 256:
        return (34,71,108,145,182,219,256)
    return (136,276,415,555,694,834,973) if units == 64 else (546,1095)


def synthetic(n, d, units):
    stride = units*ring.STEP
    rows = []
    rolls = LAPS.get(n, 0)
    circular = bool(rolls)
    for i in range(n):
        # Round absolute positions. D50 and D80 do not have an integer
        # number of microseconds between successive DMA completions.
        pace = i*stride
        if circular:
            for k, edge in enumerate(cutoffs(units),1):
                if edge <= i < edge+4:
                    pace = k*(1<<28)
                    break
                if i >= edge+4:
                    pace -= 3*stride
        start = 1200 + ((pace+stride)*d//10+999)//1000
        raw = pace+stride+ring.OVERLAP+ring.GUARD+64+64*(i%3)
        if rows:
            start = max(start, rows[-1][3]+15)
            raw = max(raw, rows[-1][6]+64)
        rows.append((i, pace % ring.SPAN, start+100, start+2070+i%13,
                     start, start+16, raw, 600+i%7))
    stats = dict(requestedSeconds=4 if circular and n!=91 else 1, divisor=d, windowBytes=stride+ring.OVERLAP,
                 frames=n, retainedBytes=(n-3*rolls)*stride, slotRollovers=rolls, firstEndUS=rows[0][3],
                 lastEndUS=rows[-1][3], firstProgress=rows[0][6], lastProgress=rows[-1][6],
                 totalMasterUS=sum(row[-1] for row in rows), maxMasterUS=606, stoppedEarly=False,
                 frameSHA256="1"*64, peakOutstanding=2, minMargin=ring.GUARD+64)
    b = summarize(rows, stats, origin="directDMA", card="A", registry="0x721", version=289 if n==91 else 287 if units==256 else 285 if units==64 else 283)
    return {"stats": stats}, b


class MemoryTiming(unittest.TestCase):
    def test_capacity_is_per_read_and_equal_window_only(self):
        specs = report()["profiles"]
        self.assertEqual([row["mode"] for row in specs], list(MODES))
        for mode, (n, d, units, _) in MODES.items():
            with self.subTest(mode=mode):
                r, b = synthetic(n, d, units)
                t = timing(r, b, n, d, units)
                m = dict(card="A", frames=n, divider=d, payloadBytes=b["retainedBytes"],
                         nominalBytesPerSecond=b["nominalBytesPerSecond"], timing=t,
                         payloadBytesPerSecond=b["payloadBytesPerSecond"],
                         hostBytesPerSecond=10_000_000_000//d, highWater=b["peakOutstanding"])
                spec = profile(mode)
                result = compare(mode, m)
                self.assertEqual(spec["payloadBytes"], b["retainedBytes"])
                self.assertEqual(spec["extraBytes"], n*(units*ring.STEP+256)-b["retainedBytes"])
                self.assertEqual(spec["rolloverReads"], 3*LAPS.get(n, 0))
                self.assertEqual(spec["averageBudgetNS"], b["retainedBytes"]*d//(10*n))
                self.assertEqual(result["averageOtherFetchNS"],
                                 (b["fetch"]["totalUS"]-b["master"]["totalUS"])*1000//n)
                self.assertEqual(result["dmaSpanDeltaNS"], b["excessElapsedNS"])
                duration = b["lastEndUS"]-b["beforeCursor"]["totalUS"]
                self.assertEqual(result["averageCursorToEndNS"], duration*1000//n)
                self.assertEqual(result["measuredWorkPPM"], duration*10**10//(b["retainedBytes"]*d))
                targets = result["sameSizeBudgets"]
                self.assertEqual([x["mode"] for x in targets], [k for k in MODES if MODES[k][2]==units])
                for row in targets:
                    c = profile(row["mode"])
                    self.assertEqual(row["fetchP95vsBlockNS"], c["nominalBlockNS"]-1000*b["fetch"]["p95US"])
                    num = c["nominalDurationNS"]*n-1000*duration*c["physicalReads"]
                    self.assertEqual(row["remainingForOtherWorkNS"], num//(n*c["physicalReads"]))
                for key in ("divider","frames","payloadBytes","nominalBytesPerSecond","payloadBytesPerSecond","highWater"):
                    with self.assertRaises(ValueError):
                        compare(mode, dict(m, **{key:m[key]+1}))
                for key in ("masterUS","otherFetchUS","beforeLatchUS","lastEndUS","remainingUS","blockBytes"):
                    with self.assertRaises(ValueError):
                        compare(mode, dict(m, timing=dict(t, **{key:t[key]+1})))
        fast = profile("1s-667-8m")
        self.assertEqual(fast["payloadBytes"], 668_467_200)
        self.assertEqual(fast["extraBytes"], 47_209_216)
        self.assertEqual(fast["rolloverReads"], 6)
        eight = profile("4s-500-8m")
        self.assertEqual((eight["averageBudgetNS"],eight["extraBytes"],eight["retainedBlocks"]),
                         (14_531_895,165_221_376,255))
        large = profile("4s-500")
        self.assertEqual(large["averageBudgetNS"], 3_852_684)
        self.assertEqual(large["extraBytes"], 41_553_664)
        self.assertEqual(large["retainedBlocks"], 1018)

    def test_display_has_a_separate_row_per_profile(self):
        rows = table(report()).splitlines()
        self.assertEqual(len(rows), len(MODES)+2)
        by_name = {line.split()[0]:line for line in rows[1:-1]}
        self.assertIn("  3.852684", by_name["4s-500"])
        self.assertIn("2,001,469,440", by_name["4s-500"])
        self.assertIn(" 14.531895", by_name["4s-500-8m"])
        self.assertIn("2,005,401,600", by_name["4s-500-8m"])
        for index, name in enumerate(MODES, 1):
            self.assertEqual(rows[index].split()[0], name)
        with self.assertRaises(ValueError):
            profile("1s-500")
        with self.assertRaises(ValueError):
            report(version=280)

    def test_nonpositive_headroom_is_preserved(self):
        # A slower profile can have an active time just over the 4s-500
        # cadence. Do not round a negative residual to zero or extrapolate
        # to a different DMA buffer size.
        n,d,units,_ = MODES["4s-250"]
        r,b = synthetic(n,d,units)
        t = timing(r,b,n,d,units)
        active = t["lastEndUS"]-t["beforeLatchUS"]
        add = (3_852_685*n+999)//1000-active
        self.assertGreater(t["beforeLatchUS"], add)
        t["beforeLatchUS"] -= add
        t["otherFetchUS"] += add
        m = dict(card="B", frames=n, divider=d, payloadBytes=b["retainedBytes"],
                 nominalBytesPerSecond=b["nominalBytesPerSecond"], timing=t,
                 payloadBytesPerSecond=b["payloadBytesPerSecond"],
                 hostBytesPerSecond=250000000, highWater=b["peakOutstanding"])
        res = compare("4s-250", m)["sameSizeBudgets"]
        self.assertGreater(res[0]["remainingForOtherWorkNS"], 0)
        self.assertLess(res[-1]["remainingForOtherWorkNS"], 0)

    def test_all_profiles_and_corruptions(self):
        for mode, (n, d, units, _) in MODES.items():
            r, budget = synthetic(n, d, units)
            with self.subTest(mode=mode):
                fields = timing(r, budget, n, d, units)
                self.assertEqual(fields["slots"], 4 if units>=64 else 64//units)
                self.assertEqual(fields["minLeadBytes"], 0)
                self.assertEqual(fields["masterUS"]+fields["otherFetchUS"], budget["fetch"]["totalUS"])
                self.assertEqual(fields["nominalBlockNS"], units*3072*d)
            for path, value in [
                ("firstEndUS", 0), ("lastEndUS", budget["lastEndUS"]+1), ("excessElapsedNS", 999),
                ("timebaseVerified", True), ("paired", True), ("circular", not budget["circular"]), ("rollovers", budget["rollovers"]+1),
                ("firstLeadBytes", 100), ("lastLeadBytes", 99), ("maxLeadBytes", ring.SPAN),
                ("minLeadBytes", -1), ("peakOutstanding", 65), ("deadlineUS", 10), ("remainingUS", 0),
                ("nominalBlockNS", 400), ("beforeCursor.count", n-1), ("afterCursor.totalUS", n*84+1),
                ("cursorRead.peakWindow", 0), ("cursorRead.peakUS", False), ("master.totalUS", 0),
                ("fetch.p95US", 1), ("fetch.peakWindow", n+1), ("blockInterval.peakWindow", 1),
                ("blockInterval.totalUS", budget["blockInterval"]["totalUS"]-1),
            ]:
                with self.subTest(mode=mode, field=path):
                    changed = copy.deepcopy(budget)
                    dest = changed
                    names = path.split(".")
                    if len(names) == 2:
                        dest = changed[names[0]]
                    dest[names[-1]] = value
                    with self.assertRaises(ValueError):
                        timing(r, changed, n, d, units)

    def test_fast_preview_clock_and_joins(self):
        for name, (n, d, units, selector) in MODES.items():
            if name == "wide":
                continue
            long = name.startswith("4s-")
            edges = cutoffs(units)[:LAPS.get(n,0)]
            stride = units*30720
            minimum = 289 if n==91 else 287 if units==256 else 285 if units==64 else 283 if long else 281
            state = dict(RingFrontKey=1000, RingSource=4, StreamClockSteps=31, RingWindowBytes=stride+256,
                         RingLimit=n, StreamClockRatio=0x02000000|d, StreamDivisor=d)
            for count in [1,n]+[i for edge in edges for i in (edge,edge+4)]:
                with self.subTest(rate=name, n=count):
                    logical = count-3*sum(count>k for k in edges)
                    target = n-3*len(edges)
                    report = dict(probeVersion=minimum, seconds=4 if long else 1,
                                  stats=dict(frames=count,retainedBytes=logical*stride))
                    row = dict(state,StreamCompleted=count,RingEarly=int(count<n))
                    self.assertEqual(ring.bulk_clock(report,row),(selector-0x3f000,d,logical*units,target*units))
                    for key, bad in (("RingWindowBytes",61696),("RingFrontKey",10000),("RingSource",0),
                                     ("StreamClockSteps",15),("StreamDivisor",500),("RingDuo",1),
                                     ("RingEarly",2),("StreamCompleted",count+1),("RingLimit",326)):
                        with self.assertRaises(ValueError):
                            ring.bulk_clock(report,row|{key:bad})
                    with self.assertRaises(ValueError):
                        ring.bulk_clock(report|dict(probeVersion=minimum-1),row)
            for edge in edges:
                for i in range(edge+1,edge+4):
                    with self.assertRaises(ValueError):
                        ring.bulk_clock(dict(probeVersion=minimum,seconds=4 if long else 1,stats=dict(frames=i,retainedBytes=i*stride)),
                                        dict(state,StreamCompleted=i,RingEarly=1))

    def test_full_turn_requires_complete_previous_capture(self):
        for n, logical, upper in ((655,652,358400000),(817,814,448000000),
                                  (1021,1018,560000000),(1634,1628,896000000),
                                  (518,509,1120000000),(691,679,1493333333),
                                  (829,814,1792000000),(1039,1018,2120000000),
                                  (108,102,896000000),(219,204,1792000000),(276,255,2120000000),(91,85,800000000)):
            first = logical*(7864320 if n in (108,219,276,91) else 1966080 if LAPS[n]>2 else 491520)+4096+320
            for position in (first, (upper-1)//64*64):
                self.assertEqual(ring.completed_turn(position, n), n)
                self.assertEqual(ring.TURN_PERIOD[ring.completed_turn(position)], ring.TURN_PERIOD[n])
                prior = dict(RingLimit=n,RingEarly=0,StreamCompleted=n,StreamStable=position,
                             RingRound=15,RingClosed=15)
                for target in LAPS:
                    ring.check_stream_order(prior,None,1 if target==91 else 4,bulk=target)
                for key,bad in [("RingEarly",1),("RingClosed",14),("StreamCompleted",n-1),
                                ("StreamStable",position%ring.SPAN)]:
                    with self.assertRaises(ValueError):
                        ring.check_stream_order(prior|{key:bad},None,4,bulk=655)
                with self.assertRaises(ValueError):
                    ring.check_stream_order(prior,None,1,bulk=163)
            for bad in (None, True, first-64, first+1, upper, first%ring.SPAN):
                self.assertIsNone(ring.completed_turn(bad,n))

    def test_missing_master_time_is_not_credited_to_data(self):
        n, d, units, _ = MODES["200"]
        r, b = synthetic(n, d, units)
        b["master"]["totalUS"] -= 1
        with self.assertRaises(ValueError):
            timing(r, b, n, d, units)
