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
    require(all(type(r["words"]) is list and len(r["words"])==16 for r in (a,b)), "control words")
    preset = a["words"][15]
    require(preset in (1000,1000|0x4000,1000|0x8000) and b["words"][15]==preset, "mixed input filters")
    band = preset&0xc000
    require(a["sessionUS"]==b["sessionUS"] and a["step"]==b["step"], "different phase sessions")
    for role, r in enumerate(controls, 1):
        step = r["step"]
        require(integer(step,1,6) and step!=5 and integer(r["role"],role,role), "role or step")
        for k in ("sequence", "ordinal"):
            require(integer(r[k],1,MASK), k)
        require(integer(r["sessionUS"],1,(1<<63)-1) and integer(r["reference"],1,(1<<61)-1), "epoch")
        flag(r,"physicalPhaseMeasured",False)
        require(re.fullmatch("[a-fA-F0-9]{64}",r["tableSHA256"]), "table digest")
        zero, slope = r["zero"], r["stepAS"]
        require(integer(zero,1,65534) and integer(slope,10000,30000), "phase scale")
        require(r["sequence"]>=min(4,step) and integer(r["fs"],-200000,200000), "missing center or bad increment")
        fs = r["fs"] if step in (3,6) and role==2 else 100000 if step==2 and role==2 else 0
        previous = zero if r['sequence']>1 else 0
        if step==3 and role==2:
            previous += (100000000+slope//2)//slope
        if step in (4,6) and role==2:
            previous=r["previous"]
            require(integer(previous,zero,min(65534,zero+(400000000+slope//2)//slope)), "invalid prior")
        prior = previous if step>=2 else 0
        offset = ((prior-zero)*slope+fs*1000)%400000000 if fs else 0
        code = zero+(offset+slope//2)//slope if fs else prior or zero
        require(code<65535 and (r["fs"],r["previous"],r["code"])==(fs,previous,code), "phase command")
        if step==6 and role==2:
            require(0<abs(fs)<=16000 and code!=prior and abs((code-prior)*slope-fs*1000)<=slope,
                    "invalid fine adjustment or DAC wrap")
        did_set = int(code!=prior)
        ready = r["readyPolls"]
        require(integer(ready,2,4000) if did_set else integer(ready,0,0), "ready polls")
        reads, writes = 84+ready+3*did_set, 5*did_set
        require((reads,writes)==(r["reads"],r["writes"]), "phase access count")
        require(integer(r["elapsedUS"],572000*did_set,1499999), "settle interval")
        ticket = pack(0xc7000000|(role<<22)|(step<<19)|(200000+fs),r["ordinal"])
        command = pack(200000+fs,0x414c4700|(3 if step==6 else step))
        words = [0x51600130,r["id"]["registryID"],command,r["reference"],pack(zero,slope),
                 pack(prior,code),pack(reads,writes),pack(ready,2),r["elapsedUS"],0x100000001,
                 0,0,ticket,pack(previous,r["sequence"]),(0x53ac0000 if role==1 else 0x53ca0000)|band,preset]
        require(r["words"]==words and all(uint(w) for w in r["words"]), "phase wire receipt")


def reading(obj, r, bounds, index, previous, paired=False):
    lo,hi = bounds
    v = obj["words"]
    require(type(v) is list and len(v)==16 and all(uint(w) for w in v), "16 scalar words")
    require(integer(obj["index"],index,index), "sequence cursor")
    role = r["role"] if paired else 0
    token = pack((0x53430000+(role<<16))|index,r["sequence"])
    require(v[:6]==[0x51600130,r["id"]["registryID"],token,r["reference"],
                    pack(r["ordinal"],r["code"]),pack(lo,hi)] and v[15]==r["sessionUS"], "identity or sequence")
    elapsed, master = v[7]&MASK, v[7]>>32
    echo,tx,protocol = (v[14]>>16)&15, obj.get("txEcho",0), (v[14]>>24)&255
    polls, checks = v[13]&MASK, v[13]>>32
    if protocol in (8,9,10,11):
        after,delay=polls>>16&15,polls>>20
        require(integer(obj.get("latchAfter"),after,after) and integer(obj.get("latchUS"),delay,delay)
                and ((not after and not delay) or (role==2 and 5<=delay<1000 and after in (5,6,10)
                and v[14]>>32 & (1<<after))), "unverified listener transition")
        polls &= 65535
    require(0<master<50000 and master<=elapsed<500000 and 3<=polls<=128 and 21<=checks<=2688, "budget")
    seen = v[14]>>32
    require((protocol in (7,8,9,10,11) and type(obj.get("txEcho")) is int and (not tx or (tx==0x102 and role==1))) or
            (protocol==6 and not paired and "txEcho" not in obj), "ticket protocol")
    require(r["words"][15]==1000 or (paired and protocol in (10,11)), "unexpected filter on pulse")
    proof=echo|(role<<4)|(64 if tx else 0)
    require(echo in (0,8 if role==2 else 2) and v[14]&MASK==(protocol<<24)|(proof<<16)|0x7fff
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

def flatten(controls, packets):
    """Validate the host relay separately from each module's DMA words."""
    require(type(packets) is list and 0<len(packets)<=128, "no measurements")
    if not any(type(p) is dict and "reports" in p for p in packets):
        return packets, False
    docs = []
    prior = max(c["sessionUS"] for c in controls)
    order = []
    for p in packets:
        require(type(p) is dict and p.get("line")=="PXI_Trig0" and
                integer(p.get("transmittedByRole"),1,1), "unknown clock path")
        flag(p,"samplePhaseMeasured",False)
        flag(p,"externalSignalMeasured",False)
        sides, tickets=p["reports"],p["handoffs"]
        require(type(sides) is list and len(sides)==2 and type(tickets) is list
                and 1<=len(tickets)<=64 and all(type(s) is dict and
                    integer(s["role"],i,i) and type(s["samples"]) is list and
                    len(s["samples"])==len(tickets) for i,s in enumerate(sides,1)), "unpaired reports")
        order.append((sides[0]["samples"][0]["index"],sides,tickets))
    for first,sides,tickets in sorted(order,key=lambda s:s[0]):
        docs.extend(sides)
        for n,t in enumerate(tickets,first):
            require(all(integer(s["samples"][n-first]["index"],n,n) for s in sides),"mispaired cursor")
            a,b=t["opened"],t["closed"]
            require(all(type(c) is list and len(c)==2 and all(type(row) is list and len(row)==5
                        and all(integer(v,1,(1<<63)-1) for v in row) for row in c)
                        for c in [a,b]),"ticket format")
            for k in range(5):
                for i in (0,1):
                    require(a[i][k]>prior and a[i][k]>=(b[i][k-1] if k else 0) and
                            b[i][k]>=max(a[0][k],a[1][k]) and b[i][k]-a[i][k]<(8000 if k==2 else 15000)
                            and b[i][k]-a[i][0]<60000, "stale or invalid clock ticket")
            prior=max(b[0][-1],b[1][-1])
    return docs, True


def audit(controls, reports):
    phase_pair(controls)
    reports, paired = flatten(controls,reports)
    require(len(reports)>0, "no measurements")
    require(all(type(doc) is dict and integer(doc.get("role"),1,2) and
                type(doc.get("samples")) is list and 1<=len(doc["samples"])<=64 and
                all(type(s) is dict and integer(s.get("index"),1,64) for s in doc["samples"])
                for doc in reports), "malformed detector packet")
    require(controls[0]["step"]<=2 or (paired and controls[0]["step"] in (3,4,6)), "unexpected acquisition phase")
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
            require(doc.get("tdcArm")==("PXI_Trig0" if paired and r["role"]==2 else "Clock10Pulse") and doc["divider"]==125
                    and (doc["lower"],doc["upper"])==(lo,hi) and doc["phaseStep"]==r["step"]
                    and doc["phaseSequence"]==r["sequence"] and doc["dacCode"]==r["code"], "phase state")
            flag(doc,"samplePhaseMeasured",False)
            flag(doc,"externalSignalMeasured",False)
            require(type(doc["samples"]) is list and 1<=len(doc["samples"])<=64-len(values), "sample budget")
            for s in doc["samples"]:
                value, previous = reading(s,r,(lo,hi),len(values)+1,previous,paired)
                values.append(value)
                negative += int(s["units"]<0)
                clips += int(s["clipped"])
                codes.append(s["rawCode"])
                echoes.add((s["armEcho"],s.get("txEcho"),(s["words"][14]>>24)&255))
        require(len(echoes)==1, "arm echo changed")
        arm,tx,version=echoes.pop()
        require(r["step"]<3 or (version in (8,9,10,11) and (r["step"]!=6 or version>=9) and
                (r["step"]!=4 or version==11) and len(values)==33), "unwitnessed correction")
        result.append(dict(port=r["id"]["port"],role=r["role"],count=len(values),clipped=clips,armEcho=arm,txEcho=tx,protocol=version,
                           rawRange=[min(codes),max(codes)],meanPS=mean(values),
                           # tChuckDriverClient adds 100 ns to a zero-extended
                           # 32-bit numerator. Do not claim equivalence when our
                           # signed extension and the vendor ABI would differ.
                           signedOnly=negative,niUserMeanPS=None if negative else 100000+mean(values),
                           medianPS=median(values),sigmaPS=pstdev(values),
                           rangePS=[min(values),max(values)]))
    require(len({s["protocol"] for s in result})==1, "mixed detector protocols")
    return dict(step=controls[0]["step"],sides=result,commonPulse=paired,samplePhaseMeasured=False,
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
