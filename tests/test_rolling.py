"""Acceptance and negative tests for Live receipts and final history."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from tools.verify_rolling import check_start_idle_stop, from_module, geometry, receipt, window, throughput, PERIOD


def example(rate=4, frame=1, *, round_no=1, previous=0):
    start, count = geometry(rate, frame)
    retained = min(count, 1 << 24)
    us = int(count * PERIOD[rate] / 8000) + 1234
    version = 309 if rate == 370 else 303 if rate in (263, 270) else 300 if rate in (250, 278, 526, 588) else 296 if rate in (556, 625) else 293
    return dict(card="A", registryID="0xfeed", version=version, round=round_no, rate=rate,
                capacityBytes=1 << 24, retainedBytes=retained, acquiredBytes=count,
                firstGroup=(count-retained)//8, droppedFromHistory=count-retained,
                frames=frame, laps=count >> 28, peakOutstanding=1, maximumMasterUS=241,
                startCursor=64, previousStop=previous, finalCursor=count+4608, stopCursor=count+4672,
                elapsedUS=us, elapsedHostUS=us+500, nominalBytesPerSecond=8e9/PERIOD[rate],
                measuredBytesPerSecond=count*1e6/us, sampleIntervalNS=PERIOD[rate]/2,
                centers=[32700, 32769], restored=True,
                **(dict(backlog=dict(latestBytes=64,peakBytes=64)) if version >= 296 else {}))


def single_example(rate=4, divisor=2500, channel=1, frame=1):
    r = example(rate if rate in PERIOD else 500, frame)
    us = int(r["acquiredBytes"] * divisor / 5000) + 1234
    return dict(r, version=309, rate=rate, sampledInput=channel, elapsedUS=us, elapsedHostUS=us+500,
                sampleIntervalNS=divisor*2/5, nominalBytesPerSecond=5e9/divisor,
                measuredBytesPerSecond=r["acquiredBytes"]*1e6/us,
                backlog=dict(latestBytes=64, peakBytes=64))


class RollingAudit(unittest.TestCase):
    def test_module_levels_match_the_packed_input_and_final_page(self):
        for r, channels in [(single_example(channel=0), [0]), (single_example(1111, 9, frame=4), [1]),
                            (example(80), [0, 1]), (example(500, 4), [0, 1])]:
            samples = r["retainedBytes"] // (2 * len(channels))
            points = min(samples, 1048576 // len(channels))
            rows = [dict(input=ch, minMV=-1.2, meanMV=0.1, maxMV=1.1) for ch in channels]
            report = dict(receipt=r, inputs=rows, pointsPerInput=points, tableSHA256="b"*64)
            status = from_module(report)
            self.assertEqual(status.pop("levelPagePointsPerInput"), points)
            self.assertEqual(from_module(r), status)
            self.assertEqual(status["inputs"], channels)
            self.assertAlmostEqual(status["historySeconds"], samples * r["sampleIntervalNS"] / 1e9)
            self.assertAlmostEqual(status["nominalMSps"] * 2 * len(channels), status["nominalMBs"], places=4)
            for change in [dict(pointsPerInput=points+1), dict(tableSHA256="broken"), dict(other=True),
                           dict(inputs=rows+rows), dict(inputs=[]), dict(receipt=None)]:
                with self.assertRaises(ValueError):
                    from_module(dict(report, **change))
            for edit in [dict(input=1-channels[0]), dict(input=False), dict(maxMV=-1),
                         dict(meanMV=float("nan")), dict(minMV=float("-inf")), dict(meanMV=True)]:
                with self.assertRaises(ValueError):
                    from_module(dict(report, inputs=[dict(rows[0], **edit)] + rows[1:]))

    def test_single_selectors_and_history(self):
        rates = [(key, int(round(period*1.25))) for key, period in PERIOD.items()]
        rates += [(833, 12), (1000, 10), (1250, 8), (1111, 9)]
        for i, (rate, div) in enumerate(rates):
            for ch in (0, 1):
                with self.subTest(rate=rate, ch=ch):
                    r = single_example(rate, div, ch, 4)
                    result = receipt(r)
                    self.assertEqual(result["Method"], (0x3ee40+i if i<17 else 0x3ee80+i-17)+0x20*ch)
                    self.assertEqual(result["Ratio"], 0x1000000 | 2*div)
                    report = throughput([r])
                    self.assertEqual(report["sampledInput"], ch)
                    self.assertEqual(report["firstSample"], r["droppedFromHistory"]//2)
                    self.assertEqual(report["samplesPerChannel"], r["retainedBytes"]//2)
        for fields in [dict(version=308), dict(sampledInput=True), dict(sampledInput=None),
                       dict(sampledInput=2), dict(rate=1111), dict(nominalBytesPerSecond=4e6)]:
            with self.subTest(fields=fields), self.assertRaises(ValueError):
                receipt(dict(single_example(), **fields))
        with self.assertRaises(ValueError):
            receipt(single_example(), paired=True)
        with self.assertRaises(ValueError):
            r = single_example(1111, 9)
            del r["sampledInput"]
            receipt(r)

    def test_single_export(self):
        with TemporaryDirectory() as d:
            p = Path(d).resolve() / "single.pxlive"
            p.mkdir()
            desc = b"{'descr': '<i2', 'fortran_order': False, 'shape': (245760, 1), }"
            raw = b"\x93NUMPY\x01\x00\x76\x00" + desc.ljust(117) + b"\n" + b"\xff\x01"*245760
            (p / "A.npy").write_bytes(raw)
            index = p / "index.json"
            original = dict(arraySHA256=sha256(raw).hexdigest(), receipt=single_example(), shape=[245760, 1],
                            channels=["Pair13D2500"], file="A.npy", dtype="<i2", nominalTiming=True,
                            verifiedVoltage=False, format="PXIe-5160 rolling ADC 1")
            index.write_text(json.dumps(original))
            verified = window(p)
            self.assertEqual((verified["sampledInput"], verified["samplesPerChannel"]), (1, 245760))
            for change in [dict(shape=[122880, 2]), dict(channels=["Pair02D2500"]),
                           dict(receipt=single_example(channel=0))]:
                index.write_text(json.dumps(dict(original, **change)))
                with self.assertRaises(ValueError):
                    window(p)

    def test_dma_window(self):
        for rate, size in [(4, 1 << 20), (200, 16 << 20)]:
            r = example(rate, 3)
            dropped = r["acquiredBytes"] - size
            r.update(capacityBytes=size, retainedBytes=size, firstGroup=dropped//8, droppedFromHistory=dropped)
            receipt(r)
            with self.assertRaises(ValueError):
                receipt(dict(r, capacityBytes=size//2))

    def test_two_gib_wrap(self):
        r = example(200, 301)
        size = 1 << 31
        dropped = r["acquiredBytes"] - size
        self.assertGreater(dropped, 0)
        r.update(capacityBytes=size, retainedBytes=size, firstGroup=dropped//8, droppedFromHistory=dropped)
        self.assertEqual(receipt(r)["Bytes"], r["acquiredBytes"])
        with self.assertRaises(ValueError):
            receipt(dict(r, capacityBytes=1 << 32, retainedBytes=r["acquiredBytes"],
                         firstGroup=0, droppedFromHistory=0))

    def test_grown_history(self):
        r = example(200, 3)
        r.update(capacityBytes=32 << 20, resizeFloor=r["droppedFromHistory"])
        self.assertEqual(receipt(r)["Bytes"], r["acquiredBytes"])
        for invalid in (0, -1, True, r["resizeFloor"] + 8, r["acquiredBytes"]):
            with self.assertRaises(ValueError):
                receipt(dict(r, resizeFloor=invalid))

    def test_wraps_and_restart(self):
        for rate in PERIOD:
            block, windows = (491520, 546) if rate < 200 else (7864320, 34)
            for laps in (0, 1, 15, 16, 17, 50000):
                first = laps*(windows+3)+1
                self.assertEqual(geometry(rate, first), (laps << 28, (laps << 28)+block))
                r = example(rate, first, round_no=2, previous=1 << 34)
                self.assertEqual(receipt(r)["Bytes"], (laps << 28)+block)
                self.assertEqual(receipt(example(rate, first+windows-1))["Frames"], first+windows-1)
                for w in range(3):
                    with self.assertRaises(ValueError):
                        geometry(rate, first+windows+w)

    def test_new_rates_and_legacy_selectors(self):
        for rate, divider, method in ((667, 15, 0x3ee07), (556, 18, 0x3ee08), (625, 16, 0x3ee09),
                                      (250, 40, 0x3ee0a), (278, 36, 0x3ee0b),
                                      (526, 19, 0x3ee0c), (588, 17, 0x3ee0d),
                                      (263, 38, 0x3ee0e), (270, 37, 0x3ee0f), (370, 27, 0x3ee10)):
            sample = example(rate)
            self.assertEqual(sample["sampleIntervalNS"], divider*2/5)
            for version in range(293, 310):
                r = dict(sample, version=version)
                if version >= 296:
                    r['backlog'] = dict(latestBytes=64,peakBytes=64)
                else:
                    r.pop("backlog", None)
                if version < sample['version']:
                    with self.assertRaises(ValueError):
                        receipt(r)
                else:
                    summary = receipt(r)
                    self.assertEqual(summary["Method"], method)
                    self.assertEqual(summary["Ratio"], 0x02000000 | divider)
                    self.assertEqual(summary["Clock"], 31)
            with self.assertRaises(ValueError):
                receipt(dict(sample, sampleIntervalNS=round(PERIOD[rate])/2+.01))

    def test_live_backlog(self):
        sample = example(625)
        receipt(sample)
        with self.assertRaises(ValueError):
            receipt({k:v for k,v in sample.items() if k != "backlog"})
        for field in (None, {}, True, dict(latestBytes=-64,peakBytes=64),
                      dict(latestBytes=63,peakBytes=63),dict(latestBytes=128,peakBytes=64),
                      dict(latestBytes=True,peakBytes=64),dict(latestBytes=64,peakBytes=128),
                      dict(latestBytes=192,peakBytes=192),dict(latestBytes=0,peakBytes=1<<28)):
            with self.assertRaises(ValueError):
                receipt(dict(sample, backlog=field))
        with self.assertRaises(ValueError):
            receipt(dict(example(), backlog=sample['backlog']))
        held = example(556, frame=38)
        receipt(dict(held, backlog=dict(latestBytes=0,peakBytes=128<<20)))

    def test_live_throughput(self):
        with self.assertRaises(ValueError):
            throughput([])
        self.assertIsNone(throughput([example(4)])["pressureStop"])
        for rate in PERIOD:
            sample = example(rate, frame=38)
            row = throughput([sample])
            self.assertAlmostEqual(row["payloadMBs"], sample["measuredBytesPerSecond"]/1e6, places=5)
            self.assertEqual(row["hostMBs"], round(sample["acquiredBytes"]/sample["elapsedHostUS"], 5))
            self.assertEqual(row["round"], sample["round"])
            self.assertEqual(row["elapsedHostUS"], sample["elapsedHostUS"])
            self.assertIsNone(row["secondRound"])
            self.assertEqual(row["latestPerCard"], [sample.get("backlog", {}).get("latestBytes")])
            self.assertEqual(row["firstSample"] + row["samplesPerChannel"], sample["acquiredBytes"]//4)
        protected = example(588, frame=38)
        protected["backlog"]["peakBytes"] = 128 << 20
        self.assertTrue(throughput([protected])["pressureStop"])

    def test_idle_stop_is_terminal(self):
        key = "live-000003"
        prior = [dict(card=c, round=1, rate=4) for c in "AB"]
        request = dict(card="AB", rate=4, capacityMiB=16, durationMS=1000, export=True)
        before = dict(cards=[dict(probe=dict(ProbeVersion=300, PCICommand=0, RollingReady=1,
                          RollingRestored=1, RollingReturned=1, RollingRetained=0, RollingRound=1,
                          RollingMethod=0x3ee00, RollingStop=4453376+64*i)) for i in range(2)])
        after = deepcopy(before)
        for c in after["cards"]:
            p = c["probe"]
            p.update(RollingMethod=0x3ee20, RollingRound=2, RollingFrames=0, RollingBytes=0,
                     RollingPrevious=p["RollingStop"], RollingRaw=0, RollingStop=0, RollingHighWater=0,
                     RollingClock=0, RollingRatio=0xffffffff, RollingStage=1, RollingFailure=5, RollingIssue=0,
                     RollingErrorAt=0x20a50, RollingErrorValue=0x3c076, RollingReady=0, RollingReturned=0)
        with TemporaryDirectory() as d:
            base = Path(d).resolve()
            def check():
                return check_start_idle_stop(base, key, request, deepcopy(before), deepcopy(before), prior)
            for prefix in ("", "host-"):
                (base / (prefix + key + ".json")).write_text(json.dumps(after))
            self.assertEqual(check()["ready"], False)
            for prefix in ("", "host-"):
                path = base / (prefix + key + ".json")
                for i, card in enumerate(after["cards"]):
                    for name, value in card["probe"].items():
                        altered = deepcopy(after)
                        altered["cards"][i]["probe"][name] = value ^ 1
                        path.write_text(json.dumps(altered))
                        with self.assertRaises(ValueError):
                            check()
                    path.write_text(json.dumps(after))
            self.assertTrue(check()["stoppedBeforeSetup"])
            for suffix in (".pxlive", "-closed.json"):
                (base / (key + suffix)).touch()
                with self.assertRaises(ValueError):
                    check()
                (base / (key + suffix)).unlink()

    def test_inconsistent(self):
        r = example(667, frame=37*17+1)
        for key, value in dict(restored=1, frames=1, laps=1, acquiredBytes=r["acquiredBytes"] % 2**32,
                               retainedBytes=r["retainedBytes"]-8, peakOutstanding=5,
                               finalCursor=r["acquiredBytes"]+4096,
                               droppedFromHistory=0, firstGroup=0, rate=500, centers=[32768, True],
                               previousStop=8, startCursor=1, stopCursor=1 << 34,
                               version=292, maximumMasterUS=250000, sampleIntervalNS=8,
                               elapsedUS=0, measuredBytesPerSecond=float("inf")).items():
            with self.subTest(key=key), self.assertRaises(ValueError):
                receipt(dict(r, **{key: value}))

    def test_export(self):
        with TemporaryDirectory() as d:
            p = Path(d).resolve() / "history.pxlive"
            p.mkdir()
            data = p / "A.npy"
            desc = b"{'descr': '<i2', 'fortran_order': False, 'shape': (122880, 2), }"
            header = b"\x93NUMPY\x01\x00\x76\x00" + desc.ljust(117) + b"\n"
            raw = header + (b"\x00\xfe\xff\x01"*122880)
            data.write_bytes(raw)
            index = p / "index.json"
            original = dict(arraySHA256=sha256(raw).hexdigest(), receipt=example(), shape=[122880, 2],
                            channels=["Pair02D2500", "Pair13D2500"], file="A.npy", dtype="<i2",
                            nominalTiming=True, verifiedVoltage=False, format="PXIe-5160 rolling ADC 1")
            index.write_text(json.dumps(original))
            self.assertEqual(window(p)["minCode"], -512)
            for change in [dict(shape=[2, 122880]), dict(verifiedVoltage=True), dict(file="../A.npy"),
                           dict(arraySHA256="e"*64), dict(channels=original["channels"][::-1])]:
                index.write_text(json.dumps(dict(original, **change)))
                with self.assertRaises(ValueError):
                    window(p)
            for wrong in [raw[:-2], raw[:-2] + b"\x00\x02", raw[:1] + b"z" + raw[2:]]:
                data.write_bytes(wrong)
                index.write_text(json.dumps(dict(original, arraySHA256=sha256(wrong).hexdigest())))
                with self.assertRaises(ValueError):
                    window(p)
