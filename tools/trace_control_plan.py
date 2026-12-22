"""Compare every calibrated control key and DAC code, with no device access.

The C++ test receives only a local temporary numeric image. NI-SCOPE runs in
virtual memory with substituted environment, settings and calibration keys.
Optional card files must be redacted and verified by the original session.
"""
import argparse
from itertools import product
from pathlib import Path
import struct
import subprocess
import tempfile

from calibration_map import layout, control_keys, LOGICAL_BYTES, RANGES_MV, HIGH_Z, DC, AC, Key
from trace_offset_builder import Offset
from trace_edge_levels import Levels, fp


def mapping():
    entries = {item.key: item.offset for item in layout() if item.key.mode == 4 and item.key.field in (11,12,13)}
    slope, edge = {}, {}
    for field, pos, _, d in control_keys():
        if field == 114:
            slope[d[0xb0], d[0x40], d[0x58]] = pos
        if field == 10:
            edge[d[0x38], d[0x70], d[0x78], d[0x68]] = pos
    return entries, slope, edge


def synthetic():
    data = bytearray(LOGICAL_BYTES)
    entries, slope, edge = mapping()
    for key, pos in entries.items():
        v = {11:32100+pos%1501, 12:key.range_mv*(0.00098+(pos%37)/1e6),
             13:key.range_mv*(pos%31-15)/1e7}[key.field]
        struct.pack_into('<I' if key.field == 11 else '<f', data, pos, v)
    for (_, ohms, span), pos in slope.items():
        v = (48000.0 + pos % 371) / (1 if span <= 1 or ohms == 50 else 10 if span <= 10 else 100)
        struct.pack_into('<f',data,pos,v)
    for (_, _, _, k), pos in edge.items():
        struct.pack_into('<f' if k else '<I', data, pos, (2640+pos%137) if k else (1975+pos%120))
    return data


def inputs():
    for i, rising, bw, ohm in product((0, 1), (0, 1), (20, 175, 0), (50, HIGH_Z)):
        for ac in (0,1):
            for mv in RANGES_MV:
                if mv == 631 or (mv > 5000 and ohm == 50):
                    continue
                span = mv / 1000.
                setting = 0.0 if mv == 5000 and ohm == 50 else span * (-0.057 if rising else 0.061)
                off = setting
                for fraction in (-0.5,-0.486,0.,0.137,0.49,0.5):
                    yield i, ohm, ac, bw, mv, off, rising, off + fraction * span


def check(exe, data, blob, reverse=False, triggers=False):
    if triggers:
        records = [(i, HIGH_Z, 0, 20, mv, 0., rising, level/1000.)
                   for mv in (1000, 2000, 5000, 10000)
                   for i, rising in product(range(2), repeat=2)
                   for level in range(-40, 41, 5)]
        assert len(records) == 272
    elif reverse:
        records=[(i,HIGH_Z,0,20,mv,(-1 if rising else 1)*v*(mv/1000.),rising,0.)
                 for mv in (1000,2000,5000,10000)
                 for i,rising in product(range(2),repeat=2)
                 for v in ((.125,.0275,-.025,-.075,-.125) if mv==2000
                           else (.125,.05,-.0125,-.075,-.125) if mv==5000
                           else (.125,.0625,-.025,-.0875,-.125))]
        assert len(records)==80
    else:
        records = list(inputs())
        assert len(records) == 2448
    with tempfile.TemporaryDirectory() as tmp:
        table = Path(tmp)/'numeric.bin'
        table.write_bytes(data)
        # The preview resolves high-Z AC aliases before asking the C++
        # numeric reader for the canonical row (trace_ac_alias.py).
        def canonical(row):
            return (*row[:2],0,*row[3:]) if row[1] == HIGH_Z else row
        payload = ''.join(' '.join(map(str, canonical(row)))+'\n' for row in records)
        result = subprocess.run([str(exe.resolve()),str(table)],input=payload,
                                capture_output=True,text=True,check=True,timeout=45)
    lines = result.stdout.splitlines()
    assert len(lines) == len(records)
    entries, slope, edge = mapping()
    offset, comparator = Offset(blob), Levels(blob)
    def read(pos, kind='<f'):
        return struct.unpack_from(kind, data, pos)[0]
    previous = None
    for seq, (row, text) in enumerate(zip(records, lines)):
        i, ohms, ac, bw, mv, off, rising, level = row
        band = bw or (500 if ohms == 50 else 300)
        span = mv / 1000.
        coupling = AC if ac else DC
        p = slope[2*i,ohms,span]
        m, r, z = [entries[Key(k,i,4,ohms,DC if ohms == HIGH_Z else coupling,band,mv)] for k in (11,12,13)]
        q = [edge[i,10280 if rising else 10171,t,k] for t in (10469,10470) for k in (0,1)]
        words = text.split()
        observed = list(map(int,words[:14]))
        assert observed[:11] == [1,band,2*i,p,m,r,z,*q], (seq,row[:-1],observed[:3])
        if previous != row[:-1]:
            values = {114:read(p), 11:read(m,'<I'), 13:read(z)}
            bias = offset.evaluate(i,span,off,float(ohms),band*1e6,coupling,values)
            actual = fp(offset.writes[0x198])
            previous = row[:-1]
        levels = {10469:(read(q[0],'<I'),read(q[1])),10470:(read(q[2],'<I'),read(q[3]))}
        wanted = comparator.evaluate(i,rising,read(r),actual,level,True,span,off,levels)
        assert observed[11:] == [bias,*wanted], ('DAC mismatch',seq,row)
        center, width, lo, hi = map(float,words[14:])
        assert center == actual and width == read(r) and lo < hi, ('scale mismatch',seq)
    return len(lines)


if __name__=='__main__':
    if not __debug__:
        raise SystemExit("Assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument('directory',type=Path)
    parser.add_argument('--exe',type=Path,default=Path('build/tests/tomic_tables'))
    parser.add_argument('--session',type=int)
    subset = parser.add_mutually_exclusive_group()
    subset.add_argument('--triggers', action='store_true', help='Check all 68 zero-offset edge settings per preset')
    subset.add_argument('--reverse',action='store_true',help='Check just the reverse staircase on both inputs and slopes')
    args = parser.parse_args()
    blob = (args.directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    if args.session:
        from verify_calibration import inspect_pair, validate, NativePair
        pair = NativePair(args.session,Path('build'))
        inspect_pair(pair,pair.run())
        images = [(name,validate(pair.read(name+'-calibration'),name,rid,args.session))
                  for name,rid in zip('AB',pair.ids)]
    else:
        images = [('synthetic',synthetic())]
    for label, image in images:
        print(label,check(args.exe, image, blob,args.reverse,args.triggers),'NI/C++ offset, low and high DAC codes, ranges and key sets')

