#!/usr/bin/env python3
"""Audit isolated clock checks against both paired Live phase receipts.

Only the interval between the internal SYNC and REF is reported. No common
front-panel edge, aperture time or skew is inferred from these events.
"""

import argparse
import json
import math
from pathlib import Path
import re
from statistics import mean, median, pstdev

from verify_live_bus import identity, require, uint

MASK = 0xffffffff


def pack(low, high):
    return low & MASK | high << 32


def flag(obj, name, expected):
    require(obj[name] is expected, name)


def integer(x, lo, hi):
    return type(x) is int and lo <= x <= hi


def phase_pair(controls):
    require(type(controls) is list and len(controls)==2, "two phase receipts")
    a, b = controls
    require(all(type(r) is dict and "sessionUS" in r for r in controls),
            "missing phase session (legacy receipts cannot establish a common epoch)")
    identity(a["id"], b["id"])
    require(a["sessionUS"]==b["sessionUS"] and a["step"]==b["step"], "different phase sessions")
    for role, r in enumerate(controls, 1):
        step = r["step"]
        require(integer(step,1,2) and integer(r["role"],role,role), "role or step")
        for k in ("sequence", "ordinal"):
            require(integer(r[k],1,MASK), k)
        require(integer(r["sessionUS"],1,(1<<63)-1) and integer(r["reference"],1,(1<<61)-1), "epoch")
        flag(r,"physicalPhaseMeasured",False)
        require(re.fullmatch("[a-fA-F0-9]{64}",r["tableSHA256"]), "table digest")
        zero, slope = r["zero"], r["stepAS"]
        require(integer(zero,1,65534) and integer(slope,10000,30000), "phase scale")
        fs = 100000 if step==2 and role==2 else 0
        prior = zero if step==2 else 0
        previous = zero if r['sequence']>1 else 0
        require(step==1 or r['sequence']>1, 'missing center')
        code = zero+(fs*1000+slope//2)//slope
        require(code<65535 and (r["fs"],r["previous"],r["code"])==(fs,previous,code), "phase command")
        did_set = int(code!=prior)
        ready = r["readyPolls"]
        require(integer(ready,2,4000) if did_set else integer(ready,0,0), "ready polls")
        reads, writes = 84+ready+3*did_set, 5*did_set
        require((reads,writes)==(r["reads"],r["writes"]), "phase access count")
        require(integer(r["elapsedUS"],572000*did_set,1499999), "settle interval")
        ticket = pack(0xc7000000|(role<<22)|(step<<19)|(200000+fs),r["ordinal"])
        command = pack(200000+fs,0x414c4700|step)
        words = [0x51600130,r["id"]["registryID"],command,r["reference"],pack(zero,slope),
                 pack(prior,code),pack(reads,writes),pack(ready,2),r["elapsedUS"],0x100000001,
                 0,0,ticket,pack(previous,r["sequence"]),0x53ac0000 if role==1 else 0x53ca0000,1000]
        require(r["words"]==words and all(uint(w) for w in r["words"]), "phase wire receipt")


def reading(obj, r, bounds, index, previous):
    lo,hi = bounds
    v = obj["words"]
    require(type(v) is list and len(v)==16 and all(uint(w) for w in v), "16 scalar words")
    require(integer(obj["index"],index,index), "sequence cursor")
    token = pack(0x53430000|index,r["sequence"])
    require(v[:6]==[0x51600130,r["id"]["registryID"],token,r["reference"],
                    pack(r["ordinal"],r["code"]),pack(lo,hi)] and v[15]==r["sessionUS"], "identity or sequence")
    elapsed, master = v[7]&MASK, v[7]>>32
    polls, checks = v[13]&MASK, v[13]>>32
    require(0<master<50000 and master<=elapsed<500000 and 3<=polls<=128 and 21<=checks<=2688, "budget")
    seen = v[14]>>32
    echo = (v[14]>>16)&255
    require(echo in (0,2) and v[14]&MASK==0x06007fff|(echo<<16)
            and seen&0x420==0x420 and not seen&~0x468, "incomplete")
    t = {w>>61:w&((1<<61)-1) for w in v[8:13]}
    require(set(t)=={2,3,4,5,7} and min(t.values())>0, "missing or repeated event")
    require(t[2]>previous and 0<t[3]-t[2]<=3125000 and 0<t[7]-t[2]<=3125000 and abs(t[7]-t[3])<=256, "event time")
    coarse, trail = (t[5]>>12)-t[3], t[4]-t[7]+t[2]
    require((coarse==-19 or 0<=coarse<128) and 66<=trail<=74, "counter bounds")
    phase, code, width = t[5]>>8&15, t[5]&255, hi-lo
    units = ((t[7]-t[3])*16-phase)*width+min(width,max(0,code-lo))
    require(v[6]==pack(units,width), "signed detector interval")
    expected = dict(armEcho=echo,start=t[2],reference=t[3],stop=t[4],sync=t[7],fine=t[5],phase=phase,rawCode=code,
                    width=width,units=units,elapsedUS=elapsed,masterUS=master,polls=polls,checks=checks)
    require(all(type(obj[k]) is int and obj[k]==val for k,val in expected.items()), "decoded fields")
    flag(obj,"clipped",not lo<code<hi)
    value = 400*units/width
    ps = obj["internalDelayPS"]
    require(type(ps) in (float,int) and math.isfinite(ps) and abs(ps-value)<1e-8, "picoseconds")
    return value,t[3]

def audit(controls, reports):
    phase_pair(controls)
    require(len(reports)>0, "no measurements")
    require(all(type(doc) is dict and integer(doc.get("role"),1,2) and
                type(doc.get("samples")) is list and 1<=len(doc["samples"])<=64 and
                all(type(s) is dict and integer(s.get("index"),1,64) for s in doc["samples"])
                for doc in reports), "malformed detector packet")
    result = []
    for r in controls:
        batch = [x for x in reports if x["role"]==r["role"]]
        if not batch:
            continue
        batch.sort(key=lambda x:x["samples"][0]["index"])
        lo,hi = batch[0]["lower"],batch[0]["upper"]
        require(integer(lo,60,199) and integer(hi,lo+1,200), "table interval")
        values, codes, clips, echoes, negative = [], [], 0, set(), 0
        previous = r["reference"]
        for doc in batch:
            require(doc["id"]==r["id"] and doc["tableSHA256"]==r["tableSHA256"], "binding")
            require(doc.get("tdcArm")=="Clock10Pulse" and doc["divider"]==125
                    and (doc["lower"],doc["upper"])==(lo,hi) and doc["phaseStep"]==r["step"]
                    and doc["phaseSequence"]==r["sequence"] and doc["dacCode"]==r["code"], "phase state")
            flag(doc,"samplePhaseMeasured",False)
            flag(doc,"externalSignalMeasured",False)
            require(type(doc["samples"]) is list and 1<=len(doc["samples"])<=64-len(values), "sample budget")
            for s in doc["samples"]:
                value, previous = reading(s,r,(lo,hi),len(values)+1,previous)
                values.append(value)
                negative += int(s["units"]<0)
                clips += int(s["clipped"])
                codes.append(s["rawCode"])
                echoes.add(s["armEcho"])
        require(len(echoes)==1, "arm echo changed")
        result.append(dict(port=r["id"]["port"],role=r["role"],count=len(values),clipped=clips,armEcho=echoes.pop(),
                           rawRange=[min(codes),max(codes)],meanPS=mean(values),
                           # tChuckDriverClient adds 100 ns to a zero-extended
                           # 32-bit numerator. Do not claim equivalence when our
                           # signed extension and the vendor ABI would differ.
                           signedOnly=negative,niUserMeanPS=None if negative else 100000+mean(values),
                           medianPS=median(values),sigmaPS=pstdev(values),
                           rangePS=[min(values),max(values)]))
    return dict(step=controls[0]["step"],sides=result,samplePhaseMeasured=False,
                externalSignalMeasured=False)


if __name__=="__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase",type=Path)
    parser.add_argument("measurements",nargs="+",type=Path)
    args = parser.parse_args()
    try:
        print(json.dumps(audit(json.loads(args.phase.read_bytes()),
                               [json.loads(p.read_bytes()) for p in args.measurements]), indent=2))
    except (KeyError, ValueError, TypeError, OverflowError, OSError) as e:
        parser.error(str(e))
