import unittest
from copy import deepcopy

from tests.test_live_reference import external_hit
from tools.verify_front_loop import compare, grid, panel
from tools.verify_trig_filter import bracket
from tools.verify_live_reference import _key


def device(sender=False):
    return dict(registryID=444 if sender else 111, serviceID=555 if sender else 222,
                switchID=78, controller=77, port=5 if sender else 7, bdf="8:0:0" if sender else "7:0:0")


def output(square=True, end=1, armed=True):
    start = 5_125_000 if armed else 0
    elapsed = (4_005_000 if end == 1 else 501_000) if armed else 0
    polls = (200 if end == 1 else 25) if armed else 0
    reads, writes = (104+5*(polls+int(square)), 5 if square else 2) if armed else (99, 0)
    clock = (0x10df if square else 0x10db) if armed else 0
    active, off = (start+32, start+elapsed+37) if armed else (0, 0)
    code = 1 if square else 2
    words = [0x51600130, 444, (0x4f555400 | code) << 32 | 2, end << 32, polls << 32 | 9,
             writes << 32 | reads, 1 << 32 | int(armed), 0x100000001, elapsed, clock, 0x100000001,
             0x4f555432, start, active, off]
    return dict(words=words, round=2, afterOrdinal=9, armed=armed, elapsedUS=elapsed, id=device(True),
                source="pfi1-1k" if square else "clk-out", end=["", "finished", "stop", "heartbeat"][end],
                beganUS=start, activeUS=active, offUS=off)


def trial(src, *, control=False, sender=False, event=0, pin=0):
    d = external_hit(src, 2)
    d["module"] = device(sender)
    row = d["receipts"][0]
    w = [int(v, 16) for v in row["proof"]]
    w[1] = d["module"]["registryID"]
    t = row["cycle"]
    if control:
        d.update(hits=0, records=0, seconds=4.4)
        row.update(triggered=False, signals=[], pointsPerInput=0, reads=0, waitUS=4_001_000, elapsedUS=4_220_000)
        for k in ("firstReference", "firstTDCOffsetPS", "firstSignals", "reference", "tdcOffsetPS",
                  "idleTicks", "restartTicks", "spacingNS"):
            row.pop(k, None)
        w[3] = w[11] = w[30] = 0
        w[4] = 4_220_000 << 32 | 4_001_000
        w[6:9] = [0x7d7f00b40050, 0x100000005, 0x2800000c03]
        w[12:14] = [600, 40_000_000_064]
        w[15:21] = [0]*6
        w[23], w[29] = 0x300000001, 40_000_000_000
        w[31] &= ~0xffffffff
        w[32:] = [0]*8
        t.update(observedUS=t["armedUS"]+4_001_000-20, capturedUS=4_222_000,
                 readUS=4_222_000, publishedUS=4_222_200)
    else:
        d["frontIO"].update(event=event, pin=pin)
        flags = (event & 7) << 5 | (event >> 3) << 13 | pin << 4
        if src == 1:
            d["frontIO"]["clockOut"] = True
            flags |= 256
            w[26] ^= 4 << 32
        w[28] |= flags << 32
        w[2] += 1 << 16
        row["ordinal"] = t["firstOrdinal"] = t["leaseFirst"] = t["ordinal"] = 2
        for k in ("beganUS", "armedUS", "observedUS", "capturedUS", "readUS", "publishedUS", "leaseBeganUS"):
            t[k] += 5_120_000 if sender else 5_000_000
    row["proof"] = list(map(hex, w))
    return d


