import copy
import struct
import unittest

from tools import verify_probe_burst as burst
from tools.probe_waveform import samples, transitions
from tools import verify_ring as ring


def sample():
    pulse = dict(round=1, echo=0, startUS=100000, stopUS=164000, checks=36)
    summary = [0]*16
    summary[0] = 652 | (652 << 32)
    summary[3] = 500 | (1 << 32)
    summary[8] = summary[15] = 5 | (0xc03 << 32)
    summary[10] = 1024
    summary[11] = 652
    return dict(probeVersion=291, seconds=1, summary=summary,
                front=dict(fields=dict(RingFrontKey=10000), pfi1=pulse))


class Gated(unittest.TestCase):
    def test_bounded_receipt(self):
        x = sample()
        fields = ring.probe_fields(x)
        self.assertEqual((fields["PFI1Writes"], fields["PFI1Reads"]), (5, 148))
        self.assertEqual(burst.starts(x["front"]["pfi1"]), [100000, 267500, 435000])
        for key, value in (("echo", 0x133), ("round", 2), ("round", True),
                           ("checks", 4), ("checks", 37), ("checks", 5.5),
                           ("startUS", 97999), ("stopUS", 163999), ("stopUS", 200000),
                           ("unknown", 0)):
            y = copy.deepcopy(x)
            y["front"]["pfi1"][key] = value
            with self.assertRaises(ValueError):
                ring.probe_fields(y)
        for i in (0, 3, 8, 10, 11, 15):
            y = copy.deepcopy(x)
            y["summary"][i] ^= 1 << 32 if i in (8, 15) else 1
            with self.assertRaises(ValueError):
                ring.probe_fields(y)
        for bad in (dict(seconds=4), dict(probeVersion=290), dict(pairedArm={}), dict(stimulus={})):
            with self.assertRaises(ValueError):
                ring.probe_fields(x | bad)
        for bad in (dict(RingFrontKey=1000), dict(RingFrontEdgeTag=1), dict(RingFrontGate=1)):
            y = copy.deepcopy(x)
            y["front"]["fields"].update(bad)
            with self.assertRaises(ValueError):
                ring.probe_fields(y)

    def test_full_record_edges(self):
        # Five complete high-low periods and an interrupted last high.
        baseline = [-1] * 10
        signal = baseline + ([88]*5+[-1]*5)*5 + [88]*3 + baseline
        t = transitions(signal, -1, 88)
        self.assertEqual(t["fullCycles"], 5)
        self.assertEqual(t["risingGroups"], [10,20,30,40,50,60])
        self.assertEqual(t["periodGroups"], [10,10])
        self.assertEqual(t["highGroups"], [5,5])
        self.assertEqual(t["duty"], 0.5)
        self.assertEqual(t["finalHighGroups"], 3)
        for partial in (baseline, signal[:12], signal[10:], signal[:-10], signal[:20]):
            with self.assertRaises(ValueError):
                transitions(partial, -1, 88)
        for lo, hi in [(-513, 0), (0, 512), (0, 15), (88, -1)]:
            with self.assertRaises(ValueError):
                transitions(signal, lo, hi)

    def test_adc_sign_and_column_order(self):
        raw = struct.pack("<4h", -512 << 6, -1 << 6, 0, 511 << 6)*7
        for index, code in enumerate([-512, -1, 0, 511]):
            self.assertEqual(list(samples(raw, index)), [code]*7)

    def test_windows_and_persistent_noise(self):
        x = sample()["front"]["pfi1"]
        high = 330 << 6
        quiet = struct.pack("<4h", 0, 0, 0, high)*1250 + bytes(8*1250)
        active = struct.pack("<4h", high, 0, high, high)*1250 + bytes(8*1250)
        data = (quiet*100 + active*64 + quiet*60).ljust(burst.RETAINED, b"\x00")
        result = burst.measure(x, data)
        self.assertEqual(result["active"]["candidateLanes"], [0, 2, 3])
        self.assertEqual(result["matchedLanes"], [0, 2])
        self.assertEqual(result["before"]["candidateLanes"], [3])
        self.assertEqual(result["after"]["candidateLanes"], [3])
        self.assertFalse(result["voltageVerified"])
        self.assertFalse(result["inputMappingVerified"])
        with self.assertRaises(ValueError):
            burst.measure(x, data[:-8])


if __name__ == "__main__":
    unittest.main()
