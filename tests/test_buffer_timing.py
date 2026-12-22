"""Buffer timing never credits a bus-master interval as a complete acquisition."""
import unittest

from tools.verify_buffer import timing, SHORT, LONG, TOTAL, large


def fixture(short_wrap=0, long_wrap=0):
    n = 1378 + short_wrap + long_wrap
    transfers = [(SHORT if i < 2 + short_wrap else LONG, 100 + i, 52 + i % 11)
                 for i in range(n)]
    summary = dict(physicalReads=n, totalMasterUS=sum(m for _, _, m in transfers),
                   longestMasterUS=62, retainedBytes=TOTAL*2, splitWindows=n-1378, anchors=2)
    return summary, transfers


class BufferTiming(unittest.TestCase):
    def test_intervals_and_wraps(self):
        for short_wrap in range(3):
            for long_wrap in range(5):
                summary, reads = fixture(short_wrap, long_wrap)
                result = timing(summary, reads)
                n = len(reads)
                driver = (n+199)*n//2
                self.assertNotIn("commandNS", result)
                self.assertNotIn("commandRetainedBps", result)
                self.assertEqual(result["totalDriverUS"], driver)
                self.assertEqual(result["masterUS"] + result["otherDriverUS"], driver)
                self.assertEqual(result["peakDriverUS"], n+99)
                self.assertEqual(result["medianDriverUS"], 99+(n+1)//2)
                self.assertEqual(result["p95DriverUS"], 99+(95*n+99)//100)
                self.assertEqual(result["witnessReads"], 2+short_wrap)
                self.assertEqual(result["driverOnlyRetainedBps"], 42238976*1_000_000//driver)
                extra = 417280 + short_wrap*16640 + long_wrap*30976
                self.assertEqual(result["duplicateAndPaddingBytes"], extra)
                self.assertEqual(result["dmaBytes"], result["retainedBytes"]+extra)
                result = timing(summary, reads, command_ns=4_000_000_000)
                self.assertEqual(result["commandRetainedBps"], 10559744)

    def test_completed_slot_geometry(self):
        rows = [(SHORT, 1200, 420)] + [(491776, 2350, 961)]*43
        rows *= 2
        summary = dict(physicalReads=88, totalMasterUS=sum(x[2] for x in rows), longestMasterUS=961,
                       splitWindows=0, retainedBytes=2*TOTAL, anchors=2)
        result = timing(summary, rows)
        self.assertEqual(result["dmaBytes"], 42_326_016)
        self.assertEqual(result["duplicateAndPaddingBytes"], 87_040)
        self.assertEqual(result["medianDriverUS"], 2350)
        for pos, size in [(0, 491776), (2, SHORT), (44, 491776), (45, LONG)]:
            bad = rows.copy()
            bad[pos] = (size, *bad[pos][1:])
            with self.assertRaises(ValueError):
                timing(summary, bad)
        for mask in range(4):
            key = 0x83e8 | mask << 26
            self.assertTrue(large.selected(282, key, 2))
            for args in ((281, key, 2), (282, key, 4), (282, key | 1 << 24, 2),
                         (282, key | 1 << 16, 2), (282, key & 0x7fff, 2)):
                self.assertFalse(large.selected(*args))

    def test_three_reads_plus_reference(self):
        rows = ([(SHORT, 1200, 420)] + [(7040256, 12600, 9444)]*3)*2
        summary = dict(physicalReads=8, totalMasterUS=sum(x[2] for x in rows), longestMasterUS=9444,
                       splitWindows=0, retainedBytes=2*TOTAL, anchors=2)
        result = timing(summary, rows)
        self.assertEqual(result["dmaBytes"], 42_274_816)
        self.assertEqual(result["duplicateAndPaddingBytes"], 35_840)
        self.assertEqual(large.body_bytes(8), 42_278_400)
        self.assertEqual(large.body_bytes(88), 88*500864)
        self.assertTrue(large.counts(2, 8, 288))
        self.assertTrue(large.counts(2, 88, 287))
        self.assertFalse(large.counts(2, 8, 287))
        self.assertFalse(large.counts(2, 88, 288))
        self.assertEqual(large.frames(2, 288), 8)
        self.assertEqual(large.pages(2, 288), 8)
        for pos, size in [(0, 7040256), (1, 491776), (4, 7864576), (5, SHORT), (7, 7040000)]:
            bad = rows.copy()
            bad[pos] = (size, *bad[pos][1:])
            with self.assertRaises(ValueError):
                timing(summary, bad)
        bad = rows.copy()
        bad[3], bad[4] = bad[4], bad[3]
        with self.assertRaises(ValueError):
            timing(summary, bad)

    def test_reject_bad_measurements(self):
        summary, reads = fixture(1, 2)
        driver = sum(x[1] for x in reads)
        for ns in (0, -1, False, 2e9, driver*1000, 1 << 63):
            with self.assertRaises(ValueError):
                timing(summary, reads, command_ns=ns)
        for key, value in summary.items():
            for wrong in (value+1, float(value), True):
                with self.assertRaises(ValueError):
                    timing({**summary, key: wrong}, reads)
        for row in [(SHORT, 100, 0), (SHORT, 10, 52), (SHORT, 1 << 32, 52),
                    (SHORT, 100, 52.0), (SHORT, 100.0, 52), (1, 100, 52), (SHORT, 50100, 50000)]:
            with self.assertRaises(ValueError):
                timing(summary, [row]+reads[1:])
        with self.assertRaises(ValueError):
            timing(summary, reads[1:])
        for short_wrap, long_wrap in ((3, 0), (1, 5), (-1, 2), (2, -1), (2, 5)):
            with self.assertRaises(ValueError):
                timing(*fixture(short_wrap, long_wrap))


if __name__ == "__main__":
    unittest.main()
