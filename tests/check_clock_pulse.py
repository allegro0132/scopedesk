#!/usr/bin/env python3
"""Exercise the independent checker for internal clock pulse receipts."""
from copy import deepcopy
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tools"))
from verify_clock_pulse import audit, pack


def fixture(role,step):
    card = dict(registryID=600+role,serviceID=700+role,switchID=100,controller=200,
                port=5-role,bdf="3:%d.0"%role)
    seq, n, ts = step+3, 3+step, 2**43+50000*role
    zero, slope = 22000,20000
    fs = 100000 if (role,step)==(2,2) else 0
    code = zero+fs//20
    prior = zero if step==2 else 0
    ready,reads,writes,elapsed = (0,84,0,300) if prior==code else (5,92,5,600000)
    ticket = pack(0xc7000000|(role<<22)|(step<<19)|(200000+fs),n)
    control = dict(id=card,tableSHA256=str(role)*64,step=step,role=role,ordinal=n,
                   sequence=seq,sessionUS=900,reference=ts,previous=zero,code=code,fs=fs,
                   stepAS=slope,zero=zero,readyPolls=ready,reads=reads,writes=writes,
                   elapsedUS=elapsed,physicalPhaseMeasured=False)
    control["words"] = [0x51600130,card["registryID"],pack(200000+fs,0x414c4700|step),
                        ts,pack(zero,slope),pack(prior,code),pack(reads,writes),pack(ready,2),
                        elapsed,0x100000001,0,0,ticket,pack(zero,seq),
                        0x53ac0000 if role==1 else 0x53ca0000,1000]
    samples=[]
    for k in range(1,65):
        start = ts+10000*k
        ref = start+256
        raw = (70,73,101,171,190)[k%5]
        fine = (ref-19)<<12|5<<8|raw
        delta = 1 if k%2 else -1
        units = (16*delta-5)*98+min(171,max(73,raw))-73
        words = [0x51600130,card["registryID"],pack(0x53430000|k,seq),ts,pack(n,code),
                 pack(73,171),pack(units,98),pack(12000,1300),2<<61|start,
                 3<<61|ref,7<<61|(ref+delta),5<<61|fine,4<<61|322,
                 pack(3,23),pack(0x7fff,0x420),900]
        samples.append(dict(index=k,start=start,reference=ref,sync=ref+delta,stop=322,
                            fine=fine,rawCode=raw,phase=5,units=units,width=98,
                            internalDelayPS=400*units/98,clipped=raw!=101,words=words,
                            checks=23,polls=3,elapsedUS=12000,masterUS=1300))
    return control,[dict(id=card,tableSHA256=control["tableSHA256"],lower=73,upper=171,divider=125,tdcArm="Clock10Pulse",
                         phaseStep=step,phaseSequence=seq,dacCode=code,role=role,
                         samples=chunk,samplePhaseMeasured=False,externalSignalMeasured=False)
                    for chunk in (samples[5:],samples[:5])]


def reject(pair,rows):
    try:
        audit(pair,rows)
    except ValueError:
        return
    raise AssertionError("accepted broken clock receipts")


for stage in (1,2):
    tx,a = fixture(1,stage)
    rx,b = fixture(2,stage)
    pair = [tx,rx]
    result = audit(pair,a+b)
    assert len(result["sides"])==2
    assert all(s["count"]==64 and s["clipped"]==51 for s in result["sides"])
    assert not result["samplePhaseMeasured"] and not result["externalSignalMeasured"]
    reject(pair,[])
    reject(pair,a+a)
    reject(pair,a[:1])
    reject(pair,[a[1],b[0]])
    reject(pair,[fixture(1,3-stage)[1][1]])
    for report in (a[1],b[1]):
        assert audit(pair,[report])["sides"][0]["count"]==5
        for i in range(16):
            bad = deepcopy(report)
            bad["samples"][2]["words"][i]=0
            reject(pair,[bad])
            controls = deepcopy(pair)
            controls[report["role"]-1]["words"][i] ^= 1<<31
            reject(controls,[report])
        for key in ("tableSHA256","phaseStep","phaseSequence","dacCode","role","upper","lower","divider"):
            reject(pair,[dict(report,**{key:0})])
        reject(pair,[dict(report,tdcArm="PFI0")])
        reject(pair,[dict(report,samplePhaseMeasured=True)])
        reject(pair,[dict(report,externalSignalMeasured=True)])
        for key in report["samples"][0]:
            if key=="words":
                continue
            bad = deepcopy(report)
            row = bad["samples"][0]
            row[key] = row[key]+1
            reject(pair,[bad])
print("Internal clock receipts: 256 signed intervals, saturation, duplicate, word and phase binding checks passed")