def contrast(mode, observed=None, rising=True, offset=10):
    """Six complete synthetic two-segment trials, including cursor handoff."""
    docs, prior, saved = [], 0, None
    level = 1000 if mode == 1 else -750
    observed = observed or ([True, False, True] if mode == 1 else [False, True, False])
    for i in range(6):
        driven = i % 2 == 1
        hit = driven and observed[i//2]
        opt = mode if i in (2, 3) else 0
        d = trial(1, control=not hit)
        d.update(levelMV=level, programmedMV=level, rising=rising)
        d["frontIO"].update(reject=opt, clockOut=driven)
        r = d["receipts"][0]
        w = [int(h, 16) for h in r["proof"]]
        sign = 1 if rising else -1
        r.update(ordinal=i+1, activeMV=level, rearmMV=level-sign*(-50 if opt == 1 else 550))
        c = r["cycle"]
        c["firstOrdinal"] = c["ordinal"] = c["leaseFirst"] = i+1
        shift = i*5_000_000 - (5_000_000 if hit else 0)
        for key in ("beganUS", "armedUS", "observedUS", "capturedUS", "readUS", "publishedUS", "leaseBeganUS"):
            c[key] += shift
        w[2] = (w[2] >> 48 << 48) | ((i+1) << 16) | _key(0, rising, level/10)
        w[14] = prior
        w[26] = ((0x11db if driven else 0x11df) << 32) | 0x10df
        w[28] |= (opt << 34) | (int(driven) << 40)
        if saved:
            w[24] = saved[13]
            w[25] = 2 << 32 | saved[30]
        if hit:
            dt = i*50_000_000
            for k in (16, 17, 18, 32):
                w[k] += dt
            w[19] += dt << 12
            w[33] += (dt+offset) << 12
            for k in (15, 34, 35):
                w[k] += dt+offset
            w[36] += offset
            r["firstReference"] += dt
            r["reference"] += dt+offset
            r["spacingNS"] += offset*6.4
            prior = r["reference"]
        r["proof"] = list(map(hex, w))
        docs.append(d)
        saved = w
    return docs


class FrontLoop(unittest.TestCase):
    def test_both_filter_directions(self):
        for mode in (1, 2):
            for rising in (True, False):
                for bits in range(8):
                    seen = [bool(bits & 1 << i) for i in range(3)]
                    result = bracket(contrast(mode, seen, rising=rising))
                    self.assertEqual(result["rising"], rising)
                    self.assertEqual(result["contrastObserved"], bits == (5 if mode == 1 else 2))
                    self.assertFalse(result["cutoffMeasured"])
                # Valid hardware tags but wrong phase relative to 10 MHz.
                far = bracket(contrast(mode, rising=rising, offset=0))
                self.assertGreater(far["timing"]["maximumAbsResidualNS"], 5)
                self.assertFalse(far["contrastObserved"])

    def test_filter_controls(self):
        for mode in (1, 2):
            series = contrast(mode)
            for size in range(6):
                self.assertRaises(ValueError, bracket, series[:size])
            for i in range(6):
                for change in ("identity", "route", "time", "replaced", "level", "threshold"):
                    d = deepcopy(series)
                    row = d[i]["receipts"][0]
                    if change == "identity":
                        d[i]["module"]["serviceID"] += 1
                    if change == "route":
                        d[i]["frontIO"]["clockOut"] = not d[i]["frontIO"]["clockOut"]
                    if change == "time":
                        row["cycle"]["publishedUS"] += 6_000_000
                    if change == "replaced":
                        d[i] = d[(i+2) % 6]
                    if change == "level":
                        d[i]["levelMV"] += 25
                    if change == "threshold":
                        row["rearmMV"] += 1
                    with self.assertRaises(ValueError, msg=(mode, i, change)):
                        bracket(d)
            for i in range(1, 6):
                for j in (14, 24, 25):
                    d = deepcopy(series)
                    w = d[i]["receipts"][0]["proof"]
                    w[j] = hex(int(w[j], 16)^1)
                    with self.assertRaises(ValueError, msg=(mode, i, j)):
                        bracket(d)

    def test_panel(self):
        for source in (False, True):
            for end, armed in [(1, True), (2, False), (2, True), (3, True)]:
                data = output(source, end, armed)
                self.assertTrue(panel(data)["restored"])
                for i, word in enumerate(data["words"]):
                    bad = deepcopy(data)
                    bad["words"][i] ^= 1 << 58
                    self.assertRaises(ValueError, panel, bad)
            bad = output(source)
            bad["activeUS"] = bad["words"][13] = bad["beganUS"]-1
            self.assertRaises(ValueError, panel, bad)

    def test_panel_registry(self):
        d = output()
        a = dict(PCICommand=0, PanelOutputProtocol=2, PanelOutputRound=1, LiveRefOrdinal=9,
                 LiveRefVerifiedThrough=9, LiveRefInFlight=0)
        b = dict(a)
        fields = dict(Protocol=2, InFlight=0, Round=2, Ordinal=9, Failure=0, Source=1,
                      Released=1, Restored=1, Reads=1109, Writes=5, End=1, Polls=200, Clock=0x10df,
                      Echo=0, Elapsed=4_005_000, Began=d["beganUS"], Active=d["activeUS"], Off=d["offUS"])
        b.update({"PanelOutput"+k: v for k, v in fields.items()})
        self.assertTrue(panel(d, a, b)["registryChecked"])
        for k in b:
            self.assertRaises(ValueError, panel, d, a, dict(b, **{k: b[k]+1}))
        self.assertRaises(ValueError, panel, d, b, b)
        self.assertRaises(ValueError, panel, d, a, dict(b, JointRetained=1))

    def test_grid(self):
        q = grid([999994, 1000001, 2000002], 1_000_000)
        self.assertEqual((q["minCycles"], q["maxCycles"], q["maximumAbsResidualNS"]), (1, 2, 6))
        q = grid([14000.3, 15101, 60799], 100)
        self.assertEqual(q["medianSpacingNS"], 15101)
        self.assertEqual(q["maximumAbsResidualNS"], 1)
        for v in ([], [1], [float("nan")], [-1], [float("inf")], [4.2e9]):
            self.assertRaises(ValueError, grid, v, 100)

    def test_sender_and_control(self):
        src = trial(1, sender=True, event=10, pin=1)
        c = trial(1, sender=True, control=True)
        self.assertEqual(compare(src, c)["timing"]["nominalPeriodNS"], 100)
        for input_id in (2, 4):
            r, q = trial(input_id), trial(input_id, control=True)
            self.assertEqual(compare(r, q, output())["timing"]["nominalPeriodNS"], 1_000_000)
            self.assertEqual(compare(r, q, src)["sender"]["event"], 10)
            for bad in (output(False), output(True, 2), output(True, 3), trial(1, sender=True, event=10),
                        trial(1, sender=True), trial(1, event=10, pin=1)):
                self.assertRaises(ValueError, compare, r, q, bad)
            for change in (-500_000, 300_000):
                d = output()
                for i, k in enumerate(("beganUS", "activeUS", "offUS")):
                    d[k] += change
                    d["words"][12+i] += change
                self.assertRaises(ValueError, compare, r, q, d)
            for bad in (trial(3, control=True), trial(1, control=True), r):
                self.assertRaises(ValueError, compare, r, bad, src)
            stale = deepcopy(q)
            stale["module"]["serviceID"] += 1
            self.assertRaises(ValueError, compare, r, stale, src)
            data = deepcopy(r)
            data["receipts"][0]["spacingNS"] += 50
            self.assertRaises(ValueError, compare, data, q, src)
        self.assertEqual(compare(trial(3), trial(3, control=True),
                                 trial(1, sender=True, event=9))["sender"]["pin"], 0)
