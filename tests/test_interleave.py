"""Independent FIR model, optional NumPy dependency. No device access."""
from copy import deepcopy
import unittest

try:
    import numpy as np
except ImportError:
    np = None

if np is not None:
    from tools import verify_interleave as check


@unittest.skipUnless(np is not None, "requires NumPy for off-line spectral verification")
class InterleaveTest(unittest.TestCase):
    def test_open_pickup(self):
        p = check.pulse_checker()
        t = np.arange(1_250_000)*(2*np.pi/1_250_000)
        data = np.empty((4, 2*len(t)))
        for i in range(4):
            data[i] = np.tile(100 - i + i*np.cos(t+i) + .5*np.sin(t*3), 2)
        result = p.open_pickup(data)
        np.testing.assert_allclose(result["peak1kHzCode"], np.arange(4), atol=1e-10)
        np.testing.assert_allclose(result["rmsACCode"], np.sqrt((np.arange(4)**2+.25)/2))
        for bad in (data[:, 1:], data[:3]):
            with self.assertRaises(ValueError):
                p.open_pickup(bad)

    def test_pfi_partial_cycles(self):
        # A nominal 2.112 ms record can have only four usable transitions.
        # Use the opposite initial polarity, a negative B delay and a small
        # difference between high and low times. Never assume five edges.
        p = check.pulse_checker()
        count = 2639936
        start = 325000
        raw = np.empty((2*count, 2), dtype=np.int16)
        grid = np.arange(count)
        for i, (base, amplitude, skew) in enumerate(((115, 300, -5), (117, 302, 405),
                                                    (2, 296, -1534), (3, 295, -1146))):
            phase = (grid-start+1250000) % 1250000
            y = raw[i % 2::2, i//2]
            y[:] = base + amplitude*(phase >= 625125)
            for j in range(4):
                edge = start + j*625000 + (j % 2)*125
                t = np.arange(-40, 41)*800 + skew
                value = .5 + (.5 if j % 2 else -.5)*np.tanh(t/1550)
                y[edge-40:edge+41] = base + np.rint(amplitude*value)
        row = p.read(raw)
        self.assertEqual(len(row["edges"]), 4)
        self.assertFalse(row["edges"][0]["rising"])
        self.assertAlmostEqual(row["periodGroups"], 1250000)
        summary = p.pulse_summary(row)
        self.assertAlmostEqual(summary["frequencyHz"], 1000)
        self.assertAlmostEqual(summary["dutyPercent"], 49.99, places=3)
        np.testing.assert_allclose(summary["plateauSteps"], [301, 295.5], atol=.03)
        for group in (-1, 0, 7):
            for ticks in (-1, 0, 1):
                origin = (ticks*8-group)*800
                shift = p.timing_summary(dict(relativePS=origin+1611.5), group, ticks)
                self.assertEqual(shift, dict(windowOriginPS=origin, delayFromReferencePS=1611.5,
                                             samplePhaseBeforePS=11.5))
        for g, d in ((-2, 0), (8, 0), (1, -2), (0, 2)):
            with self.assertRaises(ValueError):
                p.timing_summary(row, g, d)
        self.assertLess(abs(row["relativePS"]+1540), 12)
        for idx, target in enumerate((10, -12)):
            self.assertLess(abs(row["pairs"][idx]["skewPS"]-target), 10)
        first = p.inspect_segment(raw, -1, 1)
        self.assertNotIn("issue", first)
        self.assertEqual(first["windowOriginPS"], 7200)
        self.assertTrue(all(lane["railHits"] == 0 for lane in first["lanes"]))
        for faulty in (np.roll(raw[:, 1], 500), raw[:, 0]*0):
            bad = p.inspect_segment(np.column_stack((raw[:, 0], faulty)), 0, 0)
            self.assertNotIn("samplePhaseBeforePS", bad)
            self.assertTrue("issue" in bad or all("issue" in lane for lane in bad["lanes"][2:]))
            with self.assertRaises(ValueError):
                p.read(np.column_stack((raw[:, 0], faulty)))
        raw[77, 1] = 511
        clipped = p.inspect_segment(raw, 0, 0)
        self.assertEqual(clipped["lanes"][3]["issue"], "ADC rail")
        self.assertEqual(clipped["lanes"][3]["railHits"], 1)
        self.assertNotIn("samplePhaseBeforePS", clipped)
        with self.assertRaisesRegex(ValueError, "clipping"):
            p.read(raw)

    def test_training_dc_gain_and_skew(self):
        # Positive-frequency cross-spectra on the two halves of each
        # woven channel. No ADC data from a target segment is involved.
        from unittest.mock import patch
        raw = np.array([[1., 7.], [3., 10.], [2., 5.], [4., 8.]])
        pairs = [dict(oddMinusEvenCode=2., oddOverEven=.94, skewPS=-21.),
                 dict(oddMinusEvenCode=3., oddOverEven=1.04, skewPS=11.)]
        report = dict(centers=[2.5, 7.5], corrections=pairs)
        def tone(column, hz, fs):
            index = int(column[0, 0] == 7)
            np.testing.assert_array_equal(column, raw[:, index].reshape(-1, 2))
            self.assertEqual(fs, 1.25e9)
            return dict(phaseDeg=360*hz*(400+pairs[index]["skewPS"])*1e-12,
                        peakCode=[20, 20*pairs[index]["oddOverEven"]])
        with patch.object(check, "spectrum", tone):
            x = check.fundamental_training([raw, raw], report, 100e6)
            for k in range(2):
                self.assertAlmostEqual(x[k]["independentlyEstimatedRatio"], pairs[k]["oddOverEven"])
                self.assertAlmostEqual(x[k]["independentlyEstimatedSkewPS"], pairs[k]["skewPS"])
                self.assertEqual(x[k]["oddMinusEvenCode"], pairs[k]["oddMinusEvenCode"])
                self.assertEqual(x[k]["centerCode"], report["centers"][k])
            for key in ("oddMinusEvenCode", "oddOverEven", "skewPS", "center"):
                bad = deepcopy(report)
                if key == "center":
                    bad["centers"][0] += .005
                else:
                    bad["corrections"][1][key] += 12.
                with self.assertRaises(ValueError):
                    check.fundamental_training([raw, raw], bad, 100e6)
            for bad in (raw+513, raw-523, raw[:3], raw[:, :1]):
                with self.assertRaises(ValueError):
                    check.fundamental_training([raw, bad], report, 100e6)

    def test_reference_delay_uses_reference_epoch_and_circular_phase(self):
        from unittest.mock import patch
        # Both ADC pairs straddle the phase wrap. An extra tick of
        # receiver time and seven sample groups add exactly 800 ps.
        ref = dict(calibrationHz=100e6, clockEpoch=-32, cycleBranch=1, delayPS=15000.)
        timing = [(0, .25, -32), (7, .875, -31), (0, .1, -32), (4, .1, -32)]
        records = [np.zeros((4, 2))]*2
        def verify(fit):
            angles = [179.9, -179.9, -151.4, -151.]
            with patch.object(check, "spectrum", side_effect=[dict(phaseDeg=a) for a in angles]):
                return check.paired_delay(records, timing, fit)
        self.assertAlmostEqual(verify(ref)["differencePS"], 0.)
        for key, value in (("delayPS", 15018.), ("clockEpoch", -33), ("cycleBranch", True)):
            with self.assertRaises(ValueError):
                verify(dict(ref, **{key:value}))

    def test_pilot_holdout_is_independent(self):
        segments = [dict(segment=k, groups=42) for k in range(1, 5)]
        item = dict(referenceSHA256="a", fileSHA256="a", alignment=dict(calibrationHz=1e8),
                    segments=segments, referenceHoldout=deepcopy(segments[2:]))
        check.check_reference_holdout(item, 2, None)
        item["referenceHoldout"][1]["groups"] += 1
        with self.assertRaises(ValueError):
            check.check_reference_holdout(item, 2, None)
        item.update(fileSHA256="b", alignment=dict(calibrationHz=1e8, delayPS=0., clockEpoch=5))
        item["referenceHoldout"][0].update(appliedDelayPS=0.,
                timing=dict(receiverGroup=0, senderGroup=0, tickDelta=5))
        with self.assertRaisesRegex(ValueError, "holdout timing"):
            check.check_reference_holdout(item, 2, lambda _: np.zeros((32, 2)), [(1, 0., 5)]*4)

    def test_pilot_shifts_from_packed_adc_data(self):
        # Exercise the independent clock check at its full 32 FFT windows
        # per ADC. Only replace the counter parser, which needs a complete
        # DMA file. Off-path inputs hit both rails to catch a swapped lane.
        from unittest.mock import patch
        n = 32 * 65536
        hz, epoch = 99_996_700., -1735
        timing = [(0, .125, epoch), (-1, .5, epoch), (7, 0., epoch+1), (3, .375, epoch)]
        angle = np.arange(n) * (2 * np.pi * hz * 8e-10)
        def pack(receiver, shift, amp):
            data = np.empty((n, 4), dtype="<i2")
            target = data[:, 2:] if receiver else data[:, :2]
            unused = data[:, :2] if receiver else data[:, 2:]
            unused[:, 0] = -512
            unused[:, 1] = 511
            for parity in (0, 1):
                sign = 2*parity - 1
                dt = 400*parity + shift + sign*(-4 if receiver else 3)
                a = amp*(1+sign*.03)
                target[:, parity] = np.rint(a*np.sin(angle+2*np.pi*hz*1e-12*dt)+sign)
            data <<= 6
            return data.tobytes()
        def proof(offset):
            return dict(observations=[dict(epoch=epoch, hz=hz, segmentsPS=[offset]*4)])
        with patch.object(check, "geometry", return_value=timing):
            a = pack(False, 0., 49.)
            b = pack(True, 0., 42.)
            idle = [pack(False, 0., 0.)]*4 + [pack(True, 0., 0.)]*4
            self.assertTrue(check.pilot_fft(None, None, idle, dict(observations=[]))["openInputs"])
            with self.assertRaisesRegex(ValueError, "tone in open"):
                check.pilot_fft(None, None, [a]*4+[b]*4, dict(observations=[]))
            # Cross one reference period during the 100 ps dither, then
            # check the measured correction on a newly quantized pilot.
            from tools.verify_clock_session import fft_response
            estimates, observations = [], []
            shifted = 4996. + 100. - 1e12/hz
            for offset in (4996., shifted, -4800.):
                frames = [a]*4 + [pack(True, offset + ((delta-epoch)*8-g)*800, 42.)
                                  for g, _, delta in timing]
                reading = check.pilot_fft(None, None, frames, proof(offset))
                self.assertLess(reading["peakErrorPS"], .1)
                self.assertLess(abs(reading["residualPS"] - ((offset+200) % 400-200)), .1)
                self.assertGreater(reading["minCoherence"], .999)
                with self.assertRaisesRegex(ValueError, "FFT disagrees"):
                    check.pilot_fft(None, None, frames, proof(offset+100))
                estimates.append(reading)
                observations.append(dict(hz=hz, epoch=epoch))
                del frames
            # The independent return is a read-only diagnostic. In particular
            # do not fold a complete sample of drift into the clock verdict.
            info = dict(referenceTicks=[[130, 190, 210, 239]])
            original = deepcopy(estimates[-1])
            for motion in (4., 48., 401., 4999.999):
                frames = [a]*4 + [pack(True, -4800. + motion + ((d-epoch)*8-g)*800, 42.)
                                  for g, _, d in timing]
                after = check.return_phase(None, info, frames, observations[-1], original, 100)
                self.assertEqual(after["elapsedTicks"], [30, 90, 110, 139])
                self.assertLess(abs(after["meanChangePS"]-motion), .1)
                self.assertLess(after["maxScatterPS"], .1)
                self.assertLess(after["maxCarrierOffsetHz"], 10)
                self.assertLess(max(after["localRMSPS"]), 1.)
                self.assertEqual(after["withinFractionalLimits"], motion in (4., 401.))
            self.assertEqual(original, estimates[-1])
            for error, ticks, offset, delta in (("timing", 131, 0., 0),
                                                 ("epoch", 100, 0., 3),
                                                 ("carrier", 100, 15000., 0)):
                with self.assertRaisesRegex(ValueError, error):
                    check.return_phase(None, info, frames, dict(epoch=epoch+delta, hz=hz+offset), original, ticks)
            with self.assertRaisesRegex(ValueError, "unstable return"):
                check.return_phase(None, info, idle, observations[-1], original, 100)
            del frames
            commands = []
            code = 21152
            for n, request in enumerate((100000, round((-4800-shifted)*1000)), 2):
                prior = code
                code += round(request*1000/17217)
                commands.append(dict(card="B", step=n, prior=prior, code=code, requestedFS=request, stepAS=17217))
            comparison = fft_response(observations, estimates, commands)
            self.assertTrue(comparison["verified"])
            self.assertEqual(comparison["direction"], 1)
            for row in comparison["steps"]:
                self.assertLess(abs(row["errorPS"]), .1)

    def test_relative_phase_trace(self):
        hz = 99.9967e6
        groups = 8192*131+42
        i = np.arange(2*groups)
        # Phase steps straddle ±pi. A deliberate one-block offset plus a
        # centered partial block tests which 128 of 131 blocks were used.
        w = 8*8192
        seconds = i*4e-10
        first = 8192+21
        u = (i/2-first-w*8)/(w*15)
        odd = np.where(i%2 == 0, -1., 1.)
        def source(slope, common=0):
            a = 2*np.pi*hz*(seconds+(u*common-20*odd)*1e-12)
            b = 2*np.pi*hz*(seconds+(u*(slope+common)+20*odd)*1e-12)
            return np.stack((np.sin(a)+7, -np.sin(b)-5), axis=1)
        for slope in (-40., -12., 0., 24., 40.):
            raw = source(slope, 31.)
            trace = check.phase_trace(raw, hz)
            self.assertEqual(trace["firstGroup"], first)
            self.assertEqual(trace["groupsPerWindow"], w)
            self.assertAlmostEqual(trace["fitChangePS"], slope, places=4)
            self.assertEqual(check.steady_trace(trace), abs(slope) < 30)
            self.assertGreater(trace["minCoherence"], .9999)
            self.assertEqual(len(trace["deviationPS"]), 16)
        self.assertIsNone(check.phase_trace(source(0.)[:128*8192*2-2], hz))
        raw = source(10.)
        raw[2*(first+w*5):2*(first+w*6), 1] = 8
        self.assertIsNone(check.phase_trace(raw, hz))
        self.assertFalse(check.steady_trace(None))
        for d in (raw[:, 0], raw[:1], raw[:, :1]):
            with self.assertRaises(ValueError):
                check.phase_trace(d, hz)

    def test_phase_trace_evidence(self):
        hz = 1e8
        groups = 8192*128
        phase = 2*np.pi*hz*4e-10*np.arange(groups*2)
        other = phase.copy()
        other[groups:groups+2*8192*8] += 2*np.pi*hz*150e-12
        raw = np.stack([np.cos(phase)*3, np.sin(other)*2], axis=1)
        after = raw.astype(np.float32)
        trace = check.phase_trace(raw, hz)
        self.assertGreater(trace["peakPS"], 136)
        self.assertFalse(check.steady_trace(trace))
        evidence = dict(hz=hz, groups=groups, phaseTrace=trace)
        row = dict(before=evidence, after=evidence)
        self.assertEqual(len(check.check_trace(row, raw, after, hz)), 2)
        for k, v in trace.items():
            wrong = deepcopy(row)
            if isinstance(v, list):
                wrong["before"]["phaseTrace"][k][-1] += .1
            else:
                wrong["before"]["phaseTrace"][k] += .1
            with self.assertRaises(ValueError):
                check.check_trace(wrong, raw, after, hz)
        with self.assertRaises(ValueError):
            check.check_trace(dict(before=evidence, after=dict(groups=groups, hz=hz)), raw, after, hz)

    def test_probe_reversal(self):
        phases = [-174.3, -174.1, -174.1, -174.3]
        forward = check.direction("f", phases)
        reverse = check.direction("r", [-173.5, -173.9, -173.9, -173.9])
        result = check.reversal(forward, reverse, "s", [0.05, -.08], 1e8)
        self.assertAlmostEqual(result["commonPS"], 166.6667, places=3)
        self.assertAlmostEqual(result["conditionalForwardDeg"], 179.8, places=5)
        self.assertTrue(result["outsideObservedSpread"])
        check.check_comparison(deepcopy(result), result)
        for name in ("commonPS", "commonDeg", "conditionalForwardDeg", "applied",
                     "referenceSHA256", "ambiguityDeg", "closureDeg", "wiringVerified"):
            changed = deepcopy(result)
            changed[name] = True if changed[name] is False else None
            with self.assertRaises(ValueError):
                check.check_comparison(changed, result)
        for name in ("forward", "reverse"):
            for field in ("fileSHA256", "meanDeg", "spreadDeg", "segmentsDeg"):
                changed = deepcopy(result)
                changed[name][field] = 0
                with self.assertRaises(ValueError):
                    check.check_comparison(changed, result)
        for center in (-180.0, -179.98, -35.0, 0, 70.0, 179.98):
            for b in (-8.0, 0.0, 17.0):
                def circular(a):
                    return [(a + v + 180) % 360 - 180 for v in (.15, .01, -.01, -.15)]
                p = check.direction("a", circular(center+b))
                q = check.direction("b", circular(b-center))
                r = check.reversal(p, q, "c", [.01, .1], 1e8)
                self.assertAlmostEqual(r["commonDeg"], b)
                self.assertAlmostEqual((r["conditionalForwardDeg"]-center+180) % 360-180, 0)
                self.assertEqual(r["outsideObservedSpread"], b != 0)
        for p in ([], phases[:3], [5, 5, 5, 8], [0, 0, 0, np.nan], [0, 0, 0, 360]):
            with self.assertRaises(ValueError):
                check.direction("a", p)
        for a, b, ref in ((90, 89.9, "s"), (0, 0, "a")):
            with self.assertRaises(ValueError):
                check.reversal(check.direction("a", [a]*4), check.direction("b", [b]*4),
                               ref, [.08, .1], 1e8)

    def test_native_fft_receipt(self):
        expected = dict(peakCode=[1.34, .91], imageDBc=[-58.2, -66.1], coherence=.998, phaseDeg=-167.25)
        item = dict(expected, blocks=80)
        check.check_spectrum(item, expected, 5279880)
        for k, v in dict(peakCode=[1.34, .94], imageDBc=[-58.2, -80], coherence=1.1, phaseDeg=167.25,
                         blocks=79, mode="fft", parsed=True).items():
            with self.assertRaises(ValueError):
                check.check_spectrum(dict(item, **{k:v}), expected, 5279880)
        for value in [None, {}, dict(item, peakCode=[True, .91]), dict(item, imageDBc=[-58.2,float("nan")])]:
            with self.assertRaises(ValueError):
                check.check_spectrum(value, expected, 5279880)
        record = dict(format="SD200-FIR-1", report=dict(format="ScopeDesk.Interleave.1",
                      spectralMethod="Blackman-65536-7",segments=[dict(before={},after={},spectrum={})]))
        check.validate_band(record)
        del record["report"]["segments"][0]["spectrum"]
        with self.assertRaises(ValueError):
            check.validate_band(record)
        del record["report"]["spectralMethod"]
        check.validate_band(record)

    def test_dc_and_phasors(self):
        j = np.arange(-40, 41)
        for f in (50e6, 99.9964e6, 166e6):
            for side in (-1, 1):
                g, t = .995, .75
                gain = g**(side*.5)
                high = dict(hz=f*3.00004, oddOverEven=.999, skewPS=-.25)
                for frac in (-.5, -.12, .11, .5):
                    taps = np.sinc(j - frac) * np.blackman(81)
                    taps /= taps.sum()
                    new = check.distortion_response(taps, gain, f, high, g, t, side, frac)
                    self.assertLess(abs(new.sum()-1), 1e-12)
                    self.assertLess(abs((new-taps) @ np.exp(2j*np.pi*f*j/1.25e9)), 1e-12)
                    phase = 2*np.pi*high["hz"]/1.25e9
                    want = (.999/g)**(side*.5) * np.exp(1j*phase*(frac-side/1600))
                    self.assertLess(abs(new @ np.exp(1j*phase*j)-want), 1e-12)
                    self.assertLess(np.linalg.norm(new-taps, ord=1)*gain, .05)

    def test_missing_band_or_invalid_parameters(self):
        pair = dict(oddOverEven=1., skewPS=0., oddMinusEvenCode=0.)
        band = dict(fundamentalHz=100e6, frequencyHz=300e6, pairs=[pair.copy()])
        item = dict(format="SD200-FIR-2", report=dict(
            format="ScopeDesk.Interleave.2", segments=[], corrections=[pair],
            referenceHz=100e6, thirdHarmonic=band, referenceHoldout=[]))
        check.validate_band(item)
        for updates in (dict(fundamentalHz=99e6), dict(frequencyHz=299e6), dict(pairs=[]),
                        dict(pairs=[dict(pair, skewPS=-5)]), dict(pairs=[dict(pair, oddOverEven=.9)])):
            copy = deepcopy(item)
            copy["report"]["thirdHarmonic"].update(updates)
            with self.assertRaises(ValueError):
                check.validate_band(copy)
        for key in ("format", "report"):
            copy = deepcopy(item)
            if key == "format":
                copy[key] = "SD200-FIR-1"
            else:
                del copy[key]["thirdHarmonic"]
            with self.assertRaises(ValueError):
                check.validate_band(copy)

    def test_bounded_fifth(self):
        primary = dict(oddOverEven=.996,skewPS=.8)
        fifth = dict(frequencyHz=499.99e6,pairs=[dict(oddOverEven=1.015,skewPS=-26.)])
        band = dict(fundamentalHz=99.998e6,frequencyHz=299.994e6,fifth=fifth)
        high = dict(oddOverEven=.999,skewPS=-.1,hz=band["frequencyHz"])
        j = np.arange(-40,41)
        for side in (-1,1):
            gain = primary["oddOverEven"]**(side/2)
            frac = side*.3
            taps = np.sinc(j-frac)*np.blackman(81)
            taps /= taps.sum()
            third = check.distortion_response(taps,gain,band["fundamentalHz"],high,.996,.8,side,frac)
            y,share = check.fifth_response(taps,third,gain,band,0,side,frac,primary)
            self.assertTrue(.75 <= share < 1)
            self.assertAlmostEqual(sum(abs(y-taps))*gain,.04999,places=12)
            for hz in [0,band["fundamentalHz"],band["frequencyHz"]]:
                self.assertLess(abs((y-third) @ np.exp(2j*np.pi*hz*j/1.25e9)),1e-12)
            bad=deepcopy(band)
            bad["fifth"]["pairs"][0]["skewPS"]=-57
            with self.assertRaises(ValueError):
                check.fifth_response(taps,third,gain,bad,0,side,frac,primary)

    def test_fifth_metadata_and_holdout(self):
        p = dict(oddOverEven=1.,skewPS=0.,oddMinusEvenCode=0.)
        band = dict(fundamentalHz=100e6,frequencyHz=300e6,pairs=[p],fifth=dict(frequencyHz=500e6,pairs=[p]))
        third = dict(hz=300e6,peakCodes=[5.,5.],imageBeforeDBc=[-53],imageAfterDBc=[-65],spectrum={})
        fifth = dict(hz=500e6,peakCodes=[1.2,1.1],imageBeforeDBc=[-27],imageAfterDBc=[-45],spectrum={})
        row = dict(before=dict(hz=100e6,peaksCode=[50,50]),after={},spectrum={},third=third,
                   fifth=fifth,fifthShares=[.9,.9])
        x = dict(format="SD200-FIR-3",report=dict(format="ScopeDesk.Interleave.3",segments=[],
                 spectralMethod="Blackman-65536-7",thirdHarmonic=band,corrections=[p],referenceHz=100e6,
                 referenceHoldout=[row]))
        check.validate_band(x)
        for key,v in (("fifthShares",[.7,.9]),("fifthShares",[True,1.]),("fifthShares",[.95]),("fifth",{}),
                      ("fifth",dict(fifth,hz=498e6)),("fifth",dict(fifth,imageAfterDBc=[-35])),
                      ("fifth",dict(fifth,peakCodes=[2,.01]))):
            y=deepcopy(x)
            y["report"]["referenceHoldout"][0][key]=v
            with self.assertRaises(ValueError):
                check.validate_band(y)
        for bad in [dict(frequencyHz=501e6),dict(pairs=[dict(p,skewPS=-37.)]),dict(pairs=[])]:
            y=deepcopy(x)
            y["report"]["thirdHarmonic"]["fifth"].update(bad)
            with self.assertRaises(ValueError):
                check.validate_band(y)

    def test_bad_holdouts(self):
        report = dict(thirdHarmonic=dict(frequencyHz=300e6, pairs=[{}]))
        high = dict(hz=300e6, peakCodes=[5., 5.], imageBeforeDBc=[-59], imageAfterDBc=[-68])
        row = dict(before=dict(hz=100e6, peaksCode=[50, 50]), after={}, third=high)
        check.harmonic_metadata(report, row, reference=True)
        for changed in (dict(peakCodes=[.5, 5.]), dict(hz=300.1e6),
                        dict(imageAfterDBc=[-57]), dict(imageBeforeDBc=[])):
            with self.assertRaises(ValueError):
                check.harmonic_metadata(report, dict(row, third=dict(high, **changed)), reference=True)

    def test_whole_sample_delay_half_group_tie(self):
        x = np.arange(960).reshape(480, 2) - 480
        pair = dict(oddOverEven=1., skewPS=0., oddMinusEvenCode=0.)
        report = dict(corrections=[pair, pair], centers=[0, 0])
        for sign in (-1, 1):
            # Use more than one complete FIR support interval.
            y = x
            row = dict(firstGroup=40+(sign>0), groups=len(y)//2-81, appliedDelayPS=sign*400)
            first = int(row["firstGroup"])*2
            indices = np.arange(first, first+row["groups"]*2)
            values = np.column_stack([y[indices, 0], y[indices-sign, 1]])
            self.assertLess(check.reconstruction(y, values, report, row), 1e-10)
            row["firstGroup"] += 1
            with self.assertRaises(ValueError):
                check.reconstruction(y, values, report, row)


if __name__ == "__main__":
    unittest.main()
