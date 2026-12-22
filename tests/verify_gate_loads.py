"""Check termination and threshold choices without using the driver's key decoder."""
from pathlib import Path
from struct import iter_unpack
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_analog import SUPPORTED_PRESET_VERSION as VERSION, SWEEP_ITEMS, WIDE_CODES
from tools.verify_manual import centers
from tools.verify_sense import settings, relative_selector


def check(file, source):
    data = file.read_bytes()
    table = data[:28672]
    records = iter_unpack('<10I', data[28672:])
    wide = {v: k for k,v in WIDE_CODES.items()}
    accepted = excluded = limited = 0
    for i, a in enumerate(SWEEP_ITEMS):
        for j, b in enumerate(SWEEP_ITEMS):
            field = 0xd000 + 30*i + j if i!=j else wide.get(a[0],a[0]) + (i//10<<14)
            for pos in ((0,0), (4,-3), (-2,4)):
                index = 0 if pos==(0,0) else 128+9*(pos[0]+4)+pos[1]+4
                for ac in range(4):
                    for term in range(4):
                        held = index + 256*ac + 1024*term
                        valid = all(not term&(1<<ch) or span<5000 or (span==5000 and not pos[ch])
                                    for ch, (span, _) in enumerate((a,b)))
                        if valid:
                            offsets, caps, _, _ = centers(table, *a, pos, mask=ac, term=term, other=b)
                        for direction in range(4):
                            step = 70 if direction<2 else -70
                            k = 4096 | 3<<10 | (step+100)<<2 | direction
                            role = (1 if source else 2)<<28 | field<<12 | (k&4095)
                            req = (k>>8)<<26 | field<<8 | (k&255)
                            row = next(records)
                            assert row[:4] == (held<<16 | field, k, role, req)
                            if not valid:
                                assert row[4:] == (0,)*6
                                excluded += 1
                                continue
                            assert row[6:] == (*offsets, *caps)
                            ch = direction&1
                            level = step/400 - pos[ch]/32
                            rearm = level + (-.1 if direction<2 else .1)
                            if source and (abs(level)>.25 or abs(rearm)>.275):
                                assert row[4:6] == (0,0)
                                limited += 1
                                continue
                            if source:
                                raw = relative_selector(k,(a,b),single=False,held=held)[0]
                                cfg = settings(table,a[0],raw,a[1],version=VERSION,other=None if a==b else b,receive=True)[0]
                                assert row[4:6] == (cfg['lowDAC'], cfg['highDAC'])
                                assert list(offsets)==list(cfg['offsetDAC'])
                            else:
                                assert row[4:6] == (0,0)
                            accepted += 1
    assert next(records, None) is None
    assert accepted + excluded + limited == 900*3*4*4*4
    assert excluded == 57456 and limited == (27648 if source else 0)
    print(file.name, accepted, 'accepted,', excluded, 'outside load,', limited, 'outside trigger')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv)!=2:
        raise SystemExit('verify_gate_loads.py folder (assertions required)')
    for card in 'AB':
        check(Path(sys.argv[1])/(card+'-loaded.bin'), card=='A')
