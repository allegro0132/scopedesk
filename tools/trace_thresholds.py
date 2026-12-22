"""Run the Linux NI-SCOPE 26.8 arithmetic behind saved-table threshold previews.

Called by tests/verify_thresholds.py after checking the Swift choices against
every legal point on each input. The typed calibration reads, DAC pair, mode
and two integer scaling paths run on virtual CPUs. No access to a PCI device.
"""

from collections import Counter
from hashlib import sha256
from math import isclose
from struct import pack, unpack_from

from trace_control_plan import mapping, Key, HIGH_Z, AC, DC
from trace_edge_binding import Attached
from trace_edge_levels import fp
from trace_offset_builder import Offset
from trace_vertical_scale import Scaling
from verify_analog import unpack_sweep
from verify_levels import conversion
from verify_sense import record_selector, relative_selector, settings


def check(directory, image, card, previews):
    assert __debug__ and len(previews) == (2016 if card == "A" else 1008)
    blob = (directory / "files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0").read_bytes()
    offset, edge, scale = Offset(blob), Attached(blob), Scaling(directory)
    edge.bind()
    table_hash = sha256(image).hexdigest()
    entries, gain, taps = mapping()
    digest = sha256()
    choices, scans, paths = Counter(), Counter(), {}
    blank = b"\x93" * 0x700
    maximum_error = 0.

    def value(position, kind="f"):
        return unpack_from("<" + kind, image, position)[0]

    def check_path(i, inputs, ac, load, steps):
        nonlocal maximum_error
        mv, band = inputs[i]
        span = mv / 1000.
        center = steps * span / 32
        ohms = 50 if load & (1 << i) else HIGH_Z
        band = 500 if ohms == 50 and band == 300 else band
        coupling = AC if ac & (1 << i) else DC
        key = i, mv, band, ohms, coupling, steps
        if key not in paths:
            # The high-impedance AC entries refer to DC calibration rows.
            row = DC if ohms == HIGH_Z else coupling
            mid, width, base = [entries[Key(field, i, 4, ohms, row, band, mv)] for field in (11, 12, 13)]
            fields = {114: value(gain[2*i, ohms, span]), 11: value(mid, "I"), 13: value(base)}
            dac = offset.evaluate(i, span, center, float(ohms), band * 1e6, coupling, fields)
            origin = fp(offset.writes[0x198])
            actual = value(width)
            signed = scale.calculate(actual, origin)
            left = scale.calculate(actual, origin, 2, 0x27e1)
            assert signed[0] == left[0]*64 and signed[1] == left[1] == origin
            assert signed[0] == actual/1024
            digest.update(pack("<6Iidd", i, mv, band, ohms, coupling, dac, steps, actual, origin))
            for code in range(-512, 512):
                volts = signed[1] + code*signed[0]
                assert volts == left[1] + (code << 6)*left[0]
                guess = origin*1000 + code*(signed[0]*1000)
                assert isclose(volts*1000, guess, rel_tol=1e-14, abs_tol=2e-11)
                maximum_error = max(maximum_error, abs(guess - volts*1000))
                digest.update(pack("<hd", code, volts))
            paths[key] = dac, origin, actual
        return paths[key]

    for p in previews:
        assert p["tableSHA256"] == table_hash and p["card"] == card
        assert p["applied"] is p["voltageVerified"] is False
        ch, up, pct = p["input"], p["rising"], p["hysteresisPercent"]
        held = p["pathKey"] >> 16
        ac, load = (held >> 8) & 3, held >> 10
        centers = divmod((held & 255) - 128, 9) if held & 255 else (4, 4)
        field = p["pathKey"] & 65535
        assert field == p["presetField"] and centers[ch]-4 == p["centerSteps"]
        inputs = unpack_sweep(field, p["version"])
        width = (0, 1, 5, 10).index(pct)
        side = int(not up) << 1 | ch
        if p["acquisition"] == "records" and p["version"] >= 224:
            assert p["stepUV"] == p["rangeMV"]//2
            key, channel, rising, nominal, percent = record_selector(p["step"], inputs, side, width, held)
            scans["fineRecords"] += int(p["step"] % 5 != 0)
        else:
            assert "stepUV" not in p
            tag = width << 10 | (p["step"] + 100) << 2 | side
            key, channel, rising, nominal, percent = relative_selector(tag, inputs, single=False, held=held)
        assert (channel, rising, nominal, percent) == (ch, up, p["nominalUV"], pct)
        plan, _, _, _ = settings(image, inputs[0][0], key, inputs[0][1], version=p["version"],
                                 receive=True, other=inputs[1] if inputs[1] != inputs[0] else None)
        scales = conversion(image, plan["offsetDAC"], inputs, ac, load)
        front = [check_path(i, inputs, ac, load, centers[i]-4) for i in (0, 1)]
        for i, (dac, zero, full) in enumerate(front):
            assert dac == plan["offsetDAC"][i]
            assert scales[i]["zeroMV"] == 1000*zero and scales[i]["mvPerCode"] == 1000*full/1024
        _, origin, actual = front[ch]
        span = p["rangeMV"]/1000.
        center = p["centerSteps"]*span/32
        direction = 10280 if up else 10171
        levels = {t: (value(taps[ch, direction, t, 0], "I"), value(taps[ch, direction, t, 1]))
                  for t in (10469, 10470)}
        edge.u.mem_write(edge.settings, blank)
        low, high = edge.evaluate(ch, up, actual, origin, nominal/1e6, True, span, center,
                                  levels, width_v=span*pct/100)
        expected = pack("<3I", low, high, 2)
        assert edge.u.mem_read(edge.settings, len(blank)) == blank[:0x3a8]+expected+blank[0x3b4:]
        assert (low, high) == (plan["lowDAC"], plan["highDAC"]) == (p["lowDAC"], p["highDAC"])
        assert edge.writes[0xf0] & 0xffffffff == 10469+int(up)
        for side, dac in enumerate((low, high)):
            mid, slope = levels[10469+side]
            predicted = origin + (dac-mid)*actual/slope
            field_name = "activeMV" if side == up else "rearmMV"
            assert isclose(predicted*1000, p[field_name], rel_tol=1e-14, abs_tol=2e-11)
        choices[p["acquisition"]] += 1
        scans["h" + str(pct)] += 1
        scans["falling" if not up else "rising"] += 1
        scans["ac"] += int(p["coupling"] == "AC")
        scans["wide50"] += int(p["bandwidthMHz"] == 500)
        scans["offset"] += int(p["centerSteps"] != 0)
        digest.update(pack("<IIIiiI", key, field, int(up), p["requestedUV"], nominal, int(p["shared"])))
        digest.update(expected)
    assert all(scans["h"+str(v)] == len(previews)//4 for v in (0, 1, 5, 10))
    assert scans["falling"] == scans["rising"] == len(previews)//2
    return dict(card=card, tableSHA256=table_hash, settingsSHA256=digest.hexdigest(),
                previewVersion=previews[0]["version"], requests=dict(choices), coverage=dict(scans),
                activeAndRearm=len(previews), frontPaths=len(paths), integerCodes=len(paths)*1024,
                maxScaleRoundoffMV=maximum_error)
