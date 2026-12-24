"""Read-only audit of a local SD200 clock-alignment session.

The hardware command is reconstructed from the numeric calibration tables,
not from host-provided step sizes. The optional FFT check in verify_interleave
compares these observations with the uncorrected input samples.
"""
import argparse
from hashlib import sha256
import json
import math
from pathlib import Path
import struct
from uuid import UUID

if __package__:
    from . import verify_paired as pair
    from .verify_calibration import validate
    from .verify_desk_setup import identical
else:
    import verify_paired as pair
    from verify_calibration import validate
    from verify_desk_setup import identical


WIRING = ("open", "same-initial", "same-shifted", "same-verify", "measure", "measure", "measure")
PULSE = ("pfi1-open", "pfi1-initial", "pfi1-shifted", "pfi1-verify", *("pfi1-return",)*3)
PERIOD_AS = 400_000_000
VERSIONS = (294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309)


def require(ok, label):
    if not ok:
        raise ValueError("Clock calibration: " + label)


SPLIT, SWAP, AGAIN = "split-a0-b1-10x", "swap-a0-b1-10x", "same-return"


def wiring(stage, version, label, prior):
    require(type(stage) is int and 1 <= stage <= len(WIRING) and version in VERSIONS, "clock group")
    if label in PULSE:
        require(version >= 304 and label == PULSE[stage-1] and
                prior == (None if stage == 1 else PULSE[stage-2]), "incorrect pulse sequence")
        return label
    if prior in PULSE:
        require(stage >= 5 and label == "measure" and prior == PULSE[stage-2], "pilot family changed")
    if label != WIRING[stage-1]:
        require(version >= 299 and ((label == SPLIT and stage in (5, 6)) or
                (label == SWAP and stage in (6, 7) and prior == SPLIT) or
                (label == AGAIN and stage >= 5)), "incompatible probe declaration")
    return label


def local(file):
    require(file.is_absolute() and file.resolve(strict=True) == file and file.is_file(),
            "expected a local regular file")
    return file


def read(file, limit=1 << 20):
    def unique(items):
        data = dict(items)
        require(len(items) == len(data), "duplicate JSON key")
        return data
    require(local(file).stat().st_size <= limit, "oversized metadata")
    return json.loads(file.read_bytes(), object_pairs_hook=unique)


def digest(file):
    h = sha256()
    with local(file).open("rb") as f:
        for part in iter(lambda: f.read(1 << 20), b""):
            h.update(part)
    return h.hexdigest()


def check_measurement(m):
    delay, hz, phases = m["delayPS"], m["hz"], m["segmentsPS"]
    require(set(m) == {"epoch", "hz", "delayPS", "segmentsPS", "maxScatterPS", "residualPS"} and
            type(m["epoch"]) is int and abs(m["epoch"]) < 1 << 61 and
            len(phases) == 4 and all(type(v) in (float, int) and math.isfinite(v)
                                     for v in [delay, hz, m["maxScatterPS"], m["residualPS"], *phases]) and
            (99.95e6 <= hz <= 100.05e6 or (hz == 1000 and abs(delay) < 100000)) and abs(delay) <= 5e11 / hz + 1e-6 and
            abs(sum(phases) / 4 - delay) < .01 and
            max(abs(x - delay) for x in phases) == m["maxScatterPS"] <= 12 and
            m["residualPS"] == math.remainder(delay, 400), "unstable or malformed measurement")


def change(a, b):
    require(abs(b["epoch"] - a["epoch"]) <= 1 and abs(b["hz"] / a["hz"] - 1) < 1e-4,
            "counter discontinuity or changed carrier")
    cycle = 2e12 / (a["hz"] + b["hz"])
    return math.remainder(math.remainder(b["delayPS"] - a["delayPS"], cycle), 400)


