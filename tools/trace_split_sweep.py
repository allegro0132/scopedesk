"""Check both paths of the mode-4 high-Z sweep with NI 26.8 in a virtual device.

No host transport is opened. For each input, independently rebuild the
three offset DACs, center, compensation, relay word and rising comparator.
Use a mixed pair for every row of the kernel's simultaneous commit test.
"""
import argparse
import gc
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
from trace_control_plan import mapping, Key, HIGH_Z, DC
from trace_edge_binding import Attached
from trace_edge_levels import fp
from trace_offset_builder import Offset
from trace_presets import relays
from trace_frontend_commit import verify as kernel
from verify_calibration import validate
from verify_analog import pack_preset


def compare(opt,card,data,rows,edge,offset):
    native=subprocess.run([opt.exe,'--table'],input=data,capture_output=True,check=True,timeout=60)
    lines=native.stdout.splitlines()
    assert len(lines)==900
    entries,gain,keys=mapping()
    def at(pos,kind='<f'):
        return struct.unpack_from(kind,data,pos)[0]
    values={}
    choices=sorted(rows,key=lambda x:x[::-1])
    assert len(choices)==30
    for channel in (0,1):
        for mv,band in choices:
            span=mv/1000.
            mid,actual,zero=[entries[Key(f,channel,4,HIGH_Z,DC,band,mv)] for f in (11,12,13)]
            table={114:at(gain[2*channel,HIGH_Z,span]),11:at(mid,'<I'),13:at(zero)}
            dac=[]
            for request in (0.,-span/8,span/8):
                dac.append(offset.evaluate(channel,span,request,float(HIGH_Z),band*1e6,DC,table))
                if not request:
                    center=fp(offset.writes[0x198])
            cap=at(692+12*channel+4*(int(mv>=2000)+int(mv>=20000)),'<I')
            coefs={t:(at(keys[channel,10280,t,0],'<I'),at(keys[channel,10280,t,1])) for t in (10469,10470)}
            edge.u.mem_write(edge.settings,b'\x83'*0x700)
            threshold=edge.evaluate(channel,1,at(actual),center,0.,True,span,0.,coefs)
            assert edge.u.mem_read(edge.settings+0x3a8,12)==struct.pack('<3I',*threshold,2)
            values[channel,mv,band]=(rows[mv,band][7],*dac,cap,*threshold)
    digest=sha256()
    checks=commits=0
    for n,line in enumerate(lines):
        a,b=divmod(n,30)
        first,second=choices[a],choices[b]
        key=pack_preset(*first,149) if a==b else 0xd000+n
        x,y=values[(0,*first)],values[(1,*second)]
        assert tuple(map(int,line.split()))==(key,*x,*y)
        digest.update(struct.pack('<IQ6IQ6I',key,*x,*y))
        if not opt.bus:
            continue
        if not n%16:
            gc.collect()
        # Native qualification only changes the high-Z front end. The
        # original driver's virtual commit also programs ADC and trigger.
        source=(a+b)%2
        threshold=(x,y)[source][-2:]
        trace=[]
        checks+=kernel(opt.ni,[rows[first],rows[second]],source,1,route=10,
                       input_codes=[(x[1],x[4]),(y[1],y[4])],
                       thresholds=struct.pack('<3I',*threshold,2),trace=trace)
        assert [v for op,v in trace if op==0x25e0701]==[2,10]
        for i,settings in enumerate((x,y)):
            wires=[v for op,v in trace if op==0xf422410+(i<<18)]
            assert wires==[settings[0],settings[0]|((2 if source==i else 1)<<32)]
        commits+=1
    return dict(card=card,tableSHA256=sha256(data).hexdigest(),inputs=len(values),
                pairs=len(lines),mixed=870,comparisonSHA256=digest.hexdigest(),
                commits=commits,kernelChecks=checks)


def main():
    if not __debug__:
        raise SystemExit('requires assertions')
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('ni',type=Path)
    p.add_argument('archive',type=Path)
    p.add_argument('--session',type=int,required=True)
    p.add_argument('--exe',type=Path,default=Path('build/tests/split-sweep'))
    p.add_argument('--bus',action='store_true')
    opt=p.parse_args()
    blob=(opt.ni/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    edge=Attached(blob)
    edge.bind()
    offset=Offset(blob)
    rows={**relays(),**relays(True),**relays(minimum=True),**relays(wide=True)}
    ids=set()
    result=[]
    for card in 'AB':
        report=json.loads((opt.archive/f'v{opt.session}-{card}-calibration.json').read_bytes())
        rid=report['registryID']
        assert rid not in ids
        ids.add(rid)
        result.append(compare(opt,card,validate(report,card,rid,opt.session),rows,edge,offset))
    print(json.dumps(dict(boards=result,sourceSession=opt.session,deviceAccess=False,
                          physicalInputsVerified=False),sort_keys=True,indent=2))


if __name__=='__main__':
    main()
