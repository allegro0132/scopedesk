"""Preflight all ten front-end presets from saved calibration tables only."""
import argparse
import json
import re
from pathlib import Path
import struct
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_analog import coefficients,full_width_mv, validate
from tools.calibration_map import layout, control_keys, Key, HIGH_Z, DC


def preflight(exe, data):
    source = (Path(__file__).resolve().parents[1]/'Shared/Headers/TopazAPI.h').read_text()
    api = int(re.search(r'PXIeStampAPI = (0x[0-9a-f]+)',source)[1],16)
    current = api-0x51600000+5
    emitted = subprocess.run([exe], input=data, capture_output=True, check=True, timeout=15)
    rows = emitted.stdout.splitlines()
    limits = {50:0, 100:0, 200:5, 500:20, 1000:40, 2000:40, 5000:40, 10000:40, 20000:40, 50000:40}
    valid = [(mv, key) for mv, lim in limits.items() for key in range(1,69)
             if abs(((key-1)//4-8)*5) <= lim]
    assert len(rows) == len(valid) == 464
    offsets = {k.key: k.offset for k in layout()}
    gains = {(d[0xb0], d[0x58]): pos for f, pos, _, d in control_keys()
             if f == 114 and d[0x40] == HIGH_Z}
    for n, row in enumerate(rows):
        mv, key, cap, center, up, down, low, high, *steps = map(int, row.split())
        assert (mv, key) == valid[n]
        level, mode = divmod(key-1, 4)
        i, rising = mode%2, mode<2
        span = mv/1000.
        b, thresholds = coefficients(data, i, rising, level_mv=5*(level-8), version=current, range_mv=mv,
                                     width_mv=full_width_mv(current,mv))
        assert [center, up, down] == b and [low, high] == thresholds
        capacitor = (692 if mv <= 1000 else 696 if mv < 20000 else 700) + 12*i
        assert cap == struct.unpack_from('<I', data, capacitor)[0]
        def adc(field, fmt):
            pos = offsets[Key(field, i, 4, HIGH_Z, DC, 20, mv)]
            return struct.unpack_from(fmt, data, pos)[0]
        gain = struct.unpack_from('<f', data, gains[2*i, span])[0]
        mid, zero = adc(11, '<I'), adc(13, '<f')
        sign = 1 if rising else -1
        returns = {2000:(.0275,-.025,-.075),5000:(.05,-.0125,-.075)}.get(mv,(.0625,-.025,-.0875))
        expected = [int((zero+sign*f*span)*gain+mid+.5) for f in returns]
        assert steps == expected
        chain = [up, *steps, down] if rising else [down, *steps, up]
        for pos,(first,last) in enumerate(zip(chain,chain[1:])):
            step = (first-last)*sign
            assert step > 0
            if mv in (2000,5000):
                limits = (.0975,.0525,.05,.05) if mv==2000 else (.075,.0625,.0625,.05)
                assert step <= gain * span * limits[pos]+1.000001
                assert step*1000 <= (up-down+1)*round(4000*limits[pos])+1000
        if mv==2000:
            # The two archived cards have their high-bit transition above
            # +55 mV and below +150 mV. The selected level is at most 40 mV.
            assert chain[1]<0x8000 and chain[2]<0x8000 and up>=0x8000
            assert (chain[3]<0x8000)==bool(rising)
            actual = [(code-mid)/gain-zero for code in chain]
            signed = (level-8)*.005
            assert (actual[1]-signed)*sign > .008 and (actual[2]-signed)*sign < -.008
    return len(rows)


if __name__ == '__main__':
    if not __debug__:
        sys.exit('enable assertions')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('exe', type=Path)
    parser.add_argument('archive', type=Path)
    parser.add_argument('--version', type=int, required=True)
    args = parser.parse_args()
    for name in 'AB':
        report = json.loads((args.archive/f'v{args.version}-{name}-calibration.json').read_bytes())
        image = validate(report, name, report['registryID'], args.version)
        n = preflight(args.exe, image)
        print(name, n, 'ranges, trigger pairs, capacitor, bias and reverse commands matched')
