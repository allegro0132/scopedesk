"""Check a ScopeDesk .pxphase export against original .pxjoint, .pxmanual or .pxinput records.

Use the full-rate real FFT of the woven waveform for spectral measurements.
The phase estimator in the app uses quadrature products of separate ADCs.
The two methods use different windows and independent implementations.
No extension, PCI access, or disk writes. Requires NumPy.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import struct
from uuid import UUID

import numpy as np

if __package__:
    from . import verify_paired, verify_joint_burst, verify_manual, verify_input, verify_levels
else:
    import verify_paired, verify_joint_burst, verify_manual, verify_input, verify_levels


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(file):
    h = hashlib.sha256()
    with file.open("rb") as f:
        for part in iter(lambda: f.read(1 << 20), b""):
            h.update(part)
    return h.hexdigest()


def spectrum(data, hz, fs=2.5e9, *, carrier=False):
    # A real tone's positive-frequency image is conjugated about fs/2.
    # Compare symmetric FFT bins, summing complex cross products, so noise
    # near the image is not confused with a deterministic interleave spur.
    size = 65536
    k = int(np.rint(hz * size / fs))
    span = slice(k - 3, k + 4)
    batch = data.shape[0] // size
    channels = data.shape[1]
    require(4 < k < size // 2 - 4 and batch >= 32 and channels in (1, 2),
            "insufficient length or unsupported tone")
    w = np.blackman(size)
    signal, mirror = [], []
    for start in range(0, batch, 8):
        block = data[start * size:min(batch, start + 8) * size].reshape(-1, size, channels)
        values = np.fft.rfft(block * w[None, :, None], axis=1)
        signal.append(values[:, span, :].copy())
        mirror.append(values[:, ::-1, :][:, span, :].conj())
    c = np.vstack(signal)
    m = np.vstack(mirror)
    power = np.sum(np.abs(c)**2, axis=(0, 1))
    require(np.all(power > 0), "empty spectrum")
    leak = np.sum(c.conj() * m, axis=(0, 1)) / power
    levels = np.sqrt(4 * power / (batch * size * (w @ w)))
    if channels == 1:
        require(levels[0] > .25, "pilot missing in target")
        return dict(imageDBc=(20 * np.log10(np.maximum(1e-12, abs(leak)))).tolist(),
                    peakCode=levels.tolist())
    cross = np.sum(c[:, :, 0].conj() * c[:, :, 1])
    phase = float(np.angle(cross, deg=True))
    coherence = float(abs(cross) / np.sqrt(power.prod()))
    require(coherence > .95 and min(levels) > .25, "reference is missing or incoherent")
    result = dict(imageDBc=(20 * np.log10(np.maximum(1e-12, abs(leak)))).tolist(),
                  phaseDeg=phase, coherence=coherence, peakCode=levels.tolist())
    if carrier:
        # Blackman main-lobe centroids on each lane. Only used to reject
        # a changed reference, never to adjust the calibration frequency.
        offsets = np.arange(k-3, k+4) * (fs/size) - hz
        result["offsetHz"] = (offsets @ np.sum(abs(c)**2, axis=0) / power).tolist()
    return result


def check_spectrum(native, actual, samples):
    """Compare the native packed FFT with NumPy on an independent weave."""
    require(type(native) is dict and set(native) == {*actual, "blocks"} and type(native["blocks"]) is int and
            native["blocks"] == samples // 65536, "spectral fields")
    for name in ("imageDBc", "peakCode"):
        values = native[name]
        require(type(values) is list and len(values) == len(actual[name]) and
                all(type(x) in (int, float) and math.isfinite(x) for x in values), "spectral type")
        for a, b in zip(values, actual[name]):
            if name == "imageDBc":
                # Native processing uses Double. The saved array rounds to f4.
                require(-240 <= a < 100 and abs(10**(a/20)-10**(b/20)) < 1e-7, "coherent image")
            else:
                require(a > .25 and math.isclose(a, b, abs_tol=5e-6, rel_tol=1e-6), "peak level")
    if "phaseDeg" in actual:
        phase, coherence = native["phaseDeg"], native["coherence"]
        require(all(type(x) in (int, float) for x in (phase, coherence)) and
                abs(phase) <= 180 and .95 < coherence <= 1 and
                abs((phase-actual["phaseDeg"]+180) % 360-180) < .0002 and
                abs(coherence-actual["coherence"]) < 1e-6, "spectral phase or coherence")


def check_spectra(item, raw, a, corrected, b):
    if "spectrum" not in item:  # Initial FIR archives predate the FFT readback.
        return
    pair = item["spectrum"]
    require(type(pair) is dict and set(pair) == {"before", "after"}, "spectral pair")
    check_spectrum(pair["before"], a, len(raw))
    check_spectrum(pair["after"], b, len(corrected))


def geometry(doc, info):
    a = doc["source"]["a"]
    table = a["table"]
    data = verify_joint_burst.validate(table, "A", table["registryID"], table["version"])
    front, _ = verify_joint_burst.validate_report(a["front"], "front-a", data,
                                                 table["registryID"], table["version"])
    words = a["words"]
    _, events, _ = verify_joint_burst.validate_metadata(
        dict(a, receipt=words[32:-2]), doc["summaries"][0], data, front,
        paired_steps=True, joint_previous=words[-1] & ((1 << 61) - 1))
    high, low = struct.unpack_from("<II", data, 8040)
    for k in range(4):
        a_tick, b_tick = [v[k] for v in info["referenceTicks"]]
        code = events[5][k]
        num = ((code >> 8) & 15) * (high - low) - max(0, min(high, code & 255) - low)
        floor, fraction = divmod(num, 2 * (high - low))
        require((a_tick - events[2][k]) * 8 + floor - 1280000 == info["firstGroups"][0][k],
                "TDC disagrees with DMA origin")
        yield floor, fraction / (2 * (high - low)), b_tick - a_tick


def weave(left, right):
    # The independent physical order is A0-even, A0-odd, A1-even, A1-odd.
    a, b = [np.frombuffer(s, dtype="<i2").reshape(-1, 4) >> 6 for s in (left, right)]
    return np.column_stack((a[:, :2].reshape(-1), b[:, 2:].reshape(-1)))

def phase_trace(raw, hz):
    """Recompute sixteen local A-to-B phase differences from the woven data.

    Remove the two full-record phase offsets independently before averaging.
    This preserves the short arc even when one of the two ADC pairs straddles
    the branch cut. The regression spans the first and last window centers.
    """
    require(raw.ndim == 2 and raw.shape[1] == 2 and len(raw) % 2 == 0 and
            type(hz) in (float, int) and 1e6 < hz < 525e6, "phase trace geometry or tone")
    groups, size, windows = len(raw)//2, 8192, 16
    count = groups//size
    width, extra = divmod(count, windows)
    if width < 8:
        return None
    at = (groups-size*count)//2
    first = extra//2
    # Match the periodic Hann definition. The symmetric one uses n-1.
    z = np.hanning(size+1)[:-1]*(4/size)*np.exp((-2j*np.pi*hz/1.25e9)*np.arange(size))
    center = raw[2*at:2*(at+size*count)].reshape(count, size, 4)
    # Two adjacent samples hold even-A, even-B, odd-A and odd-B.
    tone = np.einsum("bxi,x->bi", center, z).reshape(count, 2, 2)
    cross = tone[:, :, 1]*tone[:, :, 0].conj()
    keep = slice(first, first+windows*width)
    parts = cross[keep].reshape(windows, width, 2).sum(axis=1)
    e = (abs(tone[keep])**2).reshape(windows, width, 2, 2).sum(axis=1)
    if np.any(e <= .0625*width):
        return None
    quality = np.minimum(1, abs(parts)/np.sqrt(e.prod(axis=2)))
    local = parts*cross.sum(axis=0).conj()
    unit = np.exp(1j*np.angle(local))
    angle = np.angle(unit.sum(axis=1))
    if (not np.isfinite(quality).all() or np.min(quality) <= .95 or
            np.any(abs(np.angle(unit[:, 0]*unit[:, 1].conj())) >= .2) or np.any(abs(angle) >= np.pi/2)):
        return None
    ps = angle*(1e12/(hz*2*np.pi))
    # Span one unit between centers to estimate the entire change, not
    # the extrapolated change over a full segment including discarded ADCs.
    design = np.column_stack([np.linspace(0., 1., windows), np.ones(windows)])
    trend = np.linalg.lstsq(design, ps, rcond=None)[0][0]
    return dict(firstGroup=at+first*size, groupsPerWindow=width*size,
                deviationPS=ps.tolist(), rmsPS=float(np.linalg.norm(ps)/4),
                peakPS=float(max(abs(ps))), fitChangePS=float(trend), minCoherence=float(quality.min()))


def steady_trace(trace):
    return (trace is not None and trace["minCoherence"] > .98 and trace["peakPS"] < 100 and
            abs(trace["fitChangePS"])*32/45 <= 25)


def check_trace(row, raw, corrected, hz):
    traces = {}
    for mode, data in (("before", raw), ("after", corrected)):
        reading = row[mode]
        require(abs(reading["hz"]/hz-1) < .0012 and reading["groups"]*2 == len(data),
                "phase reading frequency or size")
        ref = phase_trace(data, reading["hz"])
        if ref is None:
            require("phaseTrace" not in reading, "unqualified phase trace")
        else:
            check_comparison(reading.get("phaseTrace"), ref)
            traces[mode] = ref
    return traces


def pulse_checker():
    if __package__:
        from . import verify_pulse_clock
    else:
        import verify_pulse_clock
    return verify_pulse_clock


def pilot_fft(doc, info, samples, proof):
    """Independent phase of two interleaved inputs before any adjustment.

    The phase difference of even and odd cross-spectra is unwrapped on the
    shortest arc. Equal weighting removes the gain bias of a woven signal.
    """
    if info and info.get("pfi1Gates"):
        return pulse_checker().pilot_fft(doc, info, samples, proof)
    quiet = not proof["observations"]
    m = None if quiet else proof["observations"][-1]
    hz = 100e6 if quiet else m["hz"]
    period = 1e12 / hz
    delays, errors, minimum = [], [], 1
    for i, (fine, _, delta) in enumerate(geometry(doc, info)):
        raw = weave(samples[i], samples[i+4])
        require(raw.min() > -512 and raw.max() < 511, "clipped pilot")
        if quiet:
            # Reject a narrow-band signal in any disconnected input. Include
            # the search range, not just the nearest 100 MHz FFT bin.
            size = 65536
            bins = np.fft.rfftfreq(size, d=1/1.25e9)
            window = np.blackman(size)
            x = raw.reshape(-1, 4)[:size*32].reshape(32, size, 4)
            selected = (bins >= .975*hz) & (bins <= 1.025*hz)
            z = np.fft.rfft(x * window[None, :, None], axis=1)[:, selected]
            require((2*abs(z)/window.sum()).mean(axis=0).max() < .25, "tone in open inputs")
            continue
        require(steady_trace(phase_trace(raw, hz)), "unstable timing within pilot segment")
        even = spectrum(raw[::2], hz, 1.25e9)
        odd = spectrum(raw[1::2], hz, 1.25e9)
        minimum = min(minimum, even["coherence"], odd["coherence"])
        diff = (odd["phaseDeg"] - even["phaseDeg"] + 180) % 360 - 180
        measured = (even["phaseDeg"] + .5*diff) * period / 360
        geometric = ((delta-m["epoch"])*8 - fine)*800
        error = (measured - geometric - m["segmentsPS"][i] + .5*period) % period - .5*period
        require(abs(error) <= 10, "raw FFT disagrees with phase observation")
        errors.append(error)
        delays.append(m["segmentsPS"][i]+error)
    if quiet:
        return dict(openInputs=True, segments=4)
    require(abs(sum(errors)/4) <= 5, "systematic error in measured pilot")
    center = sum(delays)/4
    return dict(delayPS=center, residualPS=(center+200) % 400 - 200, peakErrorPS=max(map(abs, errors)),
                minCoherence=minimum, segmentsPS=delays)


def return_phase(doc, info, samples, pilot, initial, start_tick):
    """Measure a declared same-node return relative to the fourth raw capture.

    Keep the integer sample term until reporting the fractional phase. Otherwise
    a whole sample of drift would look like a perfect repeat. The same period
    ambiguity applies as on the first visit. No filter or clock is fitted here.
    """
    if info and info.get("pfi1Gates"):
        return pulse_checker().return_phase(doc, info, samples, pilot, initial, start_tick)
    hz = pilot["hz"]
    period = 1e12/hz
    origin = initial["delayPS"]
    elapsed = [tick-start_tick for tick in info["referenceTicks"][0]]
    require(len(samples) == 8 and len(elapsed) == 4 and 0 < elapsed[0] and
            all(x < y for x, y in zip(elapsed, elapsed[1:])), "invalid return timing")
    changes, coherence, trace_rms, trace_peak, carrier = [], [], [], [], []
    for i, (group, _, delta) in enumerate(geometry(doc, info)):
        require(abs(delta-pilot["epoch"]) <= 1, "changed return counter epoch")
        raw = weave(samples[i], samples[i+4])
        require(raw.min() > -512 and raw.max() < 511, "clipped return")
        trace = phase_trace(raw, hz)
        require(steady_trace(trace), "unstable return")
        trace_rms.append(trace["rmsPS"])
        trace_peak.append(trace["peakPS"])
        even, odd = (spectrum(raw[j::2], hz, 1.25e9, carrier=True) for j in (0, 1))
        coherence.extend((even["coherence"], odd["coherence"]))
        carrier.extend(even["offsetHz"] + odd["offsetHz"])
        between = math.remainder(odd["phaseDeg"]-even["phaseDeg"], 360)
        require(abs(between) < 10, "inconsistent return apertures")
        coarse = ((delta-pilot["epoch"])*8-group)*800
        observed = (even["phaseDeg"] + .5*between)*period/360 - coarse
        changes.append(math.remainder(observed-origin, period))
    require(len(changes) == 4 and min(coherence) > .98 and
            max(map(abs, carrier)) < 1e-4*hz, "missing or changed return carrier")
    # Use a common period branch even if two segments straddle +/- half a cycle.
    arc = [changes[0]+math.remainder(v-changes[0], period) for v in changes]
    mid = sum(arc)/4
    offsets = [v-mid for v in arc]
    require(max(map(abs, offsets)) < .25*period, "ambiguous return phase")
    mean = math.remainder(mid, period)
    shifts = [mean+v for v in offsets]
    fraction = math.remainder(origin+mean, 400)
    per_segment = [math.remainder(origin+v, 400) for v in shifts]
    return dict(fromRound=4, elapsedTicks=elapsed, changesPS=shifts, meanChangePS=mean,
                fractionalPS=fraction, segmentFractionalPS=per_segment,
                maxScatterPS=max(map(abs, offsets)), minCoherence=min(coherence),
                maxCarrierOffsetHz=max(map(abs, carrier)), localRMSPS=trace_rms, localPeakPS=trace_peak,
                withinFractionalLimits=abs(fraction) <= 12 and max(map(abs, per_segment)) <= 20 and
                    max(map(abs, offsets)) <= 12)


def distortion_response(taps, gain, fundamental, third, g, t, side, fraction):
    """Minimum weighted-norm update via an underdetermined real SVD.

    Use normalized taps, solve directly against the five constraints, and
    include the lane gain only in the final perturbation bound. This is
    independent of the normal equations in InterleaveDSP.
    """
    j = np.arange(-40, 41)
    a = 2*np.pi * fundamental / 1.25e9
    b = 2*np.pi * third["hz"] / 1.25e9
    basis = np.column_stack([np.ones(81), np.cos(a*j), np.sin(a*j), np.cos(b*j), np.sin(b*j)])
    scale = (third["oddOverEven"]/g)**(side*.5)
    shift = fraction + side * (third["skewPS"] - t)/1600
    error = scale * np.exp(1j*b*shift) - taps @ np.exp(1j*b*j)
    target = np.array([0., 0., 0., error.real, error.imag])
    w = np.sqrt(np.maximum(np.blackman(81), 0.))
    solution, _, rank, _ = np.linalg.lstsq(basis.T * w, target, rcond=None)
    delta = w * solution
    require(rank == 5 and np.max(np.abs(delta @ basis - target)) <= 1e-12 and
            np.sum(np.abs(delta))*gain <= .05, "excessive or invalid harmonic adjustment")
    return taps + delta


def fifth_response(base, third_taps, gain, band, col, side, fraction, primary):
    """Project on seven constraints. Intersect the piecewise-linear L1
    bound at tap sign changes, independently of the native bisection."""
    fifth = band["fifth"]
    j = np.arange(-40, 41)
    angles = 2*np.pi*np.asarray([band["fundamentalHz"], band["frequencyHz"], fifth["frequencyHz"]])/1.25e9
    waves = np.exp(1j*angles[:, None]*j)
    matrix = np.vstack([np.ones(81), waves.real, waves.imag])
    pair = fifth["pairs"][col]
    scale = (pair["oddOverEven"]/primary["oddOverEven"])**(side*.5)
    shift = fraction + side*(pair["skewPS"]-primary["skewPS"])/1600
    change = scale*np.exp(1j*angles[-1]*shift) - waves[-1] @ third_taps
    target = np.array([0., 0., 0., change.real, 0., 0., change.imag])
    w = np.sqrt(np.clip(np.blackman(81), 0, None))
    solution, _, rank, _ = np.linalg.lstsq(matrix*w, target, rcond=None)
    d = w*solution
    require(rank == 7 and np.max(abs(matrix @ d-target)) < 1e-12, "fifth constraints")
    low = third_taps-base
    full = lambda x: np.sum(np.abs(low+x*d))*gain
    allowed = .04999
    share = 1.
    if full(share) > allowed:
        keep = np.abs(d) > 1e-18
        knots = sorted(x for x in -low[keep]/d[keep] if 0 < x < 1)
        left = 0.
        require(full(left) <= allowed, "no fifth margin")
        for right in knots+[1.]:
            if full(right) > allowed:
                share = left+(right-left)*(allowed-full(left))/(full(right)-full(left))
                break
            left = right
    require(.75 <= share <= 1. and full(share) <= .05, "fifth adjustment bound")
    return third_taps+share*d, float(share)


def fifth_quality(a, b):
    return b <= -40 and b <= max(-52, a-10)


def validate_band(index):
    report = index["report"]
    band = report.get("thirdHarmonic")
    fifth = band.get("fifth") if band else None
    if band and "fifth" in band:
        require(type(fifth) is dict, "fifth coefficients")
    spectra = "spectralMethod" in report
    pulse = report.get("spectralMethod") == "PFI1-edge-128"
    if spectra and not pulse:
        require(report["spectralMethod"] == "Blackman-65536-7", "unknown spectral method")
    if pulse:
        require(index["format"] == "SD200-FIR-4" and report["format"] == "ScopeDesk.Interleave.4" and
                report["hardwareClockAdjusted"] is True and report["inputs"] == ["A0", "B1"] and
                report["nominalHz"] == report["referenceHz"] == 1000 and
                report["reviewWiring"] in ("pfi1-verify", "pfi1-return", "measure") and
                not {"thirdHarmonic", "phaseTraceMethod", "reversal", "repeatedReference"}.intersection(report),
                "pulse correction format")
        for section in ("segments", "referenceHoldout"):
            expected = section == "referenceHoldout" or report["reviewWiring"] != "measure"
            for row in report[section]:
                require(("pulseBefore" in row) == ("pulseAfter" in row) == expected and
                        row["imageBeforeDBc"] == row["imageAfterDBc"] == [] and
                        not {"before", "after", "spectrum", "third", "fifth", "fifthShares",
                             "phaseBeforeDeg", "phaseAfterDeg"}.intersection(row), "inconsistent pulse metrics")
        return
    for row in report["segments"] + report.get("referenceHoldout", []):
        require("pulseBefore" not in row and "pulseAfter" not in row, "unexpected pulse metrics")
        require(("spectrum" in row) == (spectra and "before" in row), "missing/unexpected spectrum")
        if "third" in row:
            require(("spectrum" in row["third"]) == spectra, "harmonic spectrum")
        if "fifth" in row:
            require(fifth is not None and "third" in row and "spectrum" in row["fifth"], "unexpected fifth")
        if fifth is not None:
            shares = row.get("fifthShares")
            require(type(shares) is list and len(shares)==2*len(report["corrections"]) and
                    all(type(v) in (int,float) and .75 <= v <= 1. for v in shares), "fifth shares")
        else:
            require("fifthShares" not in row, "unexpected fifth shares")
    suffix = "3" if fifth is not None else "2" if band else "1"
    require(index["format"] == "SD200-FIR-" + suffix and
            report["format"] == "ScopeDesk.Interleave." + suffix, "wrong FIR format")
    if not band:
        require("thirdHarmonic" not in report and all("third" not in row for row in
                report["segments"] + report.get("referenceHoldout", [])), "unexpected harmonic")
        return
    require(50e6 <= band["fundamentalHz"] == report["referenceHz"] <= 166e6 and
            abs(band["frequencyHz"]/(3*band["fundamentalHz"])-1) < .0001 and
            len(band["pairs"]) == len(report["corrections"]), "harmonic band")
    for high, primary in zip(band["pairs"], report["corrections"]):
        require(.7 <= high["oddOverEven"] <= 1.4 and abs(high["skewPS"]) <= 100 and
                abs(high["oddMinusEvenCode"]) <= 32 and
                abs(np.log(high["oddOverEven"]/primary["oddOverEven"])) < .015 and
                abs(high["skewPS"]-primary["skewPS"]) < 5, "harmonic continuity")
    if fifth is not None:
        require(spectra and 50e6 <= band["fundamentalHz"] <= 100e6 and
                fifth["frequencyHz"] <= 500e6 and abs(fifth["frequencyHz"]/(5*band["fundamentalHz"])-1)<.0001 and
                len(fifth["pairs"]) == len(band["pairs"]), "invalid fifth harmonic band")
        for p, q in zip(fifth["pairs"], report["corrections"]):
            require(.7 <= p["oddOverEven"] <= 1.4 and abs(p["skewPS"]) <= 100 and
                    abs(p["oddMinusEvenCode"]) <= 32 and
                    abs(np.log(p["oddOverEven"]/q["oddOverEven"])) < .04 and
                    abs(p["skewPS"]-q["skewPS"]) < 32, "fifth continuity")
    for row in report["referenceHoldout"]:
        harmonic_metadata(report, row, reference=True)
        if fifth is not None:
            harmonic_metadata(report, row, reference=True, fifth=True)


def harmonic_metadata(report, row, *, reference, fifth=False):
    band = report["thirdHarmonic"]
    if fifth:
        band = band["fifth"]
    item = row.get("fifth" if fifth else "third")
    require(item is not None and "before" in row and "after" in row and
            abs(item["hz"]/band["frequencyHz"]-1) < .001 and
            abs(item["hz"]/((5 if fifth else 3)*row["before"]["hz"])-1) < .0001 and
            len(item["peakCodes"]) == len(band["pairs"])*2 and
            min(item["peakCodes"]) >= (1 if fifth else 4) and min(row["before"]["peaksCode"]) >= 8 and
            len(item["imageBeforeDBc"]) == len(item["imageAfterDBc"]) == len(band["pairs"]),
            "missing or inconsistent harmonic observation")
    if reference:
        require(all(fifth_quality(a, b) if fifth else (b <= -48 and b <= max(-64, a+1)) for a, b in
                    zip(item["imageBeforeDBc"], item["imageAfterDBc"])), "harmonic quality")
    return item


def harmonic_spectra(report, row, raw, corrected, *, reference):
    outputs = {}
    if "thirdHarmonic" not in report:
        return outputs
    orders = ("third", "fifth") if "fifth" in report["thirdHarmonic"] else ("third",)
    for order in orders:
        if not reference and order not in row:
            continue
        item = harmonic_metadata(report, row, reference=reference, fifth=order=="fifth")
        a, b = spectrum(raw, item["hz"]), spectrum(corrected, item["hz"])
        check_spectra(item, raw, a, corrected, b)
        if reference:
            if order=="fifth":
                require(min(a["peakCode"]) >= .95 and all(fifth_quality(x,y) for x,y in
                        zip(a["imageDBc"],b["imageDBc"])), "fifth FFT")
            else:
                require(min(a["peakCode"]) >= 3.5 and max(b["imageDBc"]) <= -45, "harmonic FFT")
        outputs[order] = dict(hz=item["hz"], before=a, after=b,
                              imageImprovementDB=[u-v for u,v in zip(a["imageDBc"],b["imageDBc"])])
    return outputs


def estimate_pairs(records, hz, expected):
    """Use the separate real lane spectra. Average only the training segments."""
    estimates = []
    for col, pair in enumerate(expected):
        ratios, skews = [], []
        for raw in records:
            tone = spectrum(raw[:, col].reshape(-1, 2), hz, fs=1.25e9)
            ratios.append(tone["peakCode"][1] / tone["peakCode"][0])
            skews.append(((tone["phaseDeg"]/360 - 400e-12*hz + .5) % 1 - .5) * 1e12/hz)
        ratio = float(np.exp(np.mean(np.log(ratios))))
        skew = float(np.mean(skews))
        require(abs(pair["oddOverEven"]/ratio-1) < .01 and abs(pair["skewPS"]-skew) < 10,
                "independent pilot estimate")
        estimates.append(dict(independentlyEstimatedRatio=ratio, independentlyEstimatedSkewPS=skew))
    return estimates


def fundamental_training(records, report, hz):
    """Audit the fitted gain, skew and DC mismatch from the pilot alone."""
    pairs, centers = report["corrections"], report["centers"]
    require(len(pairs) == len(centers) == len(records) in (1, 2) and
            all(x.ndim == 2 and x.shape[1] == len(pairs) and len(x) % 2 == 0 and
                np.min(x) > -512 and np.max(x) < 511 for x in records), "invalid training lanes")
    result = estimate_pairs(records, hz, pairs)
    for k, (pair, item) in enumerate(zip(pairs, result)):
        means = np.mean([x[:, k].reshape(-1, 2).mean(axis=0) for x in records], axis=0)
        dc, center = float(means[1]-means[0]), float(means.mean())
        require(abs(dc-pair["oddMinusEvenCode"]) < 1e-9 and abs(center-centers[k]) < 1e-9,
                "calibration lane averages differ")
        item.update(oddMinusEvenCode=dc, centerCode=center)
    return result


def paired_delay(records, timing, fit):
    """Recover the same-point delay modulo the pilot period, using the
    counter ticks and sample groups from the *reference*, never the DUT.
    Weight the two ADC pairs equally even if their gains differ.
    """
    hz = fit["calibrationHz"]
    epoch = timing[0][2]
    require(type(fit["clockEpoch"]) is int and fit["clockEpoch"] == epoch and
            type(fit["cycleBranch"]) is int and len(records) == 2 and len(timing) == 4,
            "pilot counter epoch")
    errors = []
    period = 1e12 / hz
    for raw, (group, _, delta) in zip(records, timing):
        even = spectrum(raw[::2], hz, 1.25e9)["phaseDeg"]
        odd = spectrum(raw[1::2], hz, 1.25e9)["phaseDeg"]
        mean = even + .5 * math.remainder(odd-even, 360)
        coarse = ((delta-epoch)*8 - group)*800
        errors.append(math.remainder(mean*period/360 - coarse - fit["delayPS"], period))
    offset = sum(errors) / len(errors)
    # Record-to-record scatter is allowed in a normal pilot. Check both
    # individual phase spread and the net disagreement with quadrature.
    require(abs(offset) <= 10 and all(abs(e)*2*math.pi/period < .05 for e in errors),
            "independent pilot delay")
    return dict(delayPS=fit["delayPS"]+offset, differencePS=offset, segmentErrorsPS=errors)


def third_training(training, report):
    band = report.get("thirdHarmonic")
    if band is None:
        return {}
    checks = estimate_pairs(training, band["frequencyHz"], band["pairs"])
    result = dict(thirdHarmonic=dict(calibrationHz=band["frequencyHz"], estimates=checks, applied=band["pairs"]))
    if "fifth" in band:
        high = band["fifth"]
        estimates = estimate_pairs(training, high["frequencyHz"], high["pairs"])
        result["fifthHarmonic"] = dict(calibrationHz=high["frequencyHz"], estimates=estimates, applied=high["pairs"])
    return result


def filter_lanes(raw, report, delay_ps, expected_shares=None):
    """Reconstruct the valid FIR interval and all four lanes independently."""
    lo, hi = 0, raw.shape[0] // 2
    channels = []
    for col, (pair, center) in enumerate(zip(report["corrections"], report["centers"])):
        g, t, dc = pair["oddOverEven"], pair["skewPS"], pair["oddMinusEvenCode"]
        require(.7 <= g <= 1.4 and abs(t) <= 100 and abs(dc) <= 32, "invalid correction")
        for phase in (0, 1):
            side = 1 - 2 * phase
            shift = (side * t / 2 - delay_ps * col) / 800
            middle = int(np.copysign(np.floor(abs(shift)+.5), shift))
            a = np.sinc(np.arange(-40, 41) + middle - shift) * np.blackman(81)
            taps = a / a.sum()
            if "thirdHarmonic" in report:
                band = report["thirdHarmonic"]
                high = dict(band["pairs"][col], hz=band["frequencyHz"])
                base = taps
                taps = distortion_response(base, g**(side*.5), band["fundamentalHz"], high,
                                           g, t, side, shift-middle)
                if "fifth" in band:
                    taps,share = fifth_response(base, taps, g**(side*.5), band, col, side, shift-middle, pair)
                    if expected_shares is not None:
                        require(abs(share-expected_shares[col*2+phase])<1e-9, "incorrect fifth fraction")
            lo, hi = max(lo, 40 - middle), min(hi, len(raw) // 2 - 40 - middle)
            channels.append((col, phase, center, g**(side * .5), dc * side / 2, middle, taps))
    require(0 <= lo < hi <= len(raw)//2, "FIR boundaries")
    filtered = np.empty((2*(hi-lo), len(report["corrections"])), np.float64)
    for col, phase, center, gain, offset, mid, taps in channels:
        lane = raw[phase::2, col][lo + mid - 40:hi + mid + 40]
        y = np.correlate((lane.astype(np.float64) - center + offset) * gain, taps, "valid") + center
        filtered[phase::2, col] = y
    return lo, filtered


def reconstruction(raw, values, report, row):
    lo, expected = filter_lanes(raw, report, row["appliedDelayPS"], row.get("fifthShares"))
    require(row["firstGroup"] == lo and row["groups"] == len(expected)//2 and
            values.shape == expected.shape, "padded/truncated data")
    difference = np.abs(expected - values).max()
    require(difference <= 4e-5, "samples do not match the advertised correction")
    return float(difference)


def check_reference_holdout(report, first, load, timing=None):
    """Replay each independent segment from the calibration file, even
    when the exported arrays contain only a different measurement."""
    holdout = report["referenceHoldout"]
    hz = report["alignment"]["calibrationHz"] if first == 2 else report["referenceHz"]
    require(len(holdout) >= 1 and (first != 2 or len(holdout)==2), "missing pilot holdout")
    if report["fileSHA256"] == report["referenceSHA256"]:
        # The main point-by-point pass checks these exact arrays already.
        require(holdout == report["segments"][first:], "different pilot holdout")
        return
    for i, row in enumerate(holdout, first):
        raw = load(i)
        require(row["segment"]==i+1 and (first==2 or row["appliedDelayPS"]==0) and
                np.all((raw > -512) & (raw < 511)), "pilot holdout")
        if first == 2:
            group, _, delta = timing[i]
            fit = report["alignment"]
            delay = ((delta-fit["clockEpoch"])*8 - group)*800 + fit["delayPS"]
            require(row["timing"] == dict(receiverGroup=0, senderGroup=group, tickDelta=delta) and
                    abs(delay-row["appliedDelayPS"]) < 1e-8, "pilot holdout timing")
        lo, result = filter_lanes(raw, report, row["appliedDelayPS"], row.get("fifthShares"))
        require(row["firstGroup"]==lo and row["groups"]==len(result)//2, "pilot holdout extent")
        if report.get("spectralMethod") == "PFI1-edge-128":
            require(first == 2, "pulse holdout requires two inputs")
            pulse_checker().compare(raw, result, row, reference=True, group=group,
                                    delta_ticks=delta-fit["clockEpoch"])
            continue
        a, b = spectrum(raw, hz), spectrum(result, hz)
        check_spectra(row, raw, a, result, b)
        if first == 2:
            require(abs(b["phaseDeg"]) < 1.5, "pilot holdout phase")
        harmonic_spectra(report, row, raw, result, reference=True)


def single_source(file, retain):
    info = {}
    require(file.suffix in (".pxmanual", ".pxinput"), "unsupported physical recording")
    with file.open("rb") as f:
        reader = verify_manual if file.suffix == ".pxmanual" else verify_input
        result = reader.read_file(f, context=info, retain=retain)
    r = result["receipt"]
    require(info["origin"] == "directDMA" and result["bindings"] != ["0x111", "0x112"] and
            len(retain) >= 1, "not a physical fixed-front acquisition")
    # Recompute the effective gain/offset/termination per input. A trigger
    # threshold is not part of the ADC calibration or the response profile.
    front = verify_levels.levels(info, r)
    front.pop("comparator", None)
    profile = dict(card=info["name"], registry=info["rid"], version=info["version"],
                   format=file.suffix, bindings=result["bindings"], front=front,
                   rangeMV=front["rangeMV"], bandMHz=front["bandMHz"])
    times = [None] * len(retain)
    if file.suffix == ".pxinput":
        high, low = struct.unpack_from("<II", info["data"], 8040)
        width = high - low
        times = [((((word >> 8) & 15)*width - (min(high, max(low, word & 255))-low))
                  % (2*width)) / (2*width) for word in info["tdcWords"]]
        require(len(times) == len(retain), "missing comparator time")
    return profile, info.get("pre", 1280000), times


def level_entry(label, digest_value, scale, baseline=None):
    item = dict(input=label, tableSHA256=digest_value, offsetDAC=scale["offsetDAC"],
                mvPerCode=scale["mvPerCode"], tableZeroMV=scale["zeroMV"], voltageVerified=False)
    if baseline is not None:
        require(len(baseline) == 4 and max(baseline)-min(baseline) <= 2 and
                max(map(abs, baseline)) < 511, "invalid open-input baseline")
        item.update(openSegmentsCode=baseline, openMeanCode=sum(baseline)/4, declaredProbeFactor=10)
    return item


def paired_levels(source, note, report, doc, result):
    """Recompute both open-input DC levels and the applied front-end slopes."""
    path, previous = source.absolute(), result["previousReferenceTicks"]
    for stage in range(note["round"], 1, -1):
        uid = note["previousSession"]
        require(str(UUID(uid)).upper() == uid and uid != path.parent.name, "baseline reference path")
        path = path.parent.parent / uid / "AB.pxjoint"
        marker = path.with_name("paired-probes.json")
        require(path.resolve(strict=True) == path and marker.resolve(strict=True) == marker and
                marker.stat().st_size <= 16384, "baseline location")
        prior = json.loads(marker.read_bytes())
        require(prior["round"] == stage-1 and prior["file"] == str(path) and
                all(prior[k] == note[k] for k in ("version", "registryIDs", "bindings", "command",
                    "bandwidthMHz", "inputOhms", "rangeMVpp", "coupling", "internalStep", "backplane")),
                "baseline setup mismatch")
        if stage == 2:
            require(previous == [r[-1] for r in prior["referenceTicks"]], "baseline chronology")
        else:
            with path.open("rb") as f:
                entry = verify_paired.header(f.read(verify_paired.HEADER), burst=True)
                f.seek(0)
                history = verify_paired.verify(f)
            require(history["jointPass"] == stage-1 and history["referenceTicks"] == prior["referenceTicks"] and
                    entry["source"]["bindings"] == prior["bindings"] and
                    previous == [r[-1] for r in history["referenceTicks"]], "broken input history")
            previous = history["previousReferenceTicks"]
        note = prior
    pulse = report.get("spectralMethod") == "PFI1-edge-128"
    require(note["round"] == 1 and note["declaredWiring"] == ("pfi1-open" if pulse else "open") and
            not note["externalInputs"] and
            note["inputOhms"] == 1000000 and note["coupling"] == "DC" and note["rangeMVpp"] == 1000 and
            note["bandwidthMHz"] in (20, 300) and note["pfiOutputRequested"] is pulse and
            digest(path) == report["controlSHA256"], "unverified disconnected group")
    samples = []
    with path.open("rb") as f:
        opened = verify_paired.header(f.read(verify_paired.HEADER), burst=True)
        f.seek(0)
        quiet = verify_paired.verify(f, retain=samples)
    require(bool(quiet.get("pfi1Gates")) == pulse and quiet["jointPass"] == 1 and quiet["registryIDs"] == note["registryIDs"] and len(samples) == 8 and
            quiet["version"] == note["version"] and quiet["referenceTicks"] == note["referenceTicks"] and
            note["dataSHA256"] == [r["dataSHA256"] for r in quiet["summaries"]] and
            opened["source"]["bindings"] == note["bindings"] and quiet["triggerChoice"] == result["triggerChoice"] == 34,
            "bad baseline identity")
    estimates = []
    for k, name in enumerate("AB"):
        endpoint = doc["source"][name.lower()]
        control = opened["source"][name.lower()]
        table = endpoint["table"]
        raw = verify_joint_burst.validate(table, name, table["registryID"], table["version"])
        front, _ = verify_joint_burst.validate_report(endpoint["front"], "front-"+name.lower(), raw,
                                                      table["registryID"], table["version"])
        require(table == control["table"] and front["rangeMV"] == 1000 and
                front["filterMHz"] == note["bandwidthMHz"] and
                result["frontPresets"] == quiet["frontPresets"] and endpoint["words"][12] == control["words"][12],
                "unmatched reference scales")
        # Word 14 of the sender's step descriptor packs down/up values for
        # A0. A1 triggers on the rising step. B1 retains its own center DAC.
        if k == 0:
            offsets = [(endpoint["words"][46] >> 16) & 65535, 0]
            require(control["words"][46] == endpoint["words"][46], "A0 offset changed")
        else:
            offsets = result["listenerFront"]["offsetDAC"]
            require(offsets == quiet["listenerFront"]["offsetDAC"], "B1 offset changed")
        scale = verify_levels.conversion(raw, offsets, [(1000, note["bandwidthMHz"])]*2, 0, 0)[k]
        center = report["centers"][k]
        pair = report["corrections"][k]
        factor = math.sqrt(pair["oddOverEven"])
        dc = pair["oddMinusEvenCode"]/2
        values = []
        for block in samples[4*k:4*k+4]:
            lanes = (np.frombuffer(block, dtype="<i2").reshape(-1, 4) >> 6)[:, 2*k:2*k+2]
            require(lanes.min() > -512 and lanes.max() < 511, "clipped baseline")
            e, o = map(float, lanes.mean(axis=0))
            values.append(center + ((e-center+dc)*factor + (o-center-dc)/factor)/2)
        estimates.append(level_entry(name+str(k), table["sha256"], scale, values))
    require(verify_levels.same(report["levels"], estimates), "open-input coefficients")
    return estimates


def single(source, export, index, reference):
    report = index["report"]
    pilot = source if reference is None else reference
    committed, frames = [], []
    profile, _, _ = single_source(pilot, committed)
    target, pre, fractions = single_source(source, frames)
    require(target == profile and len(committed) >= 2 and digest(source) == report["fileSHA256"] and
            digest(pilot) == report["referenceSHA256"] and report["trainingSegments"] == [1] and
            report["inputs"] in ([profile["card"] + "0"], [profile["card"] + "1"]) and
            report["hardwareClockAdjusted"] is False and report.get("alignment") is None and
            len(report["corrections"]) == len(report["centers"]) == 1 and
            len(report["referenceHoldout"]) == len(committed)-1 and
            len(index["arrays"]) == len(report["segments"]) == len(frames), "manual reference mismatch")
    hz = report["referenceHz"]
    require(2e6 <= hz <= 500e6 and abs(hz / report["nominalHz"] - 1) < .025, "frequency")
    k = int(report["inputs"][0][-1]) * 2

    def select(s):
        raw = np.frombuffer(s, dtype="<i2").reshape(-1, 4) >> 6
        return raw[:, k:k+2].reshape(-1, 1)

    # Independent paired-lane Blackman cross spectrum on the actual
    # calibration file. Never estimate gain from the target under test.
    ref = [select(committed[0])]
    pilot_fit = fundamental_training(ref, report, hz)[0]
    extra = third_training(ref, report)
    check_reference_holdout(report, 1, lambda i: select(committed[i]))
    if "levels" in report:
        scale = target["front"]["scales"][k//2]
        levels = [level_entry(report["inputs"][0], target["front"]["tableSHA256"], scale)]
        require(verify_levels.same(report["levels"], levels), "incorrect single-input voltage scale")
        extra.update(levels=levels)
    items = []
    for i, (item, row, raw) in enumerate(zip(index["arrays"], report["segments"], frames)):
        fine = fractions[i]
        if fine is not None and "tdcFractionOfGroup" not in item:
            # Exports before per-input TDC support used the reference
            # group, with no sub-group correction.
            require(index["format"] == "SD200-FIR-1", "missing TDC fraction")
            fine = None
        require(item.get("tdcFractionOfGroup") == fine, "incorrect TDC fraction")
        require(item["segment"] == row["segment"] == i + 1 and item["file"] == f"segment-{i+1}.npy" and
                not row["appliedDelayPS"] and abs(item["firstTimeS"] - (row["firstGroup"]-pre-(fine or 0))*8e-10) < 1e-16,
                "single-card timing")
        path = export / item["file"]
        require(not path.is_symlink() and path.stat().st_size < (1 << 26) and
                digest(path) == item["sha256"], "array digest")
        values = np.load(path, allow_pickle=False, mmap_mode="r")
        require(values.dtype.str == "<f4" and values.flags.c_contiguous and
                list(values.shape) == item["shape"] and values.nbytes + values.offset == path.stat().st_size,
                "NPY metadata")
        selected = select(raw)
        rails = np.count_nonzero((selected <= -512) | (selected >= 511), axis=0).sum()
        require(sum(row["railCounts"]) == rails, "ADC rails")
        result = dict(segment=i+1, maxCodeError=reconstruction(selected, values, report, row),
                      samples=values.shape[0], railHits=int(rails))
        if "before" in row:
            a, b = spectrum(selected, hz), spectrum(values, hz)
            check_spectra(row, selected, a, values, b)
            result.update(before=a, after=b, imageImprovementDB=a["imageDBc"][0]-b["imageDBc"][0])
        else:
            require("after" not in row and "spectrum" not in row and not row["imageBeforeDBc"] and not row["imageAfterDBc"],
                    "metrics asserted without a tone")
        result.update(harmonic_spectra(report, row, selected, values, reference=pilot == source))
        items.append(result)
    return dict(inputs=report["inputs"], method="full independent FIR plus 65536-point Blackman FFT",
                rangeMV=profile["rangeMV"], bandMHz=profile["bandMHz"], nominalSampleRateHz=2500000000,
                calibrationHz=hz, **pilot_fit, **extra,
                applied=report["corrections"][0], separateReference=pilot != source, segments=items)


def direction(file_digest, phases):
    """Signed circular mean for one four-segment tip assignment."""
    require(len(phases) == 4 and all(type(a) in (float, int) and abs(a) <= 180 for a in phases),
            "four finite cross phases required")
    mean = float(np.angle(np.exp(1j*np.radians(phases)).mean(), deg=True))
    spread = max(abs(math.remainder(a-mean, 360)) for a in phases)
    require(spread <= 1.5, "unstable reversal")
    return dict(fileSHA256=file_digest, segmentsDeg=phases, meanDeg=mean, spreadDeg=spread)


def reversal(forward, reverse, reference, holdout, hz):
    require(len({forward["fileSHA256"], reverse["fileSHA256"], reference}) == 3 and
            len(holdout) == 2 and all(abs(x) <= 1.5 for x in holdout) and
            2e6 <= hz <= 500e6, "bad reversal reference")
    residual = max(map(abs, holdout))
    closure = math.remainder(forward["meanDeg"] + reverse["meanDeg"], 360)
    common = closure/2
    bound = residual + (forward["spreadDeg"] + reverse["spreadDeg"])/2
    require(abs(common) + bound < 90, "ambiguous reversal branch")
    return dict(forward=forward, reverse=reverse, referenceSHA256=reference, sameNodeMaxDeg=residual,
                closureDeg=closure, commonDeg=common, commonPS=common*1e12/(360*hz),
                conditionalForwardDeg=math.remainder(forward["meanDeg"]-common, 360),
                outsideObservedSpread=abs(common) > bound, ambiguityDeg=180,
                applied=False, wiringVerified=False)


def check_comparison(native, expected, key=""):
    if isinstance(expected, dict):
        require(type(native) is dict and set(native) == set(expected), "comparison fields")
        for name, value in expected.items():
            check_comparison(native[name], value, name)
    elif isinstance(expected, list):
        require(type(native) is list and len(native) == len(expected), "comparison count")
        for a, b in zip(native, expected):
            check_comparison(a, b, key)
    elif type(expected) is float:
        require(type(native) in (float, int) and math.isfinite(native), "comparison scalar")
        error = native - expected
        if key in {"segmentsDeg", "meanDeg", "closureDeg", "conditionalForwardDeg"}:
            require(abs(native) <= 180, "unwrapped phase")
            error = math.remainder(error, 360)
        require(abs(error) <= (.01 if key == "commonPS" else .0002), "inconsistent metric " + key)
    else:
        require(type(native) is type(expected) and native == expected, "comparison metadata")


def review_history(source, note, result, report, target):
    """Re-read the original forward and holdout inputs. No sibling export needed."""
    path, previous = source.absolute(), result["previousReferenceTicks"]
    phases = []
    fit, hz = report["alignment"], report["referenceHz"]
    clock = note["command"] == "desk-clock"
    depth = note["round"] - (4 if clock else 2)
    require(depth in (2, 3), "reversal sequence")
    for offset in range(1, depth+1):
        uid = note["previousSession"]
        require(str(UUID(uid)).upper() == uid and uid != path.parent.name, "reversal reference path")
        path = path.parent.parent / uid / "AB.pxjoint"
        marker = path.with_name("paired-probes.json")
        require(path.resolve(strict=True) == path and marker.resolve(strict=True) == marker and
                marker.stat().st_size <= 16384, "reversal reference location")
        prior = json.loads(marker.read_bytes())
        expected_role = "same-verify" if clock else "same-a0-b1-10x"
        if offset == 1:
            expected_role = "split-a0-b1-10x"
        elif offset < depth:
            # Its declared role and provenance were checked by the clock chain.
            expected_role = prior["declaredWiring"]
        require(prior["file"] == str(path) and prior["round"] == note["round"]-1 and
                all(prior[k] == note[k] for k in ("version", "registryIDs", "bindings", "command",
                    "bandwidthMHz", "inputOhms", "rangeMVpp", "coupling", "internalStep", "backplane")) and
                prior["wiringVerified"] is False and prior["pfiOutputRequested"] is False and
                prior["relativeDelayVerified"] is False and prior["externalInputs"] == ["A0:10x", "B1:10x"] and
                prior["declaredWiring"] == expected_role, "wrong reversal predecessor")
        file_id = digest(path)
        if offset == depth:
            require(file_id == report["referenceSHA256"], "different reference")
        samples = []
        with path.open("rb") as f:
            meta = verify_paired.header(f.read(verify_paired.HEADER), burst=True)
            f.seek(0)
            info = verify_paired.verify(f, retain=samples)
        require(len(samples) == 8 and info["jointPass"] == prior["round"] and
                info["version"] == prior["version"] and info["registryIDs"] == prior["registryIDs"] and
                meta["source"]["bindings"] == prior["bindings"] and
                info["referenceTicks"] == prior["referenceTicks"] and
                [v["dataSHA256"] for v in info["summaries"]] == prior["dataSHA256"] and
                previous == [t[-1] for t in info["referenceTicks"]], "reversal data or clocks")
        if offset not in (1, depth):
            note, previous = prior, info["previousReferenceTicks"]
            continue
        phases.clear()
        for k, (group, _, delta) in enumerate(geometry(meta, info)):
            if offset == depth and k < 2:
                continue
            delay = ((delta - fit["clockEpoch"])*8 - group)*800 + fit["delayPS"]
            raw = weave(samples[k], samples[k+4])
            require(raw.min() > -512 and raw.max() < 511, "clipped comparison")
            _, values = filter_lanes(raw, report, delay)
            phases.append(spectrum(values, hz)["phaseDeg"])
        if offset == 1:
            forward = direction(file_id, phases[:])
        note, previous = prior, info["previousReferenceTicks"]
    return reversal(forward, target, report["referenceSHA256"], phases, hz)


def paired_training(source, note, calibration, report, current, timing):
    if note["round"] == calibration:
        ss = current
    else:
        # Resolve only a bounded number of UUID-named siblings of this
        # capture. Do not accept absolute paths from sidecars.
        path = source.absolute()
        for stage in range(note["round"], calibration, -1):
            uid = note["previousSession"]
            require(str(UUID(uid)).upper() == uid, "reference path")
            path = path.parent.parent / uid / "AB.pxjoint"
            marker = path.with_name("paired-probes.json")
            require(path.resolve(strict=True) == path and marker.resolve(strict=True) == marker and
                    marker.stat().st_size <= 16384, "reference location")
            prior = json.loads(marker.read_bytes())
            require(prior["round"] == stage-1 and all(prior[k] == note[k] for k in
                    ("version", "registryIDs", "bindings", "command", "bandwidthMHz", "rangeMVpp")),
                    "reference session mismatch")
            note = prior
        require(digest(path) == report["referenceSHA256"], "incorrect reference digest")
        ss = []
        with path.open("rb") as f:
            meta = verify_paired.header(f.read(verify_paired.HEADER), burst=True)
            f.seek(0)
            info = verify_paired.verify(f, retain=ss)
        timing = list(geometry(meta, info))
        require(info["jointPass"] == calibration and info["registryIDs"] == note["registryIDs"] and
                meta["source"]["bindings"] == note["bindings"] and info["version"] == note["version"] and
                info["referenceTicks"] == note["referenceTicks"] and
                len(ss) == 8 and [r["dataSHA256"] for r in info["summaries"]] == note["dataSHA256"],
                "unverified joint reference")
    check_reference_holdout(report, 2, lambda i: weave(ss[i], ss[i+4]), timing)
    return [weave(ss[k], ss[k+4]) for k in (0, 1)], timing


def validate(source, export, reference=None):
    index = json.loads((export / "index.json").read_bytes())
    report = index["report"]
    validate_band(index)
    pulse = report.get("spectralMethod") == "PFI1-edge-128"
    require(not pulse or source.suffix == ".pxjoint", "PFI 1 correction requires both cards")
    require(index["dtype"] == "<f4" and index["unit"] == "ADC code" and
            index["intervalS"] == 4e-10 and report["simulated"] is False and
            report["sampleIntervalPS"] == 400 and report["taps"] == 81 and
            report["timebaseVerified"] is False and report["absoluteDelayVerified"] is False, "manifest")
    if source.suffix in (".pxmanual", ".pxinput"):
        require(not {"reviewWiring", "reversal", "repeatedReference"}.intersection(report),
                "probe check on a single input")
        return single(source, export, index, reference)
    require(source.suffix == ".pxjoint", "only physical recordings are accepted")
    note = json.loads(source.with_name("paired-probes.json").read_bytes())
    adjusted = note.get("oscillator") is not None
    calibration = min(note["round"], 4) if adjusted else 2
    if adjusted:
        if __package__:
            from . import verify_clock_session
        else:
            import verify_clock_session
        session = verify_clock_session.chain(source.absolute(), fft=pilot_fft)
        observations = note["oscillator"]["observations"]
        require(pulse == bool(observations and observations[0]["hz"] == 1000) and
                (not pulse or note["round"] >= 4), "pulse evidence")
        require(session["note"] == note and note["round"] >= 2 and
                report["referenceSHA256"] == session["hashes"][calibration-1] and
                report["controlSHA256"] == session["hashes"][0] and
                verify_clock_session.identical(report["clockEvidence"], note["oscillator"]),
                "controller or reference mismatch")
    else:
        require(not pulse and "clockEvidence" not in report and note["command"] == "desk-p6139b-pair" and
                note["round"] in (2, 3, 4) and
                note["declaredWiring"] == ("same-a0-b1-10x", "split-a0-b1-10x",
                                           "swap-a0-b1-10x")[note["round"]-2],
                "unexpected dual-probe group")
    require(reference is None and report["inputs"] == ["A0", "B1"] and
            len(report["corrections"]) == len(report["centers"]) == 2 and
            report["trainingSegments"] == [1, 2] and
            report["hardwareClockAdjusted"] is adjusted and
            len(index["arrays"]) == len(report["segments"]) == 4, "format or provenance")
    declared = note["declaredWiring"]
    require(report.get("reviewWiring", declared) == declared and
            ("reversal" not in report or report.get("reviewWiring") == "swap-a0-b1-10x") and
            ("repeatedReference" not in report or report.get("reviewWiring") == "same-return"),
            "probe check contradicts declared wiring")
    same = note["round"] == calibration
    require(digest(source) == report["fileSHA256"] and
            (report["fileSHA256"] == report["referenceSHA256"]) == same,
            "recording identity")
    ss = []
    with source.open("rb") as f:
        doc = verify_paired.header(f.read(verify_paired.HEADER), burst=True)
        f.seek(0)
        result = verify_paired.verify(f, retain=ss)
    require(result["jointPass"] == note["round"] and len(ss) == 8 and
            result["referenceTicks"] == note["referenceTicks"] and
            doc["source"]["bindings"] == note["bindings"] and
            note["version"] == result["version"] and note["registryIDs"] == result["registryIDs"] and
            note["dataSHA256"] == [v["dataSHA256"] for v in result["summaries"]],
            "session geometry")
    timing = list(geometry(doc, result))
    fit = report["alignment"]
    hz = fit["calibrationHz"]
    require((hz == 1000 if pulse else 2e6 <= hz <= 500e6) and abs(hz / report["nominalHz"] - 1) < .025 and
            -8 <= fit["cycleBranch"] <= 8 and abs(fit["periodPS"] * hz / 1e12 - 1) < 1e-12 and
            abs(fit["delayPS"] / fit["periodPS"] - fit["cycleBranch"]) <= .5 and
            fit["pairs"] == report["corrections"], "reference")
    if "referenceHz" in report:
        require(hz == report["referenceHz"], "wrong calibration frequency")
    training, origins = paired_training(source, note, calibration, report, ss, timing)
    if pulse:
        extra = pulse_checker().training(training, origins, report)
    else:
        extra = third_training(training, report)
        extra.update(fundamental=fundamental_training(training, report, hz),
                     referenceDelay=paired_delay(training, origins, fit))
    if adjusted:
        response = session["fftResponse"]
        require(response and (note["round"] < 4 or response["verified"]),
                "clock adjustment not confirmed by the raw spectra")
        extra.update(fftResponse=response, triggerCounters=session["triggerCounters"])
    if "levels" in report:
        extra.update(levels=paired_levels(source, note, report, doc, result))
    rows = []
    for i, (item, row, origin) in enumerate(zip(index["arrays"], report["segments"], timing)):
        group, fine, delta = origin
        correction = ((delta - fit["clockEpoch"]) * 8 - group) * 800 + fit["delayPS"]
        require(item["segment"] == row["segment"] == i + 1 and
                item["file"] == f"segment-{i+1}.npy" and row["timing"] ==
                dict(receiverGroup=0, senderGroup=group, tickDelta=delta) and
                item.get("tdcFractionOfGroup", fine) == fine and abs(row["appliedDelayPS"] - correction) < 1e-8 and
                abs(item["firstTimeS"] - (row["firstGroup"] - 1280000 - fine) * 8e-10) < 1e-16,
                "clock correction")
        path = export / item["file"]
        require(not path.is_symlink() and path.stat().st_size < (1 << 26) and
                digest(path) == item["sha256"], "array digest")
        values = np.load(path, allow_pickle=False, mmap_mode="r")
        raw = weave(ss[i], ss[i + 4])
        require(values.dtype.str == "<f4" and values.flags.c_contiguous and
                list(values.shape) == item["shape"] and values.nbytes + values.offset == path.stat().st_size,
                "invalid array")
        worst = reconstruction(raw, values, report, row)
        rails = np.count_nonzero((raw <= -512) | (raw >= 511), axis=0)
        if "railCounts" in row:
            require([int(np.count_nonzero((s <= -512) | (s >= 511))) for s in
                     (raw[::2, 0], raw[1::2, 0], raw[::2, 1], raw[1::2, 1])] == row["railCounts"],
                    "ADC rails")
        else:
            require(not adjusted and not rails.any(), "missing ADC rails")
        if pulse:
            metrics = {}
            if declared != "measure":
                _, filtered = filter_lanes(raw, report, row["appliedDelayPS"])
                metrics = pulse_checker().compare(raw, filtered, row, reference=same, group=group,
                                                  delta_ticks=delta-fit["clockEpoch"])
            rows.append(dict(segment=i+1, training=same and i < 2, maxCodeError=worst,
                             railHits=rails.tolist(), samples=values.shape[0], **metrics))
            continue
        if "before" not in row:
            require(not same and "after" not in row and "spectrum" not in row and "third" not in row and not row["imageBeforeDBc"] and
                    not row["imageAfterDBc"], "reference missing or erroneous metrics")
            rows.append(dict(segment=i+1, training=False, maxCodeError=worst,
                             railHits=rails.tolist(), samples=values.shape[0]))
            continue
        a, b = spectrum(raw, hz), spectrum(values, hz)
        check_spectra(row, raw, a, values, b)
        trace = {}
        if "phaseTraceMethod" in report or any("phaseTrace" in row[m] for m in ("before", "after")):
            require(report.get("phaseTraceMethod") == "Hann-8192-16", "phase trace method")
            trace = dict(phaseWindows=check_trace(row, raw, values, hz))
        move = (b["phaseDeg"] - a["phaseDeg"] + 360 * hz * correction * 1e-12 + 180) % 360 - 180
        require(abs(move) < .5 and (not same or abs(b["phaseDeg"]) < 1.5),
                "independent phase check")
        rows.append(dict(segment=i+1, training=same and i < 2, maxCodeError=worst,
                         before=a, after=b, phaseChangeErrorDeg=move, **trace,
                         **harmonic_spectra(report, row, raw, values, reference=same),
                         imageImprovementDB=[u - v for u, v in zip(a["imageDBc"], b["imageDBc"])]))
    if "reversal" in report or "repeatedReference" in report:
        require(all("after" in v and not any(v.get("railHits", [])) for v in rows) and
                all(v["railCounts"] == [0]*4 for v in report["segments"]), "missing tone or clipped segment")
        target = direction(report["fileSHA256"], [v["after"]["phaseDeg"] for v in rows])
        if "reversal" in report:
            evidence = review_history(source, note, result, report, target)
            check_comparison(report["reversal"], evidence)
            extra.update(reversal=evidence)
        else:
            check_comparison(report["repeatedReference"], target)
            extra.update(repeatedReference=target)
    return dict(method="PFI 1 transition cross-correlation, 128-point derivative FFT" if pulse else
                "65536-point Blackman real FFT, symmetric seven-bin cross spectra",
                sampleRateNominalHz=2500000000, calibrationHz=hz, principalBranch=fit["cycleBranch"],
                wiring=note["declaredWiring"], hardwareClockAdjusted=adjusted,
                absoluteDelayVerified=False, segments=rows, **extra)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("original", type=Path)
    p.add_argument("corrected", type=Path)
    p.add_argument("--reference", type=Path, help="matched .pxmanual or .pxinput pilot for a separate target")
    args = p.parse_args()
    print(json.dumps(validate(args.original, args.corrected, args.reference), allow_nan=False, indent=2))
