"""Exercise 0x2773 with a nonzero trigger hysteresis on a virtual NI 26.8 CPU.

Inputs are either synthetic or a verified, local, redacted calibration archive.
No access to a device, service, or the network. Only summaries are printed.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess

from trace_control_plan import mapping, synthetic, Key, HIGH_Z, DC
from trace_offset_builder import Offset
from trace_edge_binding import Attached
from trace_edge_levels import fp
from verify_calibration import validate
from verify_analog import coefficients


def check(q, offset, name, data, exe, width_mv):
    rows=subprocess.run([exe],input=data,capture_output=True,check=True,timeout=30).stdout.splitlines()
    # Current preflight also emits the new small and wide ranges. Select
    # by range and require the entire 68-key grid in its original order.
    rows=[tuple(map(int, line.split())) for line in rows]
    records=[r for r in rows if r[0]==2000]
    assert len(records)==68 and all(len(r)==11 and r[1]==i+1 for i,r in enumerate(records))
    entries, gain, edge=mapping()
    def number(pos, kind='<f'):
        return struct.unpack_from(kind, data, pos)[0]
    blank=b'\x93'*0x700
    encoded=sha256()
    margins=[]
    for k, row in enumerate(records):
        level=5*(k//4-8)
        i,rising=k%2,k%4<2
        keybase=i,10280 if rising else 10171
        calibration={t:(number(edge[(*keybase,t,0)],'<I'),number(edge[(*keybase,t,1)]))
                     for t in (10469,10470)}
        middle,span,zero=[entries[Key(f,i,4,HIGH_Z,DC,20,2000)] for f in (11,12,13)]
        values={114:number(gain[2*i,HIGH_Z,2.]),11:number(middle,'<I'),13:number(zero)}
        bias=offset.evaluate(i,2.,0.,float(HIGH_Z),20e6,DC,values)
        center=fp(offset.writes[0x198])
        assert bias==row[3]
        def original(width):
            q.u.mem_write(q.settings,blank)
            pair=q.evaluate(i,rising,number(span),center,level/1000.,True,2.,0.,calibration,
                            width_v=width/1000.)
            serialized=struct.pack('<3I',*pair,2)
            assert q.u.mem_read(q.settings,0x700)==blank[:0x3a8]+serialized+blank[0x3b4:]
            assert q.writes[0xf0]&0xffffffff==10469+int(rising)
            return pair
        before=original(0)
        after=original(90)
        active=int(rising)
        assert before[active]==after[active]
        assert (before[1-active]-after[1-active])*(1 if rising else -1)>0
        assert tuple(row[6:8])==(after if width_mv else before)
        for width, expected in ((0,before),(90,after)):
            model=coefficients(data,i,rising,version=107,range_mv=2000,level_mv=level,
                               step_scale=True,width_mv=width)
            assert (model['lowDAC'],model['highDAC'])==expected
            if width:
                gap=model['highMV']-model['lowMV']
                assert 128 <= gap <= 162
                margins.append(gap/model['mvPerCode'])
        encoded.update(struct.pack('<5I',k+1,*before,*after))
    return dict(card=name, pairs=len(records), activeUnchanged=len(records),
                rearmChanged=len(records), requestMV=width_mv, backendSHA256=encoded.hexdigest(),
                minSeparationCodes=min(margins),maxSeparationCodes=max(margins))


def main():
    if not __debug__:
        raise SystemExit('assertions are required')
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('ni',type=Path)
    p.add_argument('--exe',type=Path,default=Path('build/tests/preflight_analog'))
    p.add_argument('--session',type=int)
    p.add_argument('--archive',type=Path,default=Path('build'))
    p.add_argument('--expect-mv',type=int,choices=[0,90],required=True)
    opt=p.parse_args()
    blob=(opt.ni/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    q=Attached(blob)
    q.bind()
    offset=Offset(blob)
    images=[]
    if opt.session is not None:
        ids=set()
        for name in 'AB':
            report=json.loads((opt.archive/f'v{opt.session}-{name}-calibration.json').read_bytes())
            rid=report['registryID']
            assert rid not in ids
            ids.add(rid)
            images.append((name,validate(report,name,rid,opt.session)))
    else:
        images=[('fixture',synthetic())]
    result=[check(q,offset,name,image,opt.exe,opt.expect_mv) for name,image in images]
    print(json.dumps(dict(session=opt.session,boards=result),sort_keys=True,indent=2))


if __name__=='__main__':
    main()
