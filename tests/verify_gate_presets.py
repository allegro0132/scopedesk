"""Independent table check for a passive shared start, without a device."""
from functools import lru_cache
from pathlib import Path
from struct import iter_unpack
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_analog import SUPPORTED_PRESET_VERSION, SWEEP_ITEMS, coefficients, full_width_mv, pack_preset, unpack_sweep
from tools.verify_manual import centers


def verify(path, is_source, version):
    raw = path.read_bytes()
    assert len(raw) == 28672 + 30*30*68*40
    table = raw[:28672]
    grid = iter_unpack('<10I', raw[28672:])
    unique = set()
    blocked = 0

    @lru_cache(None)
    def trigger(channel, rising, level, span, band):
        _, codes = coefficients(table, channel, rising, version=version,
                                range_mv=span, band=band, level_mv=level,
                                width_mv=full_width_mv(version, span))
        return codes

    for a, x in enumerate(SWEEP_ITEMS):
        for b, y in enumerate(SWEEP_ITEMS):
            preset = pack_preset(*x, version) if x == y else 0xd000 + 30*a + b
            assert unpack_sweep(preset, version) == (x, y)
            offsets, caps, _, _ = centers(table, *x, other=y)
            for key in range(1, 69):
                row = next(grid)
                assert row[:2] == (preset, key)
                assert row[6:] == (*offsets, *caps)
                channel, rising = (key-1) & 1, (key-1) & 2 == 0
                level = ((key-1)//4 - 8)*5
                span, band = (x, y)[channel]
                if is_source and abs(level) > min(40, span//125*5):
                    assert row[2:6] == (0, 0, 0, 0)
                    blocked += 1
                    continue
                if preset == 1000:
                    role = 0x5160ba00 if is_source else 0x5160bb00
                    request = key
                else:
                    role = (0x31000000 if is_source else 0x32000000) | preset << 8
                    request = preset << 8 | key
                codes = trigger(channel, rising, level, span, band) if is_source else (0, 0)
                assert row[2:6] == (role | key, request, *codes)
                assert row[2] not in unique
                unique.add(row[2])
    assert next(grid, None) is None
    assert blocked == (19440 if is_source else 0)
    return unique


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("verify_gate_presets.py directory (assertions required)")
    folder, version = Path(sys.argv[1]), SUPPORTED_PRESET_VERSION
    a = verify(folder/'A-grid.bin', True, version)
    b = verify(folder/'B-grid.bin', False, version)
    assert len(a) == 41760 and len(b) == 61200 and a.isdisjoint(b)
    print("Shared start, 900 front ends per card, 41760 source and 61200 listener choices, 19440 rejected")
