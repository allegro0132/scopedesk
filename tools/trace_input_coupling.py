"""Validate the natural two-edge receiver with archived tables and NI 26.8.

This program runs only the Linux expert arithmetic and the virtual PCI
back end. There is no connection to DriverKit, DMA or a physical device.
"""
import argparse
import gc
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
from trace_ac_alias import verify as aliases
from trace_control_plan import mapping, Key, HIGH_Z, AC, DC
from trace_offset_builder import Offset
from trace_edge_binding import Attached
from trace_edge_levels import fp
from trace_frontend_commit import verify as kernel
from verify_sense import settings
from verify_calibration import validate
from verify_manual import centers, held_latch, held_row


def compare(opt, name, data, rows):
    raw=subprocess.run([opt.exe,'--mixed' if opt.mixed else '--hysteresis' if opt.hysteresis else '--position' if opt.position else '--load' if opt.load else '--coupling'],input=data,capture_output=True,check=True,timeout=30)
    image=(opt.ni/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    edge=Attached(image)
    edge.bind()
    offset=Offset(image)
    entries,gain,keys=mapping()
    sentinel=b'\x83'*0x700
    counters={}
    samples=commits=checks=0
    origins={}
    thresholds={}
    digest=sha256()

    def read(addr,kind='<f'):
        return struct.unpack_from(kind,data,addr)[0]

    for line in raw.stdout.splitlines():
        parts=line.split()
        mv,band,token,i,rising,level,dac,lo,hi,proof=map(int,parts[:10])
        center,span,low,high=map(float,parts[10:14])
        other=tuple(map(int,parts[14:])) if opt.mixed else None
        paths=((mv,band),other or (mv,band))
        term,mask=divmod(token>>24,4)
        tag=(token>>16)&255
        selector=(token>>10)&3
        percent=(0,1,5,10)[selector]
        if opt.mixed:
            assert other!=(mv,band) and len(other)==2 and i in (0,1)
        elif opt.hysteresis:
            assert percent and (tag==0 or 128<=tag<=208 and tag!=168)
        else:
            assert not percent
        if opt.position:
            assert 128<=tag<=208 and tag!=168 and (not term or mv<=5000)
        elif not opt.hysteresis and not opt.mixed:
            assert tag==0
            assert term in (1,2,3) if opt.load else not term and mask in (1,2,3)
        steps=tuple(n-4 for n in divmod(tag-128 if tag else 40,9))
        assert proof==held_latch(mv,mask,term,other=paths[1][0])
        p,volts,_,_=settings(data,mv,token,band,receive=True,other=other,version=152 if opt.mixed else 147 if opt.hysteresis else 144 if opt.position else 142 if opt.load else 139)
        assert p['levelMV']==level and p['input']==i and int(p['rising'])==rising
        assert p['offsetDAC'][i]==dac and [p['lowDAC'],p['highDAC']]==[lo,hi]
        assert abs(volts[0]-low)<1e-10 and abs(volts[1]-high)<1e-10
        mv,band=paths[i]
        width=mv/1000.
        ac=(mask>>i)&1
        z,mode,bw=held_row(i,mv,band,mask,term)
        origin=(mv,band,i,z,ac,steps[i])
        requested=width*steps[i]/32
        if origin not in origins:
            mid,actual,zero=[entries[Key(f,i,4,z,mode,bw,mv)] for f in (11,12,13)]
            values={114:read(gain[2*i,z,width]),11:read(mid,'<I'),13:read(zero)}
            code=offset.evaluate(i,width,requested,float(z),bw*1e6,AC if ac else DC,values)
            origins[origin]=(code,fp(offset.writes[0x198]),read(actual))
        assert origins[origin]==(dac,center,span)
        point=(i,rising,level,mv,band,z,mode,steps[i],percent)
        if point not in thresholds:
            s=10280 if rising else 10171
            coefs={t:(read(keys[i,s,t,0],'<I'),read(keys[i,s,t,1])) for t in (10469,10470)}
            edge.u.mem_write(edge.settings,sentinel)
            pair=edge.evaluate(i,rising,span,center,level/1000.,True,width,requested,coefs,width_v=width*percent/100)
            assert edge.writes[0xf0]&0xffffffff==10469+rising
            packed=struct.pack('<3I',*pair,2)
            assert edge.u.mem_read(edge.settings,0x700)==sentinel[:0x3a8]+packed+sentinel[0x3b4:]
            thresholds[point]=pair
        assert thresholds[point]==(lo,hi)
        assert abs((high if rising else low)-level/1000.)<=(.000751 if z==50 else .0007)*width
        identity=(paths,token)
        assert identity not in counters
        counters[identity]=point
        if opt.mixed:
            digest.update(struct.pack('<4I',*paths[0],*paths[1]))
        digest.update(struct.pack('<5Ii4I',mv,band,token,i,rising,level,dac,lo,hi,proof))
        if opt.hysteresis:
            if level or steps[i]:
                continue
        elif opt.position:
            assert steps[i] and abs(32*level-mv*steps[i])<=8*mv
            if level or abs(steps[i]) not in (1,4):
                continue
        elif not opt.mixed and level not in (0,mv//4,-(mv//4)):
            continue
        samples+=1
        if not opt.bus:
            continue
        if commits%16==0:
            gc.collect()
        inputs=[rows[50 if term&(1<<ch) else HIGH_Z,*paths[ch],(mask>>ch)&1] for ch in (0,1)]
        offsets,caps,_,_=centers(data,*paths[0],steps,mask=mask,term=term,other=other)
        assert offsets==p['offsetDAC']
        trace=[]
        checks+=kernel(opt.ni,inputs,i,rising,route=10,input_codes=list(zip(offsets,caps)),
                       thresholds=struct.pack('<3I',lo,hi,2),trace=trace)
        # High-Z DC uses the legacy zero receipt. Verify the two
        # physical command words independently for every input pair.
        bits=[(0 if mask&(1<<ch) else 2)|int(bool(term&(1<<ch)) and paths[ch][0]>=2000)
              for ch in (0,1)]
        latch=bits[0]|(bits[1]<<2)
        if term or mask:
            assert (proof&15,(proof>>4)&15)==(bits[0],latch)
        latches=[bits[0]]*(1+bool(term&1))+[latch]*(1+bool(term&2))
        assert [v for op,v in trace if op==0x25e0701]==latches
        # Reference selection must preserve the selected 50-ohm path.
        for ch,row in enumerate(inputs):
            words=[v for op,v in trace if op==0xf422410+(ch<<18)]
            assert words[-1]==(row[7]|((2 if i==ch else 1)<<32))
            assert len(words)==(3 if term&(1<<ch) else 2)
        commits+=1
    counts=(len(counters),len(thresholds),len(origins),samples)
    assert counts==((1740,1660,1122,1740) if opt.mixed else
                    (4656,4656,408,864) if opt.hysteresis else
                    (5328,5328,1056,1056) if opt.position else
                    (76464,19116,168,3024) if opt.load else (30024,10008,120,1080)),counts
    assert commits==(samples if opt.bus else 0)
    return dict(card=name,settings=len(counters),thresholdPairs=len(thresholds),
                centerRows=len(origins),commits=commits,kernelChecks=checks,
                comparisonSHA256=digest.hexdigest(),tableSHA256=sha256(data).hexdigest())


def main():
    if not __debug__:
        raise SystemExit('requires assertion checks')
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('ni',type=Path)
    p.add_argument('archive',type=Path)
    p.add_argument('--session',type=int,required=True)
    p.add_argument('--exe',type=Path,default=Path('build/tests/sense_choice'))
    p.add_argument('--bus',action='store_true')
    mode=p.add_mutually_exclusive_group()
    mode.add_argument('--load',action='store_true')
    mode.add_argument('--position',action='store_true')
    mode.add_argument('--mixed',action='store_true')
    mode.add_argument('--hysteresis',action='store_true')
    opt=p.parse_args()
    raw=json.loads((Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json').read_bytes())['rows']
    rows={(v[0],int(v[1]*1000),v[3] or 300,v[4]):v for v in raw}
    assert len(raw)==102 and len(rows)==102 and aliases(str(opt.ni))==198
    result=[]
    ids=set()
    for name in 'AB':
        report=json.loads((opt.archive/f'v{opt.session}-{name}-calibration.json').read_bytes())
        rid=report['registryID']
        assert rid not in ids
        ids.add(rid)
        result.append(compare(opt,name,validate(report,name,rid,opt.session),rows))
    print(json.dumps(dict(boards=result,sourceSession=opt.session,physicalInputsVerified=False,
                          deviceAccess=False),sort_keys=True,indent=2))


if __name__=='__main__':
    main()
