"""Compare the native preset planner with isolated NI 26.8 functions.

Inputs are numeric archives, including the real board-specific offset and
VCAP rows. No PCI access. The ADC trim words in this particular kernel
test use trace_frontend_commit's fixture. No ADC transfer or bandwidth
measurement is implied.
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


def relays(small=False,minimum=False,wide=False):
    rows=json.loads((Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json').read_bytes())['rows']
    assert len(rows)==102
    selections={}
    for row in rows:
        ohm,span,_,filt,ac,_,ident,word,latch,_=row
        if ohm!=HIGH_Z or ac or span not in ((20,50) if wide else (0.05,) if minimum else (0.1,0.2,0.5) if small else (1,2,5,10)):
            continue
        band=filt or 300
        assert ident=={20:6,175:15,300:18}[band] and latch==2
        assert (word>>32)==(16 if span in (0.05,0.1) else 8 if span in (0.2,2,20) else 4) and word&(1<<24)
        key=(int(span*1000),band)
        assert key not in selections
        selections[key]=row
    assert len(selections)==(6 if wide else 3 if minimum else 9 if small else 12)
    return selections


def check(opt,name,data,offset,edge,rows):
    native=subprocess.run([opt.exe,'--wide' if opt.wide else '--50mv' if opt.minimum else '--small' if opt.small else '--image'],input=data,capture_output=True,check=True,timeout=60)
    lines=native.stdout.splitlines()
    assert len(lines)==(600 if opt.wide else 60 if opt.minimum else 444 if opt.small else 1200)
    entries,gain,keys=mapping()
    def at(pos,kind='<f'):
        return struct.unpack_from(kind,data,pos)[0]
    sentinel=b'\x83'*0x700
    sessions=[]
    cursor=0
    for mv,band in sorted(rows):
        row=rows[mv,band]
        span=mv/1000.
        encoded=sha256()
        inputs=[]
        signed=[]
        reverse={}
        for i in (0,1):
            mid,actual,zero=[entries[Key(f,i,4,HIGH_Z,DC,band,mv)] for f in (11,12,13)]
            values={114:at(gain[2*i,HIGH_Z,span]),11:at(mid,'<I'),13:at(zero)}
            levels=[]
            for request in (0.,-span/8,span/8):
                levels.append(offset.evaluate(i,span,request,float(HIGH_Z),band*1e6,DC,values))
                if request==0.:
                    center=fp(offset.writes[0x198])
            cap=at(692+12*i+4*(int(mv>=2000)+int(mv>=20000)),'<I')
            inputs.append((levels[0],cap))
            fractions={2000:(0.0275,-0.025,-0.075),5000:(0.05,-0.0125,-0.075)}.get(
                mv,(0.0625,-0.025,-0.0875))
            for rise in (0,1):
                reverse[i,rise]=tuple(offset.evaluate(i,span,span*(-x if rise else x),
                                       float(HIGH_Z),band*1e6,DC,values) for x in fractions)
            signed.append((*levels,cap,center,at(actual)))
        serial=0
        margins=[]
        for seq in range(100):
            if seq<32 and (mv*(seq//8+2))%20:
                continue
            if seq>=32 and abs((seq//4-16)*5)>min(40,mv//125*5):
                continue
            fields=lines[cursor].split()
            cursor+=1
            v,b,word,k,i,rising,level,dac,up,down,cap,lo,hi=map(int,fields[:13])
            changes=tuple(map(int,fields[13:16]))
            assert changes==((0,0,0) if seq<32 else reverse[i,rising])
            center,actual,low,high=map(float,fields[16:])
            assert (v,b,k,word)==(mv,band,seq+1,row[7])
            assert (i,rising)==(seq%2,int(seq%4<2))
            expected=(mv*(seq//8+2)//20)*(1 if seq%8<4 else -1) if seq<32 else (seq//4-16)*5
            assert level==expected
            assert signed[i]==(dac,up,down,cap,center,actual)
            s=10280 if rising else 10171
            coefs={t:(at(keys[i,s,t,0],'<I'),at(keys[i,s,t,1])) for t in (10469,10470)}
            edge.u.mem_write(edge.settings,sentinel)
            width=0.09 if seq>=32 and mv==2000 else 0.
            pair=edge.evaluate(i,rising,actual,center,level/1000.,True,span,0.,coefs,width_v=width)
            assert pair==(lo,hi) and edge.writes[0xf0]&0xffffffff==10469+rising
            packed=struct.pack('<3I',lo,hi,2)
            assert edge.u.mem_read(edge.settings,0x700)==sentinel[:0x3a8]+packed+sentinel[0x3b4:]
            for j,x in enumerate((low,high)):
                middle,slope=coefs[10469+j]
                assert abs(x-center-actual*(pair[j]-middle)/slope)<1e-10
            assert abs((high if rising else low)-level/1000.)<=0.0007*span
            margins.append((high-low)*1024/actual)
            encoded.update(struct.pack('<QIIIi9I',word,k,i,rising,level,dac,up,down,cap,lo,hi,*changes))
            if opt.bus:
                if not seq%16:
                    gc.collect()
                serial+=kernel(opt.ni,[row,row],i,rising,route=10,thresholds=packed,input_codes=inputs)
        sessions.append(dict(rangeMV=mv,bandMHz=band,conditioner=hex(row[7]),kernelChecks=serial,
                             minSeparationCodes=min(margins),maxSeparationCodes=max(margins),
                             payloadSHA256=encoded.hexdigest()))
    assert len(lines)==cursor
    centered=len(rows)*(16 if opt.minimum else 32)
    return dict(card=name,centered=centered,full=cursor-centered,settings=sessions,
                kernelChecks=sum(x['kernelChecks'] for x in sessions))


def main():
    if not __debug__:
        raise SystemExit('run with assertions enabled')
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('ni',type=Path)
    p.add_argument('--exe',type=Path,default=Path('build/tests/bandwidth'))
    p.add_argument('--session',type=int,required=True)
    p.add_argument('--archive',type=Path,required=True)
    p.add_argument('--bus',action='store_true')
    modes=p.add_mutually_exclusive_group()
    modes.add_argument('--50mv',dest='minimum',action='store_true',help='50 mVpp DC presets')
    modes.add_argument('--wide',action='store_true',help='20 and 50 Vpp DC presets')
    modes.add_argument('--small',action='store_true',help='100, 200 and 500 mV DC presets')
    opt=p.parse_args()
    blob=(opt.ni/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    edge=Attached(blob)
    edge.bind()
    offset=Offset(blob)
    rows=relays(opt.small,opt.minimum,opt.wide)
    ids=set()
    result=[]
    for name in 'AB':
        report=json.loads((opt.archive/f'v{opt.session}-{name}-calibration.json').read_bytes())
        rid=report['registryID']
        assert rid not in ids
        ids.add(rid)
        image=validate(report,name,rid,opt.session)
        result.append(check(opt,name,image,offset,edge,rows))
    print(json.dumps(dict(session=opt.session,boards=result,selector=10 if opt.bus else None,physicalInputsVerified=False),
                     sort_keys=True,indent=2))


if __name__=='__main__':
    main()
