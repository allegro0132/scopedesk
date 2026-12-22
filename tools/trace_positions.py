"""Compare archived, numeric card data with NI's isolated offset and scale routines.
No device I/O, PCI access, register writes or external voltage references.
"""
import argparse
from hashlib import sha256
from itertools import product
import json
from pathlib import Path
import struct
import subprocess

from trace_control_plan import mapping, Key, HIGH_Z, DC
from trace_offset_builder import Offset
from trace_vertical_scale import Scaling
from trace_edge_levels import fp
from verify_calibration import validate
from verify_manual import centers, offset_steps
from verify_levels import levels


def compare(data, report, exe, expert, scaling,small=False,minimum=False,wide=False):
    rows, gains, _ = mapping()
    native = subprocess.run([exe, '--wide-positions' if wide else '--50mv-positions' if minimum else '--small-positions' if small else '--positions'], input=data, capture_output=True,
                            check=True, timeout=60).stdout.splitlines()
    assert len(native)==(486 if wide else 243 if minimum else 729 if small else 972)
    cursor = count = 0
    choices = range(-4, 5)
    summary = []

    def at(pos, typ='f'):
        return struct.unpack_from('<'+typ, data, pos)[0]

    for mv, band in product((20000,50000) if wide else (50,) if minimum else (100,200,500) if small else (1000,2000,5000,10000), (20,175,300)):
        info = dict(front=dict(rangeMV=mv,filterMHz=band), data=data, name=report['card'],
                    rid=report['registryID'], tableHash=report['sha256'], version=report['version'], origin='replay')
        digest = sha256()
        requested = {}
        max_error = 0.
        for i in (0,1):
            mid, actual, zero = [rows[Key(k,i,4,HIGH_Z,DC,band,mv)] for k in (11,12,13)]
            span = mv/1000.
            settings = {114:at(gains[2*i,HIGH_Z,span]),11:at(mid,'I'),13:at(zero)}
            for n in choices:
                target = span*n/32
                dac = expert.evaluate(i,span,target,float(HIGH_Z),band*1e6,DC,settings)
                origin = fp(expert.writes[0x198])
                a = scaling.calculate(at(actual),origin)
                b = scaling.calculate(at(actual),origin,2,0x27e1)
                assert a[:2]==a[2:] and b[:2]==b[2:] and a[0]==64*b[0] and a[1]==b[1]==origin
                scale = levels(info,dict(offsetDAC=[dac,dac]))['scales'][i]
                assert scale['mvPerCode']==1000*a[0] and scale['zeroMV']==1000*origin
                for code in range(-512,512):
                    ref = origin+code*a[0]
                    assert ref==b[1]+(code<<6)*b[0]
                    assert abs(1000*ref-(scale['zeroMV']+code*scale['mvPerCode'])) < 1e-10
                    count += 1
                max_error=max(max_error,abs(origin-target)*1000)
                requested[i,n] = dac
                digest.update(struct.pack('<Iidd',i,n,origin,a[0]))
        for a,b in product(choices,repeat=2):
            line=list(map(int,native[cursor].split()))
            cursor+=1
            values,caps,_,_=centers(data,mv,band,(a,b))
            assert line[:4]==[mv,band,a,b] and offset_steps(line[4],135 if wide else 130 if minimum else 126 if small else 123)==(a,b)
            assert line[4]&65535=={20000:0x3001,50000:0x3002}.get(mv,mv)+((20,175,300).index(band)<<14)
            assert line[5:]==values+caps and values==[requested[0,a],requested[1,b]]
            digest.update(struct.pack('<5I',*line[4:]))
        summary.append(dict(rangeMV=mv,bandMHz=band,settings=81,
                            largestRoundingMV=max_error,comparisonSHA256=digest.hexdigest()))
    assert count==(110592 if wide else 55296 if minimum else 165888 if small else 221184) and cursor==len(native)
    return dict(card=report['card'],tableSHA256=report['sha256'],pairs=cursor,values=count,profiles=summary)


def main():
    if not __debug__:
        raise SystemExit('assertions required')
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ni',type=Path)
    parser.add_argument('archive',type=Path)
    parser.add_argument('--session',type=int,required=True)
    parser.add_argument('--exe',type=Path,default=Path('build/tests/preflight_analog'))
    modes=parser.add_mutually_exclusive_group()
    modes.add_argument('--50mv',dest='minimum',action='store_true',help='only 50 mVpp')
    modes.add_argument('--wide',action='store_true',help='20 and 50 Vpp')
    modes.add_argument('--small',action='store_true',help='100, 200 and 500 mVpp')
    args=parser.parse_args()
    expert=Offset((args.ni/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes())
    scaling=Scaling(args.ni)
    ids=set()
    boards=[]
    for name in 'AB':
        report=json.loads((args.archive/f'v{args.session}-{name}-calibration.json').read_bytes())
        ids.add(report['registryID'])
        data=validate(report,name,report['registryID'],args.session)
        boards.append(compare(data,report,args.exe,expert,scaling,args.small,args.minimum,args.wide))
    assert len(ids)==2
    print(json.dumps(dict(sourceSession=args.session,deviceAccess=False,voltageVerified=False,
                          physicalInputsVerified=False,boards=boards),sort_keys=True,indent=2))


if __name__=='__main__':
    main()
