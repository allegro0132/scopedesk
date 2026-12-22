"""Compare the 1/400 span analog trigger grid to NI-SCOPE 26.8.

The pinned expert image executes in a virtual CPU using numeric calibration
archives. No device, service, trigger line or network connection is used.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys
from trace_control_plan import mapping, Key, HIGH_Z, AC, DC
from trace_offset_builder import Offset
from trace_edge_binding import Attached
from trace_edge_levels import fp
from verify_calibration import validate
from verify_sense import settings

SPANS = (50,100,200,500,1000,2000,5000,10000,20000,50000)


def check(exe, name, data, offset, edge):
    proc=subprocess.run([exe,'--image'],input=data,capture_output=True,timeout=90)
    if proc.returncode:
        raise ValueError(proc.stderr.decode()[:300])
    rows=iter(proc.stdout.splitlines())
    entries,gain,keys=mapping()
    def at(position,kind='<f'):
        return struct.unpack_from(kind,data,position)[0]
    probe=b'\x83'*0x700
    digest=sha256()
    trials=added=fractional=0
    least_step=4096
    largest_ppm=0.
    for mv in SPANS:
        width=mv/1000.
        for band in (20,175,300):
            for source in (0,1):
                for up in (0,1):
                    direction=10280 if up else 10171
                    controls={t:(at(keys[source,direction,t,0],'<I'),at(keys[source,direction,t,1]))
                              for t in (10469,10470)}
                    for path in range(4 if mv<=5000 else 2):
                        z=50 if path>=2 else HIGH_Z
                        coupling=AC if path%2 else DC
                        table=DC if z==HIGH_Z else coupling
                        bw=500 if band==300 and z==50 else band
                        mid,actual,zero=(entries[Key(k,source,4,z,table,bw,mv)] for k in (11,12,13))
                        span=at(actual)
                        values={114:at(gain[2*source,z,width]),11:at(mid,'<I'),13:at(zero)}
                        bias=offset.evaluate(source,width,0.,float(z),bw*1e6,coupling,values)
                        center=fp(offset.writes[0x198])
                        previous=None
                        for n in range(-100,101):
                            line=next(rows).split()
                            a,f,key,i,rising,uv,b,lo,hi=map(int,line[:9])
                            full,midpoint,low,high=map(float,line[9:])
                            assert (a,f,i,rising,b,full,midpoint)==(mv,band,source,up,bias,span,center)
                            assert uv*400==1000*n*mv
                            assert (key>>24)==((path%2+4*(path//2))<<i)
                            fine=(n%2!=0 or uv%1000!=0)
                            assert (key>>12&15)==(14 if fine else 0)
                            row,volts,_,_=settings(data,mv,key,band,receive=True,version=159)
                            assert (row['input'],row['rising'],1000*row['levelMV'])==(i,bool(up),uv)
                            assert (row['lowDAC'],row['highDAC'],row['offsetDAC'][i])==(lo,hi,bias)
                            assert max(abs(volts[0]-low),abs(volts[1]-high))<1e-12
                            if fine:
                                try:
                                    settings(data,mv,key,band,receive=True,version=158)
                                except ValueError:
                                    pass
                                else:
                                    raise AssertionError('accepted by previous version')
                            level=uv/1e6
                            edge.u.mem_write(edge.settings,probe)
                            pair=edge.evaluate(i,rising,span,center,level,True,width,0.,controls)
                            packed=struct.pack('<3I',lo,hi,2)
                            assert pair==(lo,hi) and edge.writes[0xf0]&0xffffffff==10469+rising
                            assert edge.u.mem_read(edge.settings,len(probe))==probe[:0x3a8]+packed+probe[0x3b4:]
                            if previous is not None:
                                assert pair[up]>previous
                                least_step=min(least_step,pair[up]-previous)
                            previous=pair[up]
                            code_error=1e6*abs(level-volts[up])/width
                            assert code_error<=(751 if z==50 else 700)
                            largest_ppm=max(largest_ppm,code_error)
                            trials+=1
                            added+=int(fine)
                            fractional+=int(uv%1000!=0)
                            digest.update(struct.pack('<5Ii3I',mv,band,key,i,rising,uv,bias,lo,hi))
        print(name,mv,'mVpp',trials,'NI comparisons',file=sys.stderr,flush=True)
    assert not next(rows,None)
    assert (trials,added,fractional)==(82008,49248,37248)
    return dict(card=name,tableSHA256=sha256(data).hexdigest(),requests=trials,added=added,
                fractionalMV=fractional,smallestActiveDACStep=least_step,maxSetpointErrorPPM=largest_ppm,
                payloadSHA256=digest.hexdigest())


if __name__=='__main__':
    arg=argparse.ArgumentParser(description=__doc__)
    arg.add_argument('ni',type=Path)
    arg.add_argument('archive',type=Path)
    arg.add_argument('exe',type=Path)
    arg.add_argument('--session',type=int,default=108)
    opt=arg.parse_args()
    if not __debug__:
        raise SystemExit('Use Python without -O')
    blob=(opt.ni/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    assert sha256(blob).hexdigest()=='7b3aedbd3e28db8169d431a758f44171cab8c9de88fbec9830f50d7904e6fa00'
    edge=Attached(blob)
    edge.bind()
    offset=Offset(blob)
    ids=set()
    result=[]
    for card in 'AB':
        report=json.loads((opt.archive/f'v{opt.session}-{card}-calibration.json').read_bytes())
        rid=report['registryID']
        assert rid not in ids
        ids.add(rid)
        result.append(check(opt.exe,card,validate(report,card,rid,opt.session),offset,edge))
    print(json.dumps(dict(boards=result,sourceSession=opt.session,ni='26.8',deviceAccess=False,
                          physicalInputsVerified=False),sort_keys=True,indent=2))
