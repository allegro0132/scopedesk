"""Evaluate centered, passive comparator choices using archived board tables.

Only NI 26.8 math and the virtual kernel bus are executed. The kernel trace
checks the threshold tail and relay selections. Its other commissioning
operands are test fixtures, never hardware requests.
"""
import argparse
import gc
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
from trace_control_plan import mapping, Key, HIGH_Z, DC
from trace_offset_builder import Offset
from trace_edge_binding import Attached
from trace_edge_levels import fp
from trace_frontend_commit import verify as kernel
from verify_calibration import validate


def frontend():
    rows=json.loads((Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json').read_bytes())['rows']
    assert len(rows)==102
    assert all(bool(row[7] & (1<<24)) == (row[0]==HIGH_Z) for row in rows)
    cold=[row for row in rows if row[7]==0x4111fd6dd]
    assert len(cold)==2 and {row[4] for row in cold}=={0,1}
    assert all(row[0]==HIGH_Z and row[1]==50 and row[3]==0 for row in cold)
    return {int(row[1]*1000):row for row in rows if row[0]==HIGH_Z and row[3]==20 and row[4]==0}


def check(opt,name,data,offset,edge,rows):
    image=subprocess.run([opt.exe,'--near' if opt.near else '--wide' if opt.wide else '--50mv' if opt.minimum else '--small' if opt.small else '--grid' if opt.fine else '--image'],input=data,capture_output=True,check=True,timeout=30)
    output=image.stdout.splitlines()
    legacy=list(range(1,33))
    grid=legacy+[256+8*(x-20)+k for x in range(21,50) if x%10 for k in range(8)]
    expanded=opt.near or opt.wide or opt.fine or opt.small or opt.minimum
    choices=list(range(512,516))+list(range(520,672)) if opt.near else grid if expanded else legacy
    def scale(k):
        return (k-512)//8 if k>=512 else 20+10*((k-1)//8) if k<=32 else 20+(k-256)//8
    expected=[(mv,band,k) for band in ((20,175,300) if expanded else (20,))
              for mv in ((50,100,200,500,1000,2000,5000,10000,20000,50000) if opt.near else (20000,50000) if opt.wide else (50,) if opt.minimum else (100,200,500) if opt.small else (1000,2000,5000,10000))
              for k in choices if scale(k)*mv%200==0]
    assert len(output)==len(expected)==(3840 if opt.near else 1488 if opt.wide else 192 if opt.minimum else 1512 if opt.small else 2976 if opt.fine else 128)
    if expanded:
        from trace_presets import relays
        from verify_sense import settings
        rows=relays(opt.small,opt.minimum,opt.wide)
        if opt.near:
            rows.update(relays(small=True))
            rows.update(relays(minimum=True))
            rows.update(relays(wide=True))
            assert len(rows)==30
    entries,gain,keys=mapping()
    def at(pos,kind='<f'):
        return struct.unpack_from(kind,data,pos)[0]
    encoded=sha256()
    sentinel=b'\x83'*0x700
    levels=[]
    serial=0
    for idx,line in enumerate(output):
        parts=line.split()
        mv,key,i,rising,level,dac,lo,hi=map(int,parts[:8])
        center,span,low,high=map(float,parts[8:])
        span_mv,band,token=expected[idx]
        assert mv==span_mv and key==token
        slot=token-512 if token>=512 else token-1 if token<=32 else token-256
        assert i==slot%2 and rising==int(slot%4<2)
        steps=scale(key)
        assert level==mv*steps//200*(1 if slot%8<4 else -1)
        if expanded:
            check,_,_,_=settings(data,mv,key,band,receive=opt.near,version=136 if opt.near else 135 if opt.wide else 130 if opt.minimum else 126 if opt.small else 124)
            assert check['levelMV']==level and check['lowDAC']==lo and check['highDAC']==hi
            assert check['offsetDAC'][i]==dac
        width=mv/1000.
        mid,actual,zero=[entries[Key(f,i,4,HIGH_Z,DC,band,mv)] for f in (11,12,13)]
        values={114:at(gain[2*i,HIGH_Z,width]),11:at(mid,'<I'),13:at(zero)}
        assert offset.evaluate(i,width,0.,float(HIGH_Z),band*1e6,DC,values)==dac
        assert center==fp(offset.writes[0x198]) and span==at(actual)
        s=10280 if rising else 10171
        coefs={t:(at(keys[i,s,t,0],'<I'),at(keys[i,s,t,1])) for t in (10469,10470)}
        edge.u.mem_write(edge.settings,sentinel)
        pair=edge.evaluate(i,rising,span,center,level/1000.,True,width,0.,coefs)
        assert pair==(lo,hi) and edge.writes[0xf0]&0xffffffff==10469+rising
        packed=struct.pack('<3I',lo,hi,2)
        assert edge.u.mem_read(edge.settings,0x700)==sentinel[:0x3a8]+packed+sentinel[0x3b4:]
        for j,v in enumerate((low,high)):
            middle,slope=coefs[10469+j]
            assert abs(v-center-span*(pair[j]-middle)/slope)<1e-10
        if opt.near:
            assert -0.157*width<=low<high<=0.157*width
        else:
            assert (0<low<high if level>0 else low<high<0)
        assert abs((high if rising else low)-level/1000.)<=0.0007*width
        encoded.update(struct.pack('<7Ii3I',mv,key,i,rising,dac,lo,hi,level,2,2*i,band))
        if opt.bus:
            if idx%16==0:
                gc.collect()
            options={}
            if opt.wide or opt.near:
                slot=700 if mv>=20000 else 696 if mv>=2000 else 692
                options=dict(route=10,input_codes=[(b,at(slot+12*ch,'<I')) for ch,b in enumerate(check['offsetDAC'])])
            serial+=kernel(opt.ni,[rows[mv,band] if expanded else rows[mv]]*2,i,rising,thresholds=packed,**options)
        levels.append((lo,hi,1000*min(abs(low),abs(high)),(high-low)*1024/span))
    return dict(card=name,choices=len(levels),dacMin=min(min(x[:2]) for x in levels),
                dacMax=max(max(x[:2]) for x in levels),minZeroDistanceMV=min(x[2] for x in levels),
                minSeparationCodes=min(x[3] for x in levels),kernelChecks=serial,
                payloadSHA256=encoded.hexdigest())


def main():
    if not __debug__:
        raise SystemExit('run with assertions enabled')
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('ni',type=Path)
    p.add_argument('--exe',type=Path,default=Path('build/tests/sense_choice'))
    p.add_argument('--session',type=int,required=True)
    p.add_argument('--archive',type=Path,required=True)
    p.add_argument('--bus',action='store_true')
    grids=p.add_mutually_exclusive_group()
    grids.add_argument('--near',action='store_true',help='two-edge receiver only, including zero')
    grids.add_argument('--wide',action='store_true',help='20 and 50 Vpp thresholds')
    grids.add_argument('--fine',action='store_true',help='all 248 thresholds on 1–10 V presets')
    grids.add_argument('--50mv',dest='minimum',action='store_true',help='50 mVpp, all integer mV settings')
    grids.add_argument('--small',action='store_true',help='100, 200 and 500 mVpp thresholds')
    opt=p.parse_args()
    blob=(opt.ni/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    edge=Attached(blob)
    edge.bind()
    offset=Offset(blob)
    rows=frontend()
    ids=set()
    result=[]
    for name in 'AB':
        report=json.loads((opt.archive/f'v{opt.session}-{name}-calibration.json').read_bytes())
        rid=report['registryID']
        assert rid not in ids
        ids.add(rid)
        image=validate(report,name,rid,opt.session)
        result.append(check(opt,name,image,offset,edge,rows))
    print(json.dumps(dict(session=opt.session,boards=result,physicalInputsVerified=False),
                     sort_keys=True,indent=2))


if __name__=='__main__':
    main()
