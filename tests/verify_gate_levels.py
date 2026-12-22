"""Audit the shared START encoding and both calibrated front ends on saved fixtures."""
from pathlib import Path
from struct import iter_unpack
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_analog import SUPPORTED_PRESET_VERSION, SWEEP_ITEMS, pack_preset
from tools.verify_manual import centers
from tools.verify_sense import relative_selector, settings


def check(path, source, version):
    raw = path.read_bytes()
    table = raw[:28672]
    records = iter_unpack('<10I', raw[28672:])
    valid = denied = 0
    for a, x in enumerate(SWEEP_ITEMS):
        for b, y in enumerate(SWEEP_ITEMS):
            preset = pack_preset(*x, version) if x == y else 0xd000 + 30*a + b
            offsets, caps, _, _ = centers(table, *x, other=y)
            for bits in range(4096):
                step = ((bits >> 2) & 255) - 100
                if (a+11)%30 != b and step not in (-100, 0, 100):
                    continue
                row = next(records)
                key = 4096 + bits
                assert row[:2] == (preset, key) and row[6:] == (*offsets, *caps)
                rearm = step + (1 if bits&2 else -1)*(10, 4, 20, 40)[bits>>10]
                if step > 100 or abs(rearm) > 110:
                    assert row[2:6] == (0, 0, 0, 0)
                    denied += 1
                    continue
                role = ((1 if source else 2)<<28) | (preset<<12) | bits
                request = (key>>8)<<26 | preset<<8 | (key&255)
                assert row[2:4] == (role, request)
                if source:
                    raw_key, ch, rising, uv, _ = relative_selector(key, (x, y), single=False)
                    assert ch == bits&1 and rising == (bits&2 == 0)
                    assert uv == (x, y)[ch][0]*step*5//2
                    cfg, _, _, _ = settings(table, x[0], raw_key, x[1], version=version, receive=True,
                                             other=y if x!=y else None)
                    assert (cfg['input'],cfg['rising'],cfg['levelMV']) == (ch,rising,uv/1000)
                    assert row[4:6] == (cfg['lowDAC'], cfg['highDAC'])
                else:
                    assert row[4:6] == (0, 0)
                valid += 1
    assert next(records, None) is None and valid == 126480 and denied == 38160
    print(path.name, valid, 'accepted,', denied, 'excluded, codes and request words compared')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv)!=2:
        raise SystemExit('verify_gate_levels.py folder (assertions required)')
    for card in 'AB':
        check(Path(sys.argv[1])/(card+'-relative.bin'), card=='A', SUPPORTED_PRESET_VERSION)
