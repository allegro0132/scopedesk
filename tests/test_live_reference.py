"""Offline checks for diagnostic and passive Live REF receipts."""

import base64
from copy import deepcopy
from itertools import permutations
import struct
import unittest

from tools.verify_live_reference import decode, quiet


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


class TestLiveReference(unittest.TestCase):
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