def plan(observations):
    require(0 <= len(observations) <= 3, "measurement count")
    for item in observations:
        check_measurement(item)
    if len(observations) < 2:
        return (100000 if observations else 0), None
    initial, trial = observations[:2]
    response = change(initial, trial)
    require(abs(abs(response) - 100) <= 15, "dither response")
    sign = 1 if response > 0 else -1
    y = -trial["residualPS"] * sign * 1000
    fs = int(math.copysign(math.floor(abs(y) + .5), y))
    require(-200000 <= fs <= 200000, "correction range")
    fit = dict(responsePS=response, sign=sign, commandFS=fs)
    if len(observations) == 2:
        return fs, fit
    final = observations[-1]
    require(abs(math.remainder(change(trial, final) - fs * sign / 1000, 400)) <= 15 and
            abs(final["residualPS"]) <= 12 and
            max(abs(math.remainder(x, 400)) for x in final["segmentsPS"]) <= 20,
            "pilot did not verify the sample phase")
    return 0, fit


def setting(numeric, previous, fs):
    slope, zero = struct.unpack_from("<fI", numeric, 8120)
    require(math.isfinite(slope) and slope > 0 and slope.is_integer(), "invalid slope")
    step_as = (10**18 + int(slope) // 2) // int(slope)
    require(10000 <= step_as <= 30000 and 0 < zero < 65535 and
            type(fs) is int and -200000 <= fs <= 200000, "invalid phase scale")
    limit = zero + (PERIOD_AS + step_as // 2) // step_as
    require(limit < 65535 and type(previous) is int and
            (zero <= previous <= limit or (previous == 0 and fs == 0)), "invalid previous shadow")
    if not previous or not fs:
        return zero, step_as, previous or zero
    delay = ((previous - zero) * step_as + fs * 1000) % PERIOD_AS
    return zero, step_as, zero + (delay + step_as // 2) // step_as


def receipt(r, table, ref, prior, step, fs):
    card, rid, version = (table[k] for k in ("card", "registryID", "version"))
    data = validate(table, card, rid, version)
    require(version in VERSIONS and card in ("A", "B") and type(step) is int and 1 <= step <= 4
            and (step == 1) == (prior == 0) and type(ref) is int and 0 < ref < (1 << 61) and
            (fs == 0 if card == "A" or step in (1, 4) else step == 3 or fs == 100000),
            "invalid stage or request")
    z, dt, code = setting(data, prior, fs)
    if step > 1 and (card == "A" or step == 2):
        require(prior == z, "zero is not established")
    if step == 3 and card == "B":
        require(prior == setting(data, z, 100000)[2], "missing test step")
    polls, elapsed = r["readyPolls"], r["elapsedUS"]
    changed = prior != code
    require(type(polls) is int and type(elapsed) is int and 0 <= elapsed < 1500000 and
            (2 <= polls <= 4000 and elapsed >= 572000 if changed else polls == 0),
            "mailbox or settle period")
    writes, reads = (5, 87 + polls) if changed else (0, 84)
    words = [0x51600000 + version - 5, int(rid, 16), (0x414c4700 | step) << 32 | (fs + 200000),
             ref, z | dt << 32, prior | code << 32, reads | writes << 32, polls | 2 << 32,
             elapsed, 0x100000001] + [0] * 6
    expected = dict(words=words, card=card, registryID=rid, tableSHA256=sha256(data).hexdigest(),
                    step=step, requestedFS=fs, prior=prior, code=code, zero=z, stepAS=dt,
                    reference=ref, reads=reads, writes=writes, readyPolls=polls, elapsedUS=elapsed)
    require(identical(r, expected), "oscillator receipt")
    return dict(OscStep=step, OscAmount=200000+fs, OscReference=ref, OscZero=z, OscStepAS=dt,
                OscPrior=prior, OscCode=code, OscReads=reads, OscWrites=writes, OscReadyPolls=polls,
                OscChecks=2, OscElapsed=elapsed, OscRestored=1, OscReady=1, OscFailure=0, OscAt=0, OscLast=0)


def evidence(proof, number, src, info, file_hash, old):
    """Verify an append-only observation chain and the two raw wire replies."""
    require(proof["fileSHA256"] == file_hash and (2 <= number <= 7) == (old is not None) and
            proof["verifiedAgainstPilot"] is (number >= 4), "wrong stage or data identity")
    obs = proof["observations"]
    require(len(obs) == min(number-1, 3) and (not old or
            identical(old["observations"], obs[:len(old["observations"])])), "changed pilot")
    if number <= 4 or info.get("pfi1Gates"):
        require(all((o["hz"] == 1000) == bool(info.get("pfi1Gates")) for o in obs), "wrong pilot source")
    fs, fit = plan(obs)
    expected = dict(fileSHA256=file_hash, observations=obs, receipts=proof["receipts"],
                    verifiedAgainstPilot=number >= 4)
    if old:
        expected["previousSHA256"] = old["fileSHA256"]
    if fit:
        expected["correction"] = fit
    require(identical(proof, expected) and len(proof["receipts"]) == 2, "controller evidence")
    if 2 <= number <= 4:
        ra, rb = info["referenceTicks"]
        require(obs[-1]["epoch"] == rb[0] - ra[0] and
                all(abs(y - x - obs[-1]["epoch"]) <= 1 for x, y in zip(ra, rb)),
                "observation on a different counter epoch")
    if number > 4:
        require(identical(proof["receipts"], old["receipts"]), "unexpected clock change")
        return None
    result = []
    for i, name in enumerate("ab"):
        table = src[name]["table"]
        prior = 0 if old is None else old["receipts"][i]["code"]
        result.append(receipt(proof["receipts"][i], table, info["referenceTicks"][i][-1],
                              prior, number, 0 if i == 0 else fs))
    return result


def bandwidth(version, presets):
    require(type(version) is int and version in VERSIONS and type(presets) is list and
            len(presets) == 2 and all(type(v) is int for v in presets) and presets[0] == presets[1],
            "inconsistent pilot inputs")
    if presets[0] == 1000:
        return 20
    require(version >= 295 and presets[0] == 0x83e8, "unknown pilot front")
    return 300


def counter_history(groups):
    """Report coarse trigger alignment independently of the ADC phase."""
    require(1 <= len(groups) <= len(WIRING) and all(
        len(g) == 2 and all(len(channel) == 4 and all(
            type(tick) is int and 0 < tick < 1 << 61 for tick in channel) for channel in g)
        for g in groups), "reference counter history")
    a, b = [[t for group in groups for t in group[k]] for k in range(2)]
    require(all(x < y for channel in (a, b) for x, y in zip(channel, channel[1:])),
            "non-monotone reference counters")
    offsets = [y-x for x, y in zip(a, b)]
    return dict(events=len(a), nominalTickPS=6400, spanTicks=[a[-1]-a[0], b[-1]-b[0]],
                initialDifferenceTicks=offsets[0], lastDifferenceTicks=offsets[-1],
                spreadTicks=max(offsets)-min(offsets),
                largestChangeTicks=max(abs(y-x) for x, y in zip(offsets, offsets[1:])))


def fft_response(observations, estimates, commands):
    """Compare the two B clock commands with changes on *subsequent* raw data.

    The verified receipts contain the quantized code. Pick its period branch
    nearest to the requested step. Never fit a new slope to the measured step.
    Rounds after the fourth may be DUT observations and cannot qualify a clock.
    """
    require(len(estimates) == len(observations) <= 3 and len(commands) == min(2, len(estimates)),
            "incomplete FFT phase history")
    if not estimates:
        return None
    checks = []
    results = []
    for m, item in zip(observations, estimates):
        points = item["segmentsPS"]
        center = item["delayPS"]
        require(len(points) == 4 and all(math.isfinite(x) for x in points) and
                abs(sum(points)/4 - center) < 1e-6 and item["minCoherence"] > .98,
                "incoherent raw phase")
        scatter = max(abs(p-center) for p in points)
        limit = max(abs(math.remainder(p, 400)) for p in points)
        checks.append(dict(epoch=m["epoch"], hz=m["hz"], delayPS=center))
        results.append(dict(fractionalPS=math.remainder(center, 400), peakFractionalPS=limit,
                            maxScatterPS=scatter))
    steps = []
    direction = None
    stable = all(r["maxScatterPS"] <= 12 for r in results)
    for j, (before, after) in enumerate(zip(checks, checks[1:])):
        cmd = commands[j]
        require(cmd["card"] == "B" and cmd["step"] == j+2, "wrong FFT step")
        requested = cmd["requestedFS"] / 1e3
        span = (cmd["code"]-cmd["prior"])*cmd["stepAS"] / 1e6
        quantized = requested + math.remainder(span-requested, 400)
        observed = change(before, after)
        if j == 0:
            require(requested == 100, "wrong dither")
            direction = 1 if observed > 0 else -1
        error = math.remainder(observed-direction*quantized, 400)
        steps.append(dict(fromRound=j+2, toRound=j+3, requestedPS=requested, codeDeltaPS=quantized,
                          measuredPS=observed, errorPS=error))
    final = results[-1]
    matched = bool(steps) and all(abs(step["errorPS"]) <= 15 for step in steps)
    verified = (len(steps) == 2 and matched and stable and
                abs(final["fractionalPS"]) <= 12 and final["peakFractionalPS"] <= 20)
    return dict(rawRounds=results, direction=direction, steps=steps, verified=verified)


def reference_train(words):
    """Extract checkpoint timing from a validated four-event sender receipt.

    The 22 values are elapsed host microseconds from the arm. They can
    locate a bad return but are never used to estimate ADC phase.
    """
    require(len(words) == 160 and words[13] == 34, "not the four-event A1 train")
    elapsed, completed = [], []
    for i in range(22):
        timing, data = words[56+2*i:58+2*i]
        require(all(type(x) is int and 0 <= x < 1 << 64 for x in (timing, data)),
                "checkpoint word")
        us = timing & 0xffffffff
        count = data >> 16 & 0xffff
        state = data & 0xffff
        expected = sum(i >= edge for edge in (3, 9, 15, 21))
        gap = 0 if not i else 2000 if i in (1, 4, 10, 16) else 30000
        require(count == expected and state == (10 if i == 21 else 5) and data >> 32 == 0xc03 and
                (elapsed[-1] if elapsed else 0) + gap <= us < 645000, "unexpected A1 pilot checkpoint")
        elapsed.append(us)
        completed.append(count)
    return dict(elapsedUS=elapsed, completed=completed)


def bench_group(note, info, words):
    """Summarize a group without publishing its device IDs, paths or numeric tables."""
    n = note["round"]
    shadow = []
    # Measurement groups inherit group four's receipts. Do not count
    # those as fresh transactions.
    if n <= 4:
        for r in note["oscillator"]["receipts"]:
            shadow.append({k: r[k] for k in ("card", "requestedFS", "prior", "code", "stepAS",
                                              "elapsedUS", "reads", "writes", "readyPolls")})
    return dict(round=n, wiring=note["declaredWiring"], acquisition=reference_train(words),
                pagesByCard=[s["pages"] for s in info["summaries"]],
                readsByCard=[s["physicalReads"] for s in info["summaries"]],
                referenceIntervalDifferences=[i["ticksB"] - i["ticksA"] for i in info["intervals"]],
                clockAfterCapture=shadow, fileSHA256=note["oscillator"]["fileSHA256"])


def chain(file, *, fft=None, bench=False):
    """Walk backwards by UUID, then validate forward from the disconnected group."""
    file = local(file)
    pending = []
    now = file
    for _ in WIRING:
        require(now.name == "AB.pxjoint" and str(UUID(now.parent.name)).upper() == now.parent.name,
                "invalid recording path")
        note = read(now.with_name("paired-probes.json"), 16384)
        n = note["round"]
        require(type(n) is int and 1 <= n <= len(WIRING) and
                (not pending or pending[-1][1]["round"] == n+1), "non-consecutive stages")
        pending.append((now, note))
        if n == 1:
            break
        uid = note["previousSession"]
        require(str(UUID(uid)).upper() == uid and uid != now.parent.name, "invalid predecessor")
        now = local(file.parent.parent / uid / "AB.pxjoint")
    require(pending[-1][1]["round"] == 1, "missing baseline")
    last, old, saved, public, prior, checks = [0, 0], None, None, None, None, []
    hashes, counters, commands, groups = [], [], [], []
    label = None
    for path, note in reversed(pending):
        n, version = note["round"], note["version"]
        revisit = bench and fft is not None and n > 4 and note["declaredWiring"] in (AGAIN, PULSE[-1])
        samples = [] if fft and (n <= 4 or revisit) else None
        with path.open("rb") as f:
            doc = pair.header(f.read(pair.HEADER), burst=True)
            f.seek(0)
            info = pair.verify(f, retain=samples)
        src = doc["source"]
        ids, bindings = info["registryIDs"], src["bindings"]
        require(version in VERSIONS and version == info["version"], "clock driver version")
        band = bandwidth(version, info["frontPresets"])
        require(info["jointPass"] == n and
                info["triggerChoice"] == 34 and info["triggerInput"] == "A1" and
                info["recordsPerCard"] == 4 and info["armsPerCard"] == 1 and
                len(set(ids)) == len(set(bindings)) == 2 and
                info["previousReferenceTicks"] == last, "invalid acquisition or rearm")
        identity = [bindings, ids, [[src[k][v] for v in ("trim", "table", "front")] for k in "ab"]]
        require(saved is None or identical(saved, identity), "changed devices or channel setup")
        saved = identity
        proof = note["oscillator"]
        label = wiring(n, version, note["declaredWiring"], label)
        pulse = label in PULSE
        require(pulse == bool(info.get("pfi1Gates")) and (not pulse or band == 300),
                "PFI declaration and hardware receipts disagree")
        expected = dict(command="desk-clock", version=version, round=n, registryIDs=ids,
                        bindings=bindings, file=str(path), declaredWiring=label,
                        externalInputs=[] if n == 1 else ["A0:10x", "B1:10x"], inputOhms=1000000,
                        rangeMVpp=1000, bandwidthMHz=band, coupling="DC", internalStep="A1 rising 0 mV",
                        backplane="PXI_Trig0", pfiOutputRequested=pulse, wiringVerified=False,
                        relativeDelayVerified=False, referenceTicks=info["referenceTicks"],
                        dataSHA256=[row["dataSHA256"] for row in info["summaries"]], oscillator=proof)
        if prior:
            expected["previousSession"] = prior
        require(identical(note, expected), "wiring or archive receipt")
        hashes.append(digest(path))
        fields = evidence(proof, n, src, info, hashes[-1], old)
        if fields is not None:
            public = fields
        counters.append(info["referenceTicks"])
        if bench:
            groups.append(bench_group(note, info, src["a"]["words"]))
            if pulse:
                groups[-1].update(nominalReferenceHz=1000, pfi1GatesA=info["pfi1Gates"])
                if n == 1 and samples is not None:
                    if __package__:
                        from .verify_pulse_clock import open_bench
                    else:
                        from verify_pulse_clock import open_bench
                    groups[-1]["openInputs"] = open_bench(samples)
        if revisit:
            if __package__:
                from .verify_interleave import return_phase
            else:
                from verify_interleave import return_phase
            groups[-1]["sameNodeReturn"] = return_phase(
                doc, info, samples, proof["observations"][2], checks[3], counters[3][0][0])
        elif samples is not None:
            checks.append(fft(doc, info, samples, proof))
            if n in (2, 3):
                commands.append(proof["receipts"][1])
        last = [row[-1] for row in info["referenceTicks"]]
        old, prior = proof, path.parent.name
    response = fft_response(proof["observations"], checks[1:], commands) if fft else None
    return dict(note=note, fields=public, report=info, hashes=hashes, independent=checks,
                triggerCounters=counter_history(counters), fftResponse=response, groups=groups)


def stopped_open(root, cards):
    """Recognize only the exact v302 open-input stop, never a usable pilot.

    The sender saw state 10 during the third return. The listener timed
    out waiting for the clean completion handoff. Both engines exited
    during configuration, before a bus master request or a data grant.
    The full acquisition has no restore receipt. It cannot be resumed.
    """
    if __package__:
        from .verify_desk_setup import verify
    else:
        from verify_desk_setup import verify
    root = Path(root).absolute()
    require(root.is_dir() and root.resolve(strict=True) == root and
            not (root / "clock-close.json").exists() and
            sorted(p.name for p in root.glob("phase-*-request.json")) == ["phase-1-request.json"] and
            local(root / "phase-1.json").stat().st_size == 0, "not the interrupted open stage")
    setup = verify(root, version=302, full_bandwidth=True)
    py = read(root / "analog-complete.json")
    sw = read(root / "host-analog-complete.json")
    require(setup["armed"] is False and identical(setup, read(root / "verified-setup.json")) and
            identical(sw, read(root / "after-cache.json")) and len(py["cards"]) == len(sw["cards"]) == 2,
            "unverified setup")
    ids = [c["registry_id"] for c in py["cards"]]
    require(identical(read(root / "phase-1-request.json"), dict(stage=1, wiring="open", prior=[], ids=ids)),
            "unexpected interrupted request")
    common = dict(Archived=0, BurstCount=4, EventBytes=0, EventFailure=28, EventFlags=0xc0,
                  EventStage=13, Failure=3, First=0, FirstSeek=0, Frames=0, FrontAt=0, FrontFailure=0,
                  IdleIssues=0, IdleStamp=0x402, IdleStopped=0xffff, IdleWave=0x40402, Last=0,
                  LinkAt=0, LinkFailure=0, LinkFlags=0, LinkMasterUS=0, LinkObserved=0, LinkStage=0,
                  OldCount=0, OldTimestampBytes=16, OpenRX=2, Pages=0, Pass=1, Phase=5, Preset=0x83e8,
                  Previous=0, ReadFailure=0, Ready=0, Restored=0, Retained=0, ReturnedPolls=0,
                  SeekPolls=0, SeekState=0, SeekWait=0, Stage=7, State=10, Tags=0, Transfers=0,
                  WaveFlags=0, WaveSeek=0, WaveSlot=0)
    roles = [
        dict(ArmedPolls=25, At=0x201f8, Choice=34, Control=17, ControlFlags=0x7c7f, EventAt=0x22a4,
             FrontChecks=0, FrontPhase=0, Observed=0xc03, Points=19, Records=0xffffffff,
             RouteRestored=1, Source=1, TX=0, TXOff=0),
        dict(ArmedPolls=0, At=0x210a8, Choice=0, Control=7, ControlFlags=0x7cff, EventAt=4,
             FrontChecks=3, FrontPhase=5, Observed=0, Points=4, Records=4, RouteRestored=0,
             Source=0, TX=0xffffffff, TXOff=0xffffffff),
    ]
    for i, (a, b) in enumerate(zip(py["cards"], sw["cards"])):
        p = a["probe"]
        require(identical(p, b["probe"]) and p["ProbeVersion"] == 302 and p["PCICommand"] == 0 and
                p["AnalogRangeMV"] == 1000 and p["AnalogBandwidthMHz"] == 300 and
                not any(k.startswith(("Osc", "Joint", "Rolling", "PFI1")) for k in p) and
                a["port"] == b["port"] == i + 2 and ids[i] == hex(b["registryID"]) and b["serviceID"] > 0,
                "unexpected preflight")
        for row in (a, b):
            row["probe"].update({"Joint" + k: v for k, v in {**common, **roles[i]}.items()})
    require(identical(sw, read(root / "host-phase-1-after.json")) and
            identical(py, read(root / "phase-1-after.json")) and identical(cards, py["cards"]),
            "unexpected stopped hardware or data transfer")
    return dict(version=302, rounds=0, verified=False, armed=True, clockCommands=0,
                eventBytes=0, pages=0, retained=0, senderCheckpoint=19, receiverRecords=4)


def audit(root, library, cards, version=294):
    end, host = read(root / "clock-end.json"), read(root / "clock-host.json")
    close = read(root / "clock-close.json", 16384)
    require(version in VERSIONS and version == close["version"] and len(cards) == len(host["cards"]) == 2
            and identical(end["cards"], cards) and host["errors"] == end["errors"] == []
            and all(host[k] is True for k in ("adcAlignmentOK", "capabilitiesOK", "identityOK", "probeOK"))
            and all(end[k] is True for k in ("adc_alignment_ok", "capabilities_ok", "identity_ok", "probe_ok")),
            "independent inventory")
    file = Path(close["file"])
    require(file.parent.parent == Path(library), "library path")
    result = chain(file)
    require(identical(close, result["note"]), "terminal receipt")
    info = result["report"]
    for i, (item, signed) in enumerate(zip(cards, host["cards"])):
        p = item["probe"]
        require(item["port"] == signed["port"] == i + 2 and
                item["registry_id"] == hex(signed["registryID"]) == close["registryIDs"][i] and
                signed["serviceID"] > 0 and hex(signed["serviceID"]) == close["bindings"][i] and
                identical(p, signed["probe"]) and p["ProbeVersion"] == version and p["PCICommand"] == 0 and
                all(p.get(k) == 1 for k in ("CalReady", "TrimReady", "AnalogReady", "CalRestored",
                                             "TrimRestored", "PatternMatched", "PatternRestored", "RecheckRestored")) and
                p["Recheck"] == 2 and p["AnalogRangeMV"] == 1000 and p["AnalogBandwidthMHz"] == close["bandwidthMHz"] and
                not any(v for k, v in p.items() if k.endswith(("Failure", "Retained"))) and
                not any(k.startswith(("Fast", "Stream", "Ring", "Input", "PFI1", "Rolling", "Manual", "Edge"))
                        for k in p), "device or channel changed")
        r = info["referenceTicks"][i]
        refs = pair.registry(i, info["summaries"][i]["physicalReads"], 34, info["frontPresets"][i], version, burst=True)
        refs.update(JointPass=close["round"], JointPrevious=info["previousReferenceTicks"][i],
                    JointFirst=r[0], JointLast=r[-1], JointArchived=1)
        require(identical(refs, {k: v for k, v in p.items() if k.startswith("Joint")}) and
                identical(result["fields"][i], {k: v for k, v in p.items() if k.startswith("Osc")}),
                "final driver publication")
    return dict(version=version, rounds=close["round"], verified=close["oscillator"]["verifiedAgainstPilot"])


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("file", type=Path)
    cli.add_argument("--fft", action="store_true", help="recheck the uncorrected pilot with NumPy")
    cli.add_argument("--bench", action="store_true", help="include per-group timing, DMA counts and clock "
                     "operations, plus raw same-node drift with --fft")
    args = cli.parse_args()
    fft_check = None
    if args.fft:
        if __package__:
            from .verify_interleave import pilot_fft as fft_check
        else:
            from verify_interleave import pilot_fft as fft_check
    trace = chain(args.file.absolute(), fft=fft_check, bench=args.bench)
    note = trace["note"]
    result = dict(round=note["round"], phase=note["oscillator"]["observations"],
                  verified=note["oscillator"]["verifiedAgainstPilot"],
                  triggerCounters=trace["triggerCounters"], independent=trace["independent"],
                  fftResponse=trace["fftResponse"])
    if args.bench:
        result.update(version=note["version"], bandwidthMHz=note["bandwidthMHz"],
                      rangeMVpp=note["rangeMVpp"], nominalReferenceHz=1000 if trace["groups"][0]["wiring"]==PULSE[0] else 100000000,
                      nominalSamplePeriodPS=400,
                      absoluteDelayVerified=False, groups=trace["groups"])
    print(json.dumps(result, indent=2, allow_nan=False))
    if args.fft and note["round"] >= 4 and not trace["fftResponse"]["verified"]:
        cli.exit(1, "Independent FFT did not confirm the hardware phase adjustment.\n")
