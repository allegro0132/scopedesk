"""Check the native ScopeDesk comparison against every public input key."""

import argparse
import json
from pathlib import Path
import struct
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.calibration_map import AC, DC, HIGH_Z, control_keys, trim_cell
from tools.verify_calibration import fields, validate


def bits(value):
    return struct.unpack("<I", struct.pack("<f", value))[0]


def verify(app, root, version):
    for card in "AB":
        source = root / f"v{version}-{card}-calibration.json"
        report = json.loads(source.read_bytes())
        raw = validate(report, card, report["registryID"], version)
        data = fields(raw)
        slopes = {
            (x[0xB0], int(x[0x40]), round(x[0x58] * 1000)): struct.unpack_from("<f", raw, at)[0]
            for field, at, kind, x in control_keys()
            if field == 114 and kind == 7
        }
        expected = []
        for key in data:
            if key.field != 11 or key.mode != 4 or key.range_mv == 631:
                continue
            adc = 2 * key.channel
            columns = []
            for bank in (4, 0):
                mid, span, zero = (data[key._replace(mode=bank, field=f)] for f in (11, 12, 13))
                slope = slopes[adc, key.ohm, key.range_mv]
                center = int((mid + zero * slope) + 0.5)
                words = [struct.unpack_from("<I", raw, trim_cell(bank, f, adc))[0] for f in (90, 91, 92)]
                columns.extend([center, bits(span), bits(zero), adc, *words])
            band = 0 if key.bandwidth_mhz in (300, 500) else key.bandwidth_mhz
            for coupling in (DC, AC) if key.ohm == HIGH_Z else (key.coupling,):
                expected.append(
                    [key.channel, key.ohm, key.range_mv, int(coupling == AC), band, *columns]
                )
        actual = json.loads(subprocess.check_output([app, "--banks", source]))
        assert len(expected) == 204 and len(set(tuple(row[:5]) for row in expected)) == 204
        assert all(type(v) is int for row in actual for v in row)
        assert sorted(actual) == sorted(expected)
        print(
            f"v{version} {card}: {len(actual)} paths, both ADC banks, aliases and raw float bits matched"
        )


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("run without -O")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--version", type=int, required=True)
    args = parser.parse_args()
    verify(args.app, args.directory, args.version)
