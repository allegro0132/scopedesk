"""Independent carrier estimate and three-window image checks, no I/O."""
import unittest

try:
    import numpy as np
except ImportError:
    np = None

if np is not None:
    from tools import verify_live_prior as audit


@unittest.skipUnless(np is not None, "requires NumPy for off-line spectral verification")
class LivePriorTest(unittest.TestCase):
    def test_pilot(self):
        t = 2*np.pi*np.arange(262144)/audit.FS
        freq = 99_996_000
        self.assertAlmostEqual(audit.pilot(137 + np.sin(freq*t)), freq, delta=5)
        for bad in (np.zeros_like(t), np.sin(88e6*t), np.sin(110e6*t)):
            with self.assertRaises(ValueError):
                audit.pilot(bad)

    def test_window_agreement(self):
        i = np.arange(25_000)
        freq = 100e6
        tone = np.cos(2*np.pi*freq*i/audit.FS)
        image = np.where(i%2 == 0, 1, -1)*tone
        raw = 31 + tone + .04*image
        corrected = 30 + tone + .01*image
        gain, change = audit.projection(raw, corrected, freq)
        self.assertAlmostEqual(gain, 20*np.log10(4), places=5)
        self.assertLess(change, 1e-8)
        # A small whole-frame residual can hide an increase at the center.
        uneven = .08*np.cos(2*np.pi*i/len(i))
        for bad in (raw, raw[:-1], corrected*1.012, corrected*0.988,
                    corrected*np.nan, tone + image*uneven):
            with self.assertRaises(ValueError):
                audit.projection(raw, bad, freq)

    def test_invalid_identity(self):
        raw = bytes(audit.GROUPS*8)
        for header in (b"1 4096 0 raw\n", b"0 4096 0 prior\n", b"0 4096 0 single\n",
                       b"0 4096 0 raw", b"0 4096 0 unknown\n"):
            with self.assertRaises(ValueError):
                audit.analyze(raw, header, None, {4096: {"open": 0}})
