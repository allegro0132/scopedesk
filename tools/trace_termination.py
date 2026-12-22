"""Verify the full front-end cycle for mixed and dual 50-ohm requests.

Compares the SD200 serial implementation to NI-SCOPE 26.8 on virtual PCI.
All inputs are stored tables. No connection to a driver or a device.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
from trace_frontend import Inputs,mirror
from trace_cap_cycle import default_selection
from trace_control_plan import mapping, Key, HIGH_Z, AC, DC
from trace_offset_builder import Offset
from verify_calibration import validate
from verify_analog import unpack_sweep


def verify_cycle(opt,card,rows,prefix):
    table=json.loads((opt.archive/f'v{opt.session}-{card}-calibration.json').read_bytes())
    image=validate(table,card,table['registryID'],opt.session)
    sample=subprocess.run([opt.exe,'--mixed' if opt.mixed else '--saved'],input=image,capture_output=True,
                          check=True,timeout=120)
    assert (b'6552 valid settings, 3888 unsupported' if opt.mixed else
            b'17724 valid settings, 11436 unsupported') in sample.stderr
    q=Inputs()
    root=q.g(q.ch+8)
    original={pos:q.g(q.cfg+pos,4) for pos in (0,16,20,24,28,32)}
    assert original=={0:0,16:1,20:1000000,24:21,28:0,32:32768}
    settings,slopes,_=mapping()
    offset=Offset((opt.ni/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes())
    seen=set()
    series=sha256()
    commands=delays=loads=restores=0
    def read(addr,kind='<f'):
        return struct.unpack_from(kind,image,addr)[0]
    for raw in sample.stdout.splitlines():
        span,band,key,left,right,c0,c1,log,at_arm,writes,sent,us,*ops=map(int,raw.split())
        assert key not in seen and not len(ops)%2
        seen.add(key)
        trace=list(zip(ops[::2],ops[1::2]))
        actual=prefix[1:]
        assert prefix[0]==(0x2024c,16) and len(prefix)==10
        mask=key>>26
        ac=(key>>24)&3
        tag=(key>>16)&255
        paths=unpack_sweep(key&65535,150)
        assert 1<=mask<=3 and (span,band)==paths[0] and (paths[0]!=paths[1])==opt.mixed
        steps=tuple(v-4 for v in divmod(tag-128,9)) if tag else (0,0)
        assert opt.mixed or steps in ((0,0),(-4,3),(2,-1))
        inputs=[]
        for i,(bias,cap) in enumerate(((left,c0),(right,c1))):
            span,band=paths[i]
            z=50 if mask&(1<<i) else HIGH_Z
            mode=(ac>>i)&1
            width=span/1000
            assert z!=50 or span<5000 or (span==5000 and not steps[i])
            row=rows[z,span,0 if band==300 else band,mode]
            bw=band if z==HIGH_Z or band!=300 else 500
            slot=700 if z==50 or span>=20000 else 696 if span>=2000 else 692
            assert cap==read(slot+12*i,'<I')
            def lookup(k,kind='<f'):
                return read(settings[Key(k,i,4,z,AC if z==50 and mode else DC,bw,span)],kind)
            coeff={114:read(slopes[2*i,z,width]),11:lookup(11,'<I'),13:lookup(13)}
            assert bias==offset.evaluate(i,width,width*steps[i]/32,float(z),bw*1e6,AC if mode else DC,coeff)
            inputs.append(({0:row[5],16:mode,20:z,24:row[6],28:1,32:bias},cap,row[8]))
        a,b=inputs[0][2],inputs[1][2]<<2
        assert log==0x8000|(mask<<12)|a|((a|b)<<4)|(b<<8)
        for restore in (False,True):
            if restore:
                assert sum(reg!=0 for reg,v in actual)==at_arm
                assert q.g(root+0x2c0,1)==a|b
                actual.extend([(0x20e5c,0x80),(0x20e54,0x02520701),(0,10000)])
            for i in range(2):
                params,cap,_=inputs[i]
                q.p(q.cfg+0x74*i+8,0 if restore else cap,4)
                spi=q.apply(i,original if restore else params)
                for op,addr,value in spi:
                    if op=='R':
                        assert addr==0x20e58 and value==1
                    elif op=='W':
                        actual.append((addr,value))
                    else:
                        assert op in ('T','t') and value==2
                        if op=='T':
                            actual.append((0,addr))
                            delays+=1
                if mask&(1<<i):
                    if restore:restores+=1
                    else:loads+=1
        assert q.g(root+0x2c0,1)==0
        for i in range(2):
            assert mirror(q.g(root+0x218+i*0x28))==0x4111fd6dd
        assert trace==actual,(span,band,hex(key),len(trace),len(actual),
                              [(n,u,v) for n,(u,v) in enumerate(zip(trace,actual)) if u!=v][:4])
        assert writes==sum(addr!=0 for addr,v in actual) and sent==sum(addr==0x20e54 for addr,v in actual)
        assert us==sum(v for addr,v in actual if addr==0)
        series.update(struct.pack('<I',key))
        for addr,value in actual:
            series.update(struct.pack('<II',addr,value))
        commands+=len(actual)
    assert len(seen)==(6552 if opt.mixed else 684)
    assert loads==restores==(8232 if opt.mixed else 912)
    return dict(card=card,cycles=len(seen),loads=loads,restores=restores,channelTimers=delays,
                commandsAndDelays=commands,tableSHA256=sha256(image).hexdigest(),traceSHA256=series.hexdigest())


if __name__=='__main__':
    if not __debug__:
        raise SystemExit('requires assertions')
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('ni',type=Path)
    p.add_argument('archive',type=Path)
    p.add_argument('--session',type=int,required=True)
    p.add_argument('--mixed',action='store_true',help='verify all unequal range and filter pairs')
    p.add_argument('--exe',type=Path,default=Path('build/tests/termination'))
    opt=p.parse_args()
    src=Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json'
    rows={(r[0],int(1000*r[1]),r[3],r[4]):r for r in json.loads(src.read_bytes())['rows']}
    assert len(rows)==102
    prefix=default_selection()
    result=[verify_cycle(opt,n,rows,prefix) for n in 'AB']
    assert result[0]['tableSHA256']!=result[1]['tableSHA256']
    print(json.dumps(dict(boards=result,sourceSession=opt.session,physicalInputsVerified=False,
                          deviceAccess=False),indent=2,sort_keys=True))
