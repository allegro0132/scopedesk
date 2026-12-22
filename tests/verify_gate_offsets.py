"""Check the two held input paths on both simulated roles against the table."""
from struct import iter_unpack
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_analog import SUPPORTED_PRESET_VERSION as VERSION, SWEEP_ITEMS
from tools.verify_manual import centers
from tools.verify_sense import settings, relative_selector


def check(file, source):
    data = file.read_bytes()
    table = data[:28672]
    records = iter_unpack('<10I', data[28672:])
    valid = invalid = 0
    for i, a in enumerate(SWEEP_ITEMS):
        j = (i+11)%30
        b = SWEEP_ITEMS[j]
        field = 0xd000 + 30*i + j
        for first in range(-4, 5):
            for second in range(-4, 5):
                pos = (first, second)
                index = 0 if pos==(0,0) else 128+(first+4)*9+second+4
                for ac in range(4):
                    held = index + ac*256
                    offsets, caps, _, _ = centers(table, *a, pos, mask=ac, other=b)
                    for direction in range(4):
                        ch = direction&1
                        sign = -1 if direction<2 else 1
                        for step in (-100,-70,-1,0,1,70,100):
                            width = {100:0,70:3,1:2,0:1}[abs(step)]
                            k = 4096 | width<<10 | (step+100)<<2 | direction
                            role = ((1 if source else 2)<<28) | field<<12 | (k&4095)
                            req = (k>>8)<<26 | field<<8 | (k&255)
                            row = next(records)
                            assert row[:4] == (held<<16 | field,k,role,req)
                            assert row[6:] == (*offsets,*caps)
                            level = step/400 - pos[ch]/32
                            rearm = level+sign*(.025,.01,.05,.1)[width]
                            if source and (abs(level)>.25+1e-12 or abs(rearm)>.275+1e-12):
                                assert row[4:6] == (0,0)
                                invalid += 1
                                continue
                            if source:
                                raw, _, _, _, _ = relative_selector(k,(a,b),single=False,held=held)
                                cfg, _, _, _ = settings(table,a[0],raw,a[1],other=b,version=VERSION,receive=True)
                                assert row[4:6] == (cfg['lowDAC'],cfg['highDAC'])
                                assert list(offsets)==list(cfg['offsetDAC'])
                            else:
                                assert row[4:6] == (0,0)
                            valid += 1
    assert next(records,None) is None
    assert invalid==(60480 if source else 0) and valid+invalid==272160
    print(file.name, valid, 'accepted,', invalid, 'outside shifted range, 9720 independent front pairs')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv)!=2:
        raise SystemExit('verify_gate_offsets.py folder (assertions required)')
    for card in 'AB':
        check(Path(sys.argv[1])/(card+'-held.bin'), card=='A')
