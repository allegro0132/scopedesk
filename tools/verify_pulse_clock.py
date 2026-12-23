"""Independent PFI 1 edge and gain checks on retained, unfiltered A0 and B1.

One full-rate record spans just over two cycles. Use a short real FFT of the
derivative of each edge, on each 1.25 GS/s lane. Solve the continuous maximum
of the band-limited cross-correlation. Do not fit the phase of a 1 kHz tone.
"""
import math
import numpy as np

if __package__:
    from . import verify_interleave as ix
else:
    import verify_interleave as ix

METHOD = "PFI1-edge-128"
OMEGA = 2*np.pi*np.arange(1, 19)/128
DIST = np.maximum(0, abs(np.arange(-63.5, 64.5))-16)
WINDOW = np.cos(np.pi*np.minimum(DIST, 32)/64)**2


def require(ok, text):
    if not ok:
        raise ValueError("PFI 1 clock: "+text)


def lanes(raw):
    require(raw.ndim == 2 and raw.shape[1] == 2 and len(raw) % 2 == 0, "wrong woven geometry")
    return np.asarray([raw[k % 2::2, k//2] for k in range(4)])


def positions(x):
    """Locate alternate crossings on the two stable plateaux."""
    sample = np.sort(x[::64])
    low, high = sample[[len(sample)//5, 4*len(sample)//5]].astype(float)
    span = high-low
    require(200 <= span <= 410, "no 10x step")
    def plateau(center):
        selected = sample[abs(sample-center) < span*.15]
        require(len(selected) > .4*len(sample), "imbalanced levels")
        return float(np.mean(selected, dtype=float))
    low, high = plateau(low), plateau(high)
    level = (high+low)/2
    # Use the first approach to the opposite band. Ignore repeated
    # crossings inside the band while the edge settles.
    up = x > level+.2*(high-low)
    down = x < level-.2*(high-low)
    changes = np.flatnonzero((up[1:] & ~up[:-1]) | (down[1:] & ~down[:-1]))+1
    require(len(changes) < 2048, "excessive threshold chatter")
    state = bool(x[0] > level)
    events = []
    for i in changes:
        if bool(up[i]) == state:
            continue
        state = not state
        j = int(i)
        while j and i-j < 64 and bool(x[j-1] > level) == state:
            j -= 1
        require(i-j < 64, "slow transition")
        if 256 <= j < len(x)-256:
            events.append((j, state))
    require(4 <= len(events) <= 5, "wrong transition count")
    at = np.array([event[0] for event in events])
    require(all(a[1] != b[1] for a, b in zip(events, events[1:])) and
            max(abs(np.diff(at)-625000)) < 3125 and
            max(abs(at[2:]-at[:-2]-1250000)) <= 125, "unstable frequency or duty")
    return low, high, events


def correlate(a, b, groups, regression):
    product = np.conj(a)*b
    power = [np.vdot(s, s).real for s in (a, b)]
    require(min(power) > .35 and np.dot(abs(product), OMEGA**2) > .015, "insufficient edge bandwidth")
    # First differencing multiplies noise power by |1-exp(i*w)|^2.
    # Undo this frequency dependence only for the delay estimate.
    weighted = product/(4*np.sin(OMEGA/2)**2)
    # Newton search around the half-height estimate. The independent
    # objective is the inner product, not a regression of phase on frequency.
    shift = 0.
    for _ in range(8):
        z = weighted*np.exp(-1j*shift*OMEGA)
        curvature = np.dot(OMEGA**2, z.real)
        require(curvature > 0, "ambiguous edge maximum")
        step = np.dot(OMEGA, z.imag)/curvature
        shift += step
        if abs(step) < 1e-9:
            break
    # Additionally reproduce the native linear fit for validating saved
    # numeric fields. Use the correlation estimate for the independent test.
    if regression:
        shift = np.dot(abs(weighted)*OMEGA, np.angle(product))/np.dot(abs(weighted), OMEGA**2)
    z = product*np.exp(-1j*shift*OMEGA)
    quality = min(1., float(z.real.sum()/math.sqrt(math.prod(power))))
    require(abs(step) < 1e-8 and abs(shift) < 3 and quality > .94, "uncorrelated edges")
    return float(800*(groups+shift)), quality


def read(raw, *, corrected=False, regression=False):
    data = lanes(raw)
    require(2500000 < data.shape[1] <= 3000000 and np.isfinite(data).all() and
            (corrected or (data.min() > -512 and data.max() < 511)), "geometry or clipping")
    lo, hi, all_events = zip(*(positions(x) for x in data))
    require(len({len(row) for row in all_events}) == 1, "unequal edge counts")
    edges = []
    for events in zip(*all_events):
        at, rising = zip(*events)
        require(len(set(rising)) == 1 and max(abs(t-at[0]) for t in at) < 128, "different transitions")
        slices = [x[t-64:t+65] for x, t in zip(data, at)]
        slope = np.diff(np.asarray(slices, dtype=float), axis=1)
        slope /= np.subtract(hi, lo)[:, None]*(1 if rising[0] else -1)
        require(max(abs(slope.sum(axis=1)-1)) < .15, "unsettled edge")
        fft = np.fft.rfft(slope*WINDOW, axis=1)[:, 1:19]
        pairs = [(0, 1), (2, 3), (0, 2), (1, 3)]
        (a, b, even, odd), quality = zip(*(correlate(fft[i], fft[j], at[i]-at[j], regression) for i, j in pairs))
        require(abs((odd-even)-(b-a)) < 40, "inconsistent apertures")
        edges.append(dict(group=at[0], rising=rising[0], relativePS=(even+odd)/2,
                          skewPS=[a-400, b-400], minCoherence=min(quality)))
    def avg(direction, field):
        vals = [field(e) for e in edges if e["rising"] == direction]
        return sum(vals)/len(vals)
    fall, rise = [avg(r, lambda e: e["relativePS"]) for r in (False, True)]
    spread = max(abs(e["relativePS"]-(rise if e["rising"] else fall)) for e in edges)
    require(spread < 100 and abs(rise-fall) < 200, "time walk")
    pairs = []
    for k in (0, 2):
        skew = sum(avg(r, lambda e: e["skewPS"][k//2]) for r in (False, True))/2
        gain = (hi[k+1]-lo[k+1])/(hi[k]-lo[k])
        dc = (hi[k+1]+lo[k+1]-hi[k]-lo[k])/2
        require(abs(skew) <= 100 and .7 <= gain <= 1.4 and abs(dc) <= 32 and
                all(abs(e["skewPS"][k//2]-skew) < 120 for e in edges), "aperture mismatch")
        pairs.append(dict(oddMinusEvenCode=dc, oddOverEven=gain, skewPS=skew))
    cycles = [cur["group"]-prev["group"] for cur, prev in zip(edges[2:], edges)]
    return dict(low=list(lo), high=list(hi), pairs=pairs, edges=edges, relativePS=(fall+rise)/2,
                risingPS=rise, fallingPS=fall, worstSpreadPS=spread, periodGroups=sum(cycles)/len(cycles))


def open_pickup(data):
    """Report AC RMS on all disconnected samples and peak in the nominal 1 kHz bin.

    The leading two complete periods on each ADC lane are folded before the
    DFT. No assumption about which polarity or phase starts the record.
    """
    length = 1_250_000
    require(data.ndim == 2 and data.shape[0] == 4 and data.shape[1] >= 2*length and
            np.isfinite(data).all(), "short open reference")
    folded = data[:, :2*length].reshape(4, 2, length).mean(axis=1, dtype=float)
    peak = [float(abs(np.fft.rfft(x)[1])*2/length) for x in folded]
    return dict(pointsPerLane=data.shape[1], rmsACCode=data.std(axis=1).tolist(),
                peak1kHzCode=peak, minimumCode=data.min(axis=1).tolist(), maximumCode=data.max(axis=1).tolist())


def open_bench(samples):
    require(len(samples) == 8, "missing open data")
    rows = [open_pickup(lanes(ix.weave(samples[i], samples[i+4]))) for i in range(4)]
    return dict(lanes=["A0 even", "A0 odd", "B1 even", "B1 odd"], nominalSampleRateHz=1_250_000_000,
                cyclesForPeak=2, segments=rows)


def pulse_summary(item):
    """Use complete cycles on the first A0 lane, including both polarities."""
    edges = item["edges"]
    require(4 <= len(edges) <= 5 and all(x["rising"] != y["rising"] for x, y in zip(edges, edges[1:])),
            "invalid plateau sequence")
    widths = np.diff([e["group"] for e in edges])
    lengths = widths[:-1] + widths[1:]
    require(min(widths) > 0 and abs(float(lengths.mean())-item["periodGroups"]) < 1e-8, "period mismatch")
    high = [widths[i if e["rising"] else i+1] for i, e in enumerate(edges[:-2])]
    spans = np.subtract(item["high"], item["low"]).reshape(2, 2).mean(axis=1)
    return dict(frequencyHz=1.25e9/float(lengths.mean()), dutyPercent=100.*int(sum(high))/int(sum(lengths)),
                plateauSteps=spans.tolist())


def timing_summary(item, group, delta_ticks):
    """Separate the raw file origin from the B1 relative path delay."""
    require(-1 <= group <= 7 and abs(delta_ticks) <= 1, "invalid edge geometry")
    origin = 6400*delta_ticks - 800*group
    delay = item["relativePS"]-origin
    return dict(windowOriginPS=origin, delayFromReferencePS=delay,
                samplePhaseBeforePS=math.remainder(delay, 400))


def measure(doc, info, samples, epoch):
    require(len(info["pfi1Gates"]) == 4 and len(samples) == 8, "missing gates or channels")
    points, metrics = [], []
    for i, (group, _, delta) in enumerate(ix.geometry(doc, info)):
        raw = ix.weave(samples[i], samples[i+4])
        if epoch is None:
            x = lanes(raw)
            require(x.min() > -512 and x.max() < 511 and all(np.ptp(y) < 120 for y in x),
                    "unexpected signal while disconnected")
            continue
        require(abs(delta-epoch) <= 1, "changed epoch")
        item = read(raw)
        points.append(item["relativePS"]-((delta-epoch)*8-group)*800)
        metrics.append(item)
    if epoch is None:
        return dict(openInputs=True, segments=4)
    delay = sum(points)/4
    require(abs(delay) < 100000, "delay range")
    return dict(delayPS=delay, residualPS=math.remainder(delay, 400), segmentsPS=points,
                minCoherence=min(e["minCoherence"] for m in metrics for e in m["edges"]),
                edges=sum(len(m["edges"]) for m in metrics),
                risingMinusFallingPS=[m["risingPS"]-m["fallingPS"] for m in metrics],
                maxSpreadPS=max(m["worstSpreadPS"] for m in metrics),
                periodGroups=[m["periodGroups"] for m in metrics],
                rawSignals=[pulse_summary(m) for m in metrics],
                apertures=[m["pairs"] for m in metrics])


def pilot_fft(doc, info, samples, proof):
    observed = proof["observations"]
    require(len(observed) == info["jointPass"]-1 <= 3, "incorrect pilot group")
    if not observed:
        return measure(doc, info, samples, None)
    m = observed[-1]
    require(m["hz"] == 1000, "incorrect pilot type")
    item = measure(doc, info, samples, m["epoch"])
    errors = np.subtract(item["segmentsPS"], m["segmentsPS"])
    require(max(abs(errors)) <= 10 and abs(np.mean(errors)) <= 5, "raw edge vs clock mismatch")
    item["peakErrorPS"] = float(max(abs(errors)))
    return item


def return_phase(doc, info, samples, pilot, initial, start_tick):
    elapsed = [tick-start_tick for tick in info["referenceTicks"][0]]
    require(pilot["hz"] == 1000 and len(elapsed) == 4 and elapsed[0] > 0 and
            all(a < b for a, b in zip(elapsed, elapsed[1:])), "invalid return")
    item = measure(doc, info, samples, pilot["epoch"])
    changes = [p-initial["delayPS"] for p in item["segmentsPS"]]
    fraction = [math.remainder(p, 400) for p in item["segmentsPS"]]
    scatter = max(abs(p-item["delayPS"]) for p in item["segmentsPS"])
    require(item["minCoherence"] > .98, "inconsistent return")
    return dict(fromRound=4, elapsedTicks=elapsed, changesPS=changes, meanChangePS=sum(changes)/4,
                fractionalPS=item["residualPS"], segmentFractionalPS=fraction,
                maxScatterPS=scatter, minCoherence=item["minCoherence"], pulse=item,
                withinFractionalLimits=abs(item["residualPS"]) <= 12 and max(map(abs, fraction)) <= 20
                    and scatter <= 12)


def match(expected, actual):
    """Compare saved diagnostics to a fresh projection of the original ADC data."""
    if isinstance(expected, dict):
        require(isinstance(actual, dict) and expected.keys() == actual.keys(), "diagnostic keys")
        for key, value in expected.items():
            match(value, actual[key])
    elif isinstance(expected, list):
        require(isinstance(actual, list) and len(expected) == len(actual), "diagnostic length")
        for x, y in zip(expected, actual):
            match(x, y)
    elif type(expected) in (bool, int):
        require(type(expected) is type(actual) and expected == actual, "transition position or direction")
    else:
        require(type(actual) in (int, float) and abs(expected-actual) < 1e-6, "incorrect edge measurement")


def training(records, timing, report):
    require(len(records) == 2, "training partition")
    rows = [read(x, regression=True) for x in records]
    pairs, centers = [], []
    for i in range(2):
        a, b = [m["pairs"][i] for m in rows]
        pair = dict(oddMinusEvenCode=(a["oddMinusEvenCode"]+b["oddMinusEvenCode"])/2,
                    oddOverEven=math.sqrt(a["oddOverEven"]*b["oddOverEven"]),
                    skewPS=(a["skewPS"]+b["skewPS"])/2)
        pairs.append(pair)
        centers.append(sum(sum(m[field][2*i:2*i+2]) for field in ("low", "high") for m in rows)/8)
        for row in (a, b):
            require(abs(row["skewPS"]-pair["skewPS"]) < 15 and
                    abs(row["oddMinusEvenCode"]-pair["oddMinusEvenCode"]) < 1.5 and
                    abs(math.log(row["oddOverEven"]/pair["oddOverEven"])) < .025, "inconsistent training")
    epoch = timing[0][2]
    delay = [m["relativePS"]-((delta-epoch)*8-group)*800 for m, (group, _, delta) in zip(rows, timing)]
    mid = sum(delay)/2
    require(abs(mid) < 100000 and abs(delay[0]-mid) <= 12, "unstable training delay")
    match(pairs, report["corrections"])
    match(centers, report["centers"])
    fit = report["alignment"]
    require(fit["calibrationHz"] == 1000 and fit["cycleBranch"] == 0 and fit["periodPS"] == 1e9 and
            fit["clockEpoch"] == epoch and fit["pairs"] == report["corrections"], "training reference")
    match(mid, fit["delayPS"])
    return dict(trainingDelayPS=mid, trainingApertures=pairs)


def compare(raw, filtered, row, *, reference, group, delta_ticks):
    """Check the full saved diagnostics, then use independent correlation for acceptance."""
    before = read(raw, regression=True)
    after = read(filtered, corrected=True, regression=True)
    match(before, row["pulseBefore"])
    match(after, row["pulseAfter"])
    require(row["railCounts"] == [0]*4, "clipped edge")
    independent = []
    for x, r, y in [(raw, False, before), (filtered, True, after)]:
        other = read(x, corrected=r)
        require(abs(other["relativePS"]-y["relativePS"]) <= 10 and
                all(abs(a["skewPS"]-b["skewPS"]) <= 10 for a, b in zip(other["pairs"], y["pairs"])),
                "correlation and phase estimates disagree")
        independent.append(other)
    if reference:
        for data in (after, independent[1]):
            require(abs(data["relativePS"]) <= 20 and
                    all(abs(p["skewPS"]) < 15 and abs(math.log(p["oddOverEven"])) < .02 and
                        abs(p["oddMinusEvenCode"]) < 1.5 for p in data["pairs"]), "edge holdout")
    return dict(edgeCount=len(before["edges"]), delayBeforePS=independent[0]["relativePS"],
                **timing_summary(independent[0], group, delta_ticks), **pulse_summary(independent[1]),
                delayAfterPS=independent[1]["relativePS"], correctedPairs=independent[1]["pairs"])


def inspect_segment(raw, group, ticks):
    """Diagnose weak, clipped or missing edges without estimating any DAC setting."""
    readings = []
    for name, x in zip(("A0 even", "A0 odd", "B1 even", "B1 odd"), lanes(raw)):
        lo, hi = np.percentile(x[::64], (20, 80))
        item = dict(lane=name, spanCode=float(hi-lo), minimumCode=int(x.min()), maximumCode=int(x.max()),
                    railHits=int(np.count_nonzero((x <= -512) | (x >= 511))))
        if item["railHits"]:
            item["issue"] = "ADC rail"
        else:
            try:
                low, high, edges = positions(x)
                item.update(lowCode=low, highCode=high, edgeCount=len(edges))
            except ValueError as error:
                item["issue"] = str(error)
        readings.append(item)
    result = dict(lanes=readings)
    if any("issue" in a for a in readings):
        return result
    try:
        edge = read(raw)
        summary = timing_summary(edge, group, ticks)
        quality = min(e["minCoherence"] for e in edge["edges"])
        result.update(summary, **pulse_summary(edge), minCoherence=quality, pairs=edge["pairs"],
                      risingMinusFallingPS=edge["risingPS"]-edge["fallingPS"],
                      worstSpreadPS=edge["worstSpreadPS"])
        if quality <= .98:
            result["issue"] = "low edge coherence"
    except ValueError as error:
        result["issue"] = str(error)
    return result


def inspect_file(path, fixture=False):
    """Read one four-segment PFI archive, including one without a clock sidecar."""
    pair = ix.verify_paired
    require(path.is_file() and not path.is_symlink() and path.suffix == ".pxjoint" and
            path.stat().st_size == pair.BURST_SIZE, "expected a four-record .pxjoint file")
    rows = []
    with path.open("rb") as stream:
        doc = pair.header(stream.read(pair.HEADER), burst=True)
        stream.seek(0)
        info = pair.verify(stream, fixture=fixture, retain=rows)
    require(info["fixture"] == fixture and info["version"] >= 304 and len(rows) == 8 and
            len(info.get("pfi1Gates", [])) == 4 and info.get("jointPass") in range(1, 8),
            "missing PFI 1 gate metadata")
    n = info["jointPass"]
    report = dict(round=n, fixture=fixture, fileSHA256=ix.digest(path), pfi1GatesA=info["pfi1Gates"],
                  nominalSampleRateHz=2_500_000_000, clockHistoryChecked=False)
    if n == 1:
        report.update(openInputs=open_bench(rows))
        try:
            measure(doc, info, rows, None)
        except ValueError as error:
            report["issue"] = str(error)
        return report
    timing = list(ix.geometry(doc, info))
    epoch = timing[0][-1]
    segments = [inspect_segment(ix.weave(rows[i], rows[i+4]), group, ticks-epoch)
                for i, (group, _, ticks) in enumerate(timing)]
    report.update(segments=segments)
    if any("issue" in s or any("issue" in lane for lane in s["lanes"]) for s in segments):
        report["issue"] = "one or more segments lack a usable pair of edges"
    else:
        delays = np.array([s["delayFromReferencePS"] for s in segments])
        report.update(delayPS=float(delays.mean()), maxScatterPS=float(max(abs(delays-delays.mean()))))
        if report["maxScatterPS"] > 12:
            report["issue"] = "scatter exceeds 12 ps"
    return report


if __name__ == "__main__":
    import argparse
    import json
    from pathlib import Path

    cli = argparse.ArgumentParser(description="Inspect a single PFI 1 waveform record. Does not validate "
                                  "the clock history, adjust hardware or issue a calibration.")
    cli.add_argument("record", type=Path)
    cli.add_argument("--fixture", action="store_true", help="require generated test data instead of a DMA recording")
    args = cli.parse_args()
    report = inspect_file(args.record, args.fixture)
    print(json.dumps(report, indent=2, allow_nan=False))
    if "issue" in report:
        cli.exit(1, report["issue"]+"\n")
