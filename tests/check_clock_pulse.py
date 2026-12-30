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
    seq, n, ts = step+3, (4,8,12,140)[step-1], 2**43+50000*role
    zero, slope = 22000,20000
    fs = (0,100000,33333,0)[step-1] if role==2 else 0
    codes = [zero,zero+5000,zero+6667,zero+6667] if role==2 else [zero]*4
    previous,code = codes[max(0,step-2)],codes[step-1]
    prior = previous if step>1 else 0
    ready,reads,writes,elapsed = (0,84,0,300) if prior==code else (5,92,5,600000)
    ticket = pack(0xc7000000|(role<<22)|(step<<19)|(200000+fs),n)
    control = dict(id=card,tableSHA256=str(role)*64,step=step,role=role,ordinal=n,
                   sequence=seq,sessionUS=900,reference=ts,previous=previous,code=code,fs=fs,
                   stepAS=slope,zero=zero,readyPolls=ready,reads=reads,writes=writes,
                   elapsedUS=elapsed,physicalPhaseMeasured=False)
    control["words"] = [0x51600130,card["registryID"],pack(200000+fs,0x414c4700|step),
                        ts,pack(zero,slope),pack(prior,code),pack(reads,writes),pack(ready,2),
                        elapsed,0x100000001,0,0,ticket,pack(previous,seq),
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
                 3<<61|ref,7<<61|(ref+delta),5<<61|fine,4<<61|(324+delta),
                 pack(3,21),pack(0x06007fff|((role-1)<<17),0x420),900]
        samples.append(dict(index=k,armEcho=(role-1)*2,start=start,reference=ref,sync=ref+delta,stop=324+delta,
                            fine=fine,rawCode=raw,phase=5,units=units,width=98,
                            internalDelayPS=400*units/98,clipped=raw!=101,words=words,
                            checks=21,polls=3,elapsedUS=12000,masterUS=1300))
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
    assert all(s["signedOnly"]==32 and s["niUserMeanPS"] is None for s in result["sides"])
    distance=deepcopy(a[1])
    s=distance["samples"][0]
    s.update(sync=s["reference"]+195,stop=519,units=(16*195-s["phase"])*98)
    s["internalDelayPS"]=s["units"]*400/98
    s["words"][6]=pack(s["units"],98)
    s["words"][10]=7<<61|s["sync"]
    s["words"][12]=4<<61|s["stop"]
    assert audit(pair,[distance])["sides"][0]["count"]==5
    for stop in (322,516,526):
        s["words"][12]=4<<61|stop
        s["stop"]=stop
        reject(pair,[distance])
    reject(pair,[])
    reject(pair,[dict(a[1],samples=[])])
    reject(pair,[dict(a[1],role=True)])
    legacy=deepcopy(pair)
    legacy[1].pop("sessionUS")
    reject(legacy,a+b)
    reject(pair,a+a)
    changed=deepcopy(a)
    s=changed[0]["samples"][0]
    s["words"][14] ^= 2<<16
    s["armEcho"] ^= 2
    reject(pair,changed)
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

# These synthetic pairs deliberately straddle both ends of the 400 ps
# interval, with changing integer-period ambiguity on every measurement.
from verify_clock_response import analyze, characterize


def synthetic(step, direction, source=0, receiver=0):
    controls, packets = [], []
    for role in (1, 2):
        control, reports = fixture(role, step)
        dt = step*1000000
        control["reference"] += dt
        control["words"][3] += dt
        for report in reports:
            for s in report["samples"]:
                raw = (144+source if role == 1 else 112+receiver+direction*(step-1)*24)
                raw += (s["index"]%3)-1
                s.update(rawCode=raw, clipped=False)
                w = s["words"]
                for event, tag, i in (("start",2,8),("reference",3,9),("sync",7,10)):
                    s[event] += dt
                    w[i] = tag<<61 | s[event]
                s["fine"] = ((s["reference"]-19)<<12) | (s["phase"]<<8) | raw
                w[11] = (5<<61)|s["fine"]
                units = ((s["sync"]-s["reference"])*16-s["phase"])*98 + raw-73
                s.update(units=units, internalDelayPS=400*units/98)
                w[3], w[6] = control["reference"], pack(units,98)
        controls.append(control)
        packets.extend(reports)
    return controls,packets


def reject_response(before, pilot):
    try:
        analyze(before, pilot)
    except ValueError:
        return
    raise AssertionError("accepted invalid detector response")


base=synthetic(1,0)
first=deepcopy(base[1][1])
first["samples"]=first["samples"][:1]
side=audit(base[0],[first])["sides"][0]
assert side["signedOnly"]==0 and side["niUserMeanPS"]==100000+side["meanPS"]
for direction in (1,-1):
    after=synthetic(2,direction)
    result=analyze(base,after)
    def with_qualifier(case):
        pair, packets=deepcopy(case)
        for batch in packets:
            batch["samples"]=[s for s in batch["samples"] if s["index"]<=33]
        return pair,packets
    qc,qt=with_qualifier(base),with_qualifier(after)
    reject_response(qc,qt)
    qualified=analyze(qc,qt,qualification=True)
    for phase in ("center","pilot"):
        assert len(qualified[phase]["qualificationPS"])==2
        assert qualified[phase]["difference"]["count"]==32
    assert abs(result["relativeChange"]["phasePS"]-100*direction)<3
    assert not result["samplePhaseMeasured"] and not result["externalSignalMeasured"]
    reject_response(base, synthetic(2,direction,source=5))
    reject_response(base, synthetic(2,direction,receiver=-8*direction))
    reject_response(base, (after[0],after[1][2:]))
    other = deepcopy(after)
    for r in other[0]:
        r["sessionUS"] += 1
    for p in other[1]:
        for s in p["samples"]:
            s["words"][15] += 1
    reject_response(base,other)
reject_response(base, synthetic(2,0))
for values, clipped in [([1.]*64,1),([1.]*28,0),([1.]*32+[201.]*32,0),
                        ([1.]*56+[101.]*8,0),([0.]*16+[30.]*16+[0.]*32,0)]:
    assert not characterize(values,clipped)["qualified"]
print("Internal pilot: both signs, modulo crossings, split peaks, clipping, source drift and binding passed")

def paired(step):
    controls, raw = synthetic(step,1,receiver=-16 if step==3 else 0)
    data=[]
    for i in range(2):
        samples=[]
        for role in (1,2):
            doc=[p for p in raw if p["role"]==role][i]
            if role==2:
                doc["tdcArm"]="PXI_Trig0"
            samples.append(doc)
            for s in doc["samples"]:
                echo,tx = (2,0x102) if role==1 else (8,0)
                s.update(armEcho=echo,txEcho=tx)
                s["words"][2]+=role<<16
                proof=echo | (role<<4) | (64 if tx else 0)
                s["words"][14]=pack(0x07007fff|(proof<<16),0x420)
        handoffs=[]
        for s in samples[0]["samples"]:
            t=step*1000000+s["index"]*10000
            handoffs.append(dict(opened=[[t+k*250+i for k in range(5)] for i in (0,1)],
                                 closed=[[t+k*250+i+25 for k in range(5)] for i in (0,1)]))
        data.append(dict(line="PXI_Trig0",transmittedByRole=1,reports=samples,handoffs=handoffs,
                         samplePhaseMeasured=False,externalSignalMeasured=False))
    return controls, data


before,after=paired(1),paired(2)
assert analyze(before,after)["center"]["commonPulse"]
reject_response(before, synthetic(2,1))
pair,packets=before
for i in (0,1):
    for key in ("opened","closed"):
        for k in range(5):
            for val in (1,1<<48):
                bad=deepcopy(packets)
                bad[0]["handoffs"][0][key][i][k]=val
                reject(pair,bad)
    reject(pair,[packets[i]["reports"][0]])
    bad=deepcopy(packets)
    bad[0]["reports"][i]["samples"][0]["words"][2]^=0x10000
    reject(pair,bad)
    for mask in (1,4,8,16,32,64,128):
        bad=deepcopy(packets)
        bad[0]["reports"][i]["samples"][0]["words"][14]^=mask<<16
        reject(pair,bad)
bad=deepcopy(packets)
bad[0]["handoffs"].reverse()
reject(pair,bad)
reject(pair,[dict(packets[0],line="PFI1"),packets[1]])
reject(pair,[dict(packets[0],transmittedByRole=2),packets[1]])
print("Shared clock pulse: dual gate chronology, paired identifiers, route, echo and invalid relay tickets passed")

from verify_clock_alignment import inspect, continuity, paired_residuals


def check_spread():
    # Different code widths, common motion and a wrap across zero. Exclude
    # the deliberately different first qualification pair from the fit.
    source,listener=[],[]
    for index in range(1,34):
        code=11 if index%2==0 else -1
        delta={1:50,32:2,33:-4}.get(index,0)
        source.append(dict(index=index,width=100,units=code,clipped=False))
        listener.append(dict(index=index,width=200,units=2*code+4+delta,clipped=False))
    pair=dict(reports=[dict(samples=source),dict(samples=listener)])
    values=paired_residuals(pair,8)
    assert values["count"]==32
    for key,expect in [("rmsPS",(80/32)**0.5),("p95AbsPS",4),("maxAbsPS",8),("peakToPeakPS",12)]:
        assert abs(values[key]-expect)<1e-9
    for i,key,v in [(0,"clipped",True),(32,"clipped",True),(1,"index",3)]:
        bad=deepcopy(pair)
        bad["reports"][0]["samples"][i][key]=v
        try:
            paired_residuals(bad,8)
        except ValueError:
            continue
        raise AssertionError((i,key,v))


check_spread()
from verify_clock_response import observe, wrap


def checkpoint(step):
    controls, (tail, packet) = paired(step)
    packet["handoffs"] += tail["handoffs"][:28]
    for i, doc in enumerate(packet["reports"]):
        doc["samples"] += tail["reports"][i]["samples"][:28]
        for s in doc["samples"]:
            s["words"][14] += 1<<24
            s.update(latchUS=0,latchAfter=0)
    return controls, packet


def latch(sample,after,delay):
    sample.update(latchAfter=after,latchUS=delay)
    sample["words"][13] = pack(sample["polls"]|(after<<16)|(delay<<20),sample["checks"])


controls,packet=checkpoint(1)
for after,delay in ((5,5),(6,999),(10,68)):
    good=deepcopy(packet)
    row=good["reports"][1]["samples"][20]
    latch(row,after,delay)
    if after==6:
        reject(controls,[good])
        row["words"][14]|=1<<(32+6)
    assert audit(controls,[good])["commonPulse"]
    row["latchUS"]+=1
    reject(controls,[good])
for role,after,delay in ((0,10,6),(1,10,4),(1,5,1000),(1,14,77),(1,0,5),(1,5,0)):
    bad=deepcopy(packet)
    latch(bad["reports"][role]["samples"][9],after,delay)
    reject(controls,[bad])

# Detect full-sample movement even with an unchanged phase modulo 400 ps.
for idx in (0,1,32):
    bad=deepcopy(packet)
    bad["reports"][1]["samples"][idx]["phase"]+=1
    try:
        continuity(bad)
    except ValueError:
        continue
    raise AssertionError("accepted a whole sample slip")


def alignment():
    stages=[checkpoint(i) for i in (1,2,3)]
    controls=[s[0] for s in stages]+[synthetic(4,1)[0]]
    packets=[s[1] for s in stages]
    rounds=[]
    for k,(c,p) in enumerate(stages,1):
        values,_=observe(c,[p],k,True)
        pair=dict(difference=values["difference"])
        for i,name in enumerate(("source","listener")):
            side=values["phase"][i]
            pair[name]=dict(level=side,firstPS=wrap(values["qualificationPS"][i]),**side)
        rounds.append(pair)
    proof=analyze((controls[0],[packets[0]]),(controls[1],[packets[1]]),True)
    fit=dict(sourceDrift=proof["sourceChange"],listenerChange=proof["receiverChange"],
             relativeChange=proof["relativeChange"],pilotPS=100,gain=96/98,targetPS=133.333,commandFS=33333)
    detector=dict(held=True,packets=packets,rounds=rounds,fit=fit,periodPS=400,
                  measuredAperture=False,measuredExternalSignal=False,storedOnDevice=False,
                  continuity=[continuity(p) for p in packets])
    return dict(mode="clock-align-disconnected",controls=controls,detector=detector,groups=[],
                source=controls[0][0]["id"],listener=controls[0][1]["id"],acquisitions=[4,4,4,128],
                measuredAperture=False,includesProbesAndAnalogPaths=False,absoluteDelayVerified=False,
                storedOnDevice=False,referencePeriodAmbiguous=True,
                stability=[dict(changes=0,minority=0,ticksFromFirst=[0]*128,receiverRequestPS=133)])


report=alignment()
summary=inspect(report)
assert abs(summary["finalPS"])<1e-6 and summary["heldCode"]==28667
for path,val in [
    (("measuredAperture",),True), (("acquisitions",3),127), (("detector","held"),False),
    (("detector","fit","commandFS"),33334), (("detector","continuity",2,"spanPS"),400),
    (("detector","rounds",1,"listener","count"),31),
    (("detector","rounds",2,"difference","blocksPS",2),10),
    (("stability",0,"ticksFromFirst",64),1), (("controls",3,1,"previous"),28666),
    (("detector","packets",2,"reports",1,"samples",32,"words",12),0),
]:
    damaged=deepcopy(report)
    p=damaged
    for k in path[:-1]:
        p=p[k]
    p[path[-1]]=val
    try:
        inspect(damaged)
    except ValueError:
        continue
    raise AssertionError(path)
print("Clock alignment: 99 pairs, 4 phase checkpoints, listener latches, sample slips and false holds passed")

# Complete the same alignment with raw, synthetic trigger headers. The two
# independent epochs are separated by 50,000 ticks and the event crosses
# 18 more ticks. The driver call boundary falls between events 64 and 65.
from check_live_bus import arm, session, traced


def add_events(report,extra=(),hold=0):
    d=report["detector"]
    docs=d["triggers"]=[]
    pause_us = hold*1_000_000
    distance = (pause_us+500000)*625//4
    split = len(d["packets"])*4+64
    if hold:
        d["hold"]=dict(seconds=hold,idleUS=pause_us+428600,referenceTicks=distance)
    def wall(n):
        return n*500000+(pause_us if n>split else 0)
    def epoch(n):
        return (1<<43)+10000000*n+(distance-10000000 if hold and n>split else 0)
    first=1
    last=[0,0]
    for count in [4]*len(d["packets"])+[64,64]+list(extra):
        doc=session()
        docs.append(doc)
        doc.update(source=report["source"],listener=report["listener"],diagnostic=True,arms=[])
        for i in range(1,count+1):
            row=arm(i,4096)
            doc["arms"].append(row)
            n=first+i-1
            for j,name in enumerate(("source","listener")):
                base=wall(n)
                route=row["ab"[j]]
                route.update(ordinal=n)
                if j:
                    route.update(readyUS=base+2100)
                else:
                    route.update(peerOrdinal=n,peerReadyUS=base+2100,enabledUS=base+3000,releasedUS=base+70100)
                cycle=row[name+"Cycle"]
                cycle.update(ordinal=n,firstOrdinal=first,leaseFirst=first,beganUS=base+(2200 if i==1 and not j else 0),
                             leaseBeganUS=wall(first)+(0 if j else 2200),armedUS=base+(2000 if j else 4000),
                             observedUS=base+70000,capturedUS=base+71000,readUS=base+71200,
                             publishedUS=base+71400,diagnosticBiasUS=0 if j else 30000)
                ref=epoch(n)+j*50018
                row[name+"REF"]=ref
                h=[int(w,0) for w in row[name+"Header"]]
                h[1]=doc[name]["registryID"]
                h[2]=((0x59 if j else 0x58)<<56)|(161<<48)|(n<<16)|(512 if j else 579)
                h[4]=pack(70025+base-cycle["armedUS"],70000+base-cycle["beganUS"])
                h[6]=pack(73+171*65536,0x7fff)
                h[14],h[15]=last[j],ref
                last[j]=ref
                h[16:19]=[2<<61|(ref-300000),3<<61|ref,7<<61|ref]
                if not j:
                    h[19]=5<<61|ref<<12|95
                    h[21:23]=[512,pack(31000,32768)]
                row[name+"Header"]=[hex(w) for w in h]
        traced(doc)
        first+=count
    start=docs[0]["arms"][-1]["b"]["readyUS"]
    for k,pair in enumerate(report["controls"]):
        for j,c in enumerate(pair):
            ref=epoch(c["ordinal"])+j*50018
            c.update(sessionUS=start,reference=ref)
            c["words"][3]=ref
            if k==len(d["packets"]):
                continue
            packet=d["packets"][k]
            for s,t in zip(packet["reports"][j]["samples"],packet["handoffs"]):
                index=s["index"]
                h=s["words"]
                h[3]=ref
                h[15]=start
                move=ref-j*18+10000*index-s["start"]
                for key,tag,idx in (("start",2,8),("reference",3,9),("sync",7,10)):
                    s[key]+=move
                    h[idx]=tag<<61|s[key]
                s["fine"]+=move<<12
                h[11]=5<<61|s["fine"]
                base=c["ordinal"]*500000+120000+index*5000
                t["opened"][j]=[base+col*250+j for col in range(5)]
                t["closed"][j]=[base+col*250+j+25 for col in range(5)]
    for packet,point in zip(d["packets"],d["continuity"]):
        a,b=packet["reports"]
        fraction=sum(400*(x["rawCode"]-y["rawCode"])/98
                     for x,y in zip(a["samples"][1:],b["samples"][1:]))/32
        point.update(firstTick=50000,fractionalPS=fraction)
    d["reference"]=dict(firstTick=50000,fractionalPS=0,triggerTick=50018,coarsePS=115200)
    return report


full=add_events(deepcopy(report))
timing=inspect(full)["backplane"]
assert timing["verifiedPairs"]==140 and timing["validFine"]==timing["alignedPairs"]==128
assert timing["coarsePS"]==115200 and timing["clippedFine"]==0
for path in [
    ("reference","firstTick"), ("reference","fractionalPS"), ("reference","triggerTick"), ("reference","coarsePS"),
    ("triggers",4,"arms",0,"listenerREF"), ("triggers",3,"arms",63,"a","peerOrdinal"),
    ("triggers",0,"arms",3,"sourceCycle","ordinal"), ("triggers",2,"arms",1,"listenerDMA","ordinal")
]:
    damaged=deepcopy(full)
    a=damaged["detector"]
    for k in path[:-1]:
        a=a[k]
    a[path[-1]]+=1
    try:
        inspect(damaged)
    except ValueError:
        continue
    raise AssertionError(path)
print("Backplane epoch: 140 hardware trigger receipts, 64/65 boundary, raw time and DMA checks passed")

def feedback():
    r=alignment()
    r["acquisitions"].insert(3,4)
    d=r["detector"]
    d["packets"].append(deepcopy(d["packets"][-1]))
    r["controls"].insert(3,deepcopy(r["controls"][2]))
    d["rounds"].append(deepcopy(d["rounds"][-1]))
    d["continuity"].append(deepcopy(d["continuity"][-1]))
    for k,group in enumerate(d["packets"]):
        for side,rec in enumerate(group["reports"]):
            for s in rec["samples"]:
                w=s["words"]
                w[14]+=1<<24
                if k==2 and side:
                    s["rawCode"]-=2
                    s["units"]-=2
                    s["fine"]-=2
                    s["internalDelayPS"]=400*s["units"]/98
                    w[6]=pack(s["units"],98)
                    w[11]-=2
    for k in (3,4):
        for j,c in enumerate(r["controls"][k]):
            step=6 if k==3 else 4
            previous=r["controls"][k-1][j]["code"]
            fs=8333 if k==3 and j else 0
            code=29084 if j else 22000
            n,seq=(16 if k==3 else 144),4+k
            c.update(step=step,ordinal=n,sequence=seq,fs=fs,previous=previous,code=code)
            w=c["words"]
            w[2]=pack(200000+fs,0x414c4700|(3 if k==3 else 4))
            w[5]=pack(previous,code)
            w[12]=pack(0xc7000000|((j+1)<<22)|(step<<19)|(200000+fs),n)
            w[13]=pack(previous,seq)
            if k==3:
                side=d["packets"][3]["reports"][j]
                side.update(phaseStep=6,phaseSequence=seq,dacCode=code)
                for s in side["samples"]:
                    s["words"][2]+=1<<32
                    s["words"][4]=pack(n,code)
    add_events(r)
    data,_=observe(r["controls"][2],[d["packets"][2]],3,True)
    changed=data["phase"][1]
    d["rounds"][2].update(listener=dict(level=changed,firstPS=wrap(data["qualificationPS"][1]),**changed),
                          difference=data["difference"])
    d["refinement"]=dict(previousPS=133.34,targetPS=141.673,commandFS=8333,localGain=96/98)
    r["stability"][0]["receiverRequestPS"]=142
    return r


refined=feedback()
q=inspect(refined)
assert q["refinementFS"]==8333 and q["heldCode"]==29084 and q["backplane"]["verifiedPairs"]==144
for path,val in [
    (("detector","refinement","localGain"),1.0), (("detector","refinement","commandFS"),8332),
    (("detector","reference","firstTick"),50001), (("controls",3,1,"fs"),0),
    (("controls",3,1,"step"),3), (("controls",4,0,"ordinal"),143),
    (("detector","packets",3,"reports",0,"phaseStep"),3),
    (("detector","packets",3,"reports",1,"samples",17,"words",14),0),
]:
    bad=deepcopy(refined)
    p=bad
    for name in path[:-1]:
        p=p[name]
    p[path[-1]]=val
    try:
        inspect(bad)
    except ValueError:
        continue
    raise AssertionError(path)
print("Clock feedback: 132 pulse pairs, 144 triggers, 5 command proofs and damaged results passed")

for band,mask in ((20,0),(175,0x4000),(300,0x8000)):
    bound=deepcopy(refined)
    for cs in bound["controls"]:
        for c in cs:
            c["words"][14]|=mask
            c["words"][15]|=mask
    for packet in bound["detector"]["packets"]:
        for r in packet["reports"]:
            for s in r["samples"]:
                s["words"][14]+=1<<24
    for doc in bound["detector"]["triggers"]:
        doc["bandMHz"]=band
        for row in doc["arms"]:
            for j,side in enumerate(("source","listener")):
                row["ab"[j]]["code"]|=mask
                w=row[side+"Header"]
                w[28]=hex(int(w[28],0)|(mask<<32))
    assert inspect(bound)["bandMHz"]==band
    for cs in bound["controls"]:
        cs[1]["words"][15]^=0x4000
        try:
            inspect(bound)
        except ValueError:
            cs[1]["words"][15]^=0x4000
            continue
        raise AssertionError("allowed mismatched filters")
print("Calibrated high-impedance clocks: paired 20 / 175 / 300 MHz receipts passed")


def rechecked(base):
    result=deepcopy(base)
    summary=result["detector"]
    # Issue a fresh packet after the final shared trigger. Code, role and
    # calibration are intentionally the same as the pre-trigger packet.
    record=deepcopy(summary["packets"][-1])
    summary["recheck"]=dict(packet=record,round=deepcopy(summary["rounds"][-1]),
                            continuity=deepcopy(summary["continuity"][-1]),driftPS=0.)
    for packet in summary["packets"]+[record]:
        for r in packet["reports"]:
            for s in r["samples"]:
                s["words"][14]=(s["words"][14]&~(255<<24))|(11<<24)
    for j,(side,c) in enumerate(zip(record["reports"],result["controls"][-1])):
        side.update(phaseStep=4,phaseSequence=c["sequence"],dacCode=c["code"])
        for s,h in zip(side["samples"],record["handoffs"]):
            w=s["words"]
            w[2]+=1<<32
            w[3]=c["reference"]
            w[4]=pack(c["ordinal"],c["code"])
            hold=summary.get("hold",{})
            distance=127*10000000+hold.get("referenceTicks",10000000)
            for key,tag,idx in (("start",2,8),("reference",3,9),("sync",7,10)):
                s[key]+=distance
                w[idx]=tag<<61|s[key]
            s["fine"]+=distance<<12
            w[11]=5<<61|s["fine"]
            for k in ("opened","closed"):
                h[k][j]=[v+128*500000+hold.get("seconds",0)*1_000_000 for v in h[k][j]]
    return result


for initial in (full,refined,bound):
    end=rechecked(initial)
    result=inspect(end)
    assert result["recheckPS"]==result["finalPS"] and result["driftPS"]==0.
    assert result["liveCoarsePS"]==result["backplane"]["coarsePS"]
    scatter=result["pairedResiduals"]
    assert scatter["aligned"]==scatter["rechecked"] and scatter["rechecked"]["count"]==32
    for path,val in [
        (("recheck",),None), (("recheck","driftPS"),0.2),
        (("recheck","round","difference","phasePS"),1.2),
        (("recheck","continuity","firstTick"),50001),
        (("recheck","packet","reports",0,"phaseStep"),3),
        (("recheck","packet","reports",1,"samples",0,"words",2),0),
        (("recheck","packet","reports",1,"samples",31,"words",14),0),
        (("recheck","packet","handoffs",0,"opened",1,0),1000),
        (("recheck","packet","handoffs"),[]),
        (("recheck","packet"),initial["detector"]["packets"][-1]),
    ]:
        bad=deepcopy(end)
        p=bad["detector"]
        for name in path[:-1]:
            p=p[name]
        p[path[-1]]=val
        try:
            inspect(bad)
        except ValueError:
            continue
        raise AssertionError(path)
print("After 128 triggers: 33 fresh clock checks, both phase paths, 30 stale or corrupted packets rejected")


for seconds, start in [(60,report),(300,refined),(900,report)]:
    run=rechecked(add_events(deepcopy(start),hold=seconds))
    actual=inspect(run)["hold"]
    assert actual==run["detector"]["hold"] and actual["seconds"]==seconds
    for name, value in [("referenceTicks",actual["referenceTicks"]+1),("seconds",1),
                        ("seconds",float(seconds)),("seconds",300 if seconds==60 else 60),
                        ("idleUS",actual["idleUS"]-1),("idleUS",True),("port",3)]:
        bad=deepcopy(run)
        bad["detector"]["hold"][name]=value
        try:
            inspect(bad)
        except ValueError:
            continue
        raise AssertionError((name,value))
    for h in (None,{},actual):
        bad=rechecked(full)
        bad["detector"]["hold"]=h
        try:
            inspect(bad)
        except ValueError:
            continue
        raise AssertionError("unexpected hold on continuous test")
print("Both cards held for 60, 300 or 900 s: host and hardware clocks, 30 altered claims rejected")


# A preconditioned diagnostic may only cross the threshold *after*
# two ready polls. The elapsed setup includes the source DAC settling.
settled=rechecked(bound)
for doc in settled["detector"]["triggers"]:
    for row in doc["arms"]:
        c=row["sourceCycle"]
        c["armedUS"]+=30000
        for side in ("source","listener"):
            h=row[side+"Header"]
            h[0]=hex(pack(0x52454631,16))
        h=row["sourceHeader"]
        h[4]=hex(pack(36025,c["observedUS"]-c["beganUS"]))
        h[22]=hex(pack(3500,32768))
        h[31]=hex(pack(800,60000))
assert inspect(settled)["bandMHz"]==300
for name,key,val in [
    ("sourceHeader",22,hex(pack(31000,32768))),
    ("sourceHeader",22,hex(pack(9000,32768))),
    ("sourceHeader",12,hex(pack(2,111))),
    ("sourceHeader",31,hex(pack(800,65000))),
    ("listenerHeader",0,hex(pack(0x52454631,15))),
    ("sourceCycle","diagnosticBiasUS",32900)
]:
    damaged=deepcopy(settled)
    damaged["detector"]["triggers"][0]["arms"][0][name][key]=val
    try:
        inspect(damaged)
    except ValueError:
        continue
    raise AssertionError((name,key))
print("Wide pre-ARM bias: full alignment, late crossing, mixed version, poll and setup checks passed")


from verify_clock_alignment import follow, idle_restart_times


def continuation():
    clone=add_events(deepcopy(report),extra=(3,2))
    extra=clone["detector"]["triggers"][-2:]
    del clone["detector"]["triggers"][-2:]
    return rechecked(clone),extra


joined,series=continuation()
after=follow(joined,series)["following"]
assert after["rechecked"] and after["originPS"]==115200
assert [z["backplane"]["validFine"] for z in after["sessions"]]==[3,2]
assert all(z["backplane"]["nonzeroTicks"]==0 for z in after["sessions"])
clipped=deepcopy(series)
fine=clipped[0]["arms"][0]["sourceHeader"]
fine[19]=hex((int(fine[19],0)&~255)|72)
c=follow(joined,clipped)["following"]["sessions"][0]["backplane"]
assert c["clippedFine"]==1 and c["validFine"]==2

for wrong in (series[1:],series[::-1],series+series[-1:],[]):
    try:
        follow(joined,wrong)
    except ValueError:
        continue
    raise AssertionError("accepted replay or skipped ordinal")

for field,index in (("sourceHeader",14),("listenerHeader",14),("listenerHeader",6),("sourceHeader",6)):
    broken=deepcopy(series)
    w=broken[1]["arms"][0][field]
    w[index]=hex(int(w[index],0)+1)
    try:
        follow(joined,broken)
    except ValueError:
        continue
    raise AssertionError((field,index))
print("Shared arm continuity, post-check time origin, out-of-range fine time and replay checks passed")


def shift_host_clocks(row, us):
    for obj in (row["a"], row["b"], row["sourceCycle"], row["listenerCycle"]):
        for key in ("peerReadyUS", "readyUS", "enabledUS", "releasedUS", "leaseBeganUS",
                    "beganUS", "armedUS", "observedUS", "capturedUS", "readUS", "publishedUS"):
            if obj.get(key):
                obj[key] += us

def renewed_series():
    # Insert fourteen quiet waits between two runs of three internal
    # events. The second run starts 75 seconds after the last event.
    proof = add_events(deepcopy(report), extra=(3, 14, 3))
    batch = proof["detector"]["triggers"]
    before, _, after = batch[-3:]
    del batch[-3:]
    normal = session(16384, 1, False)
    normal.update(source=proof["source"], listener=proof["listener"],
                  arms=[arm(i, 16384, hit=False) for i in range(1, 15)])
    last = before["arms"][-1]
    index = last["a"]["ordinal"]
    shift = index*500000

    for i, row in enumerate(normal["arms"], 1):
        shift_host_clocks(row, shift)
        n = index+i
        row["a"].update(ordinal=n, peerOrdinal=n)
        row["b"]["ordinal"] = n
        for j, side in enumerate(("source", "listener")):
            c = row[side+"Cycle"]
            c.update(ordinal=n, firstOrdinal=index+1, leaseFirst=index+1, renewalOffered=i == 13)
            if i == 14:
                c.update(leaseFirst=n, leaseBeganUS=c["beganUS"])
            h = row[side+"Header"]
            h[1] = hex(proof[side]["registryID"])
            h[2] = hex((int(h[2], 0) & ~0xffffffff0000) | n << 16)
            h[6] = hex(pack(73+171*65536, 0x7d7f))
            h[14] = hex(last[side+"REF"])
    for r in traced(normal)["arms"]:
        for name in ("sourceDMA", "listenerDMA"):
            r[name]["passiveGate"] = True

    for i, row in enumerate(after["arms"]):
        shift_host_clocks(row, 67500000)
        for j, side in enumerate(("source", "listener")):
            ref = last[side+"REF"] + 75000000*625//4 + i*10000000
            row[side+"REF"] = ref
            h = row[side+"Header"]
            h[14] = hex(last[side+"REF"] if i == 0 else ref-10000000)
            h[15:19] = [hex(x) for x in (ref, (2 << 61) | (ref-300000), (3 << 61) | ref, (7 << 61) | ref)]
            if not j:
                h[19] = hex((5 << 61) | ref << 12 | 95)
    return rechecked(proof), [before, normal, traced(after)]


proof, runs = renewed_series()
summary = follow(proof, runs, require_renewal=True)["following"]["renewedWait"]
assert summary["normalArms"] == 14 and summary["sourceRenewals"] == summary["listenerRenewals"] == 1
assert summary["witnessIntervalTicks"] == 75000000*625//4
assert summary["sourceArmToListenerExpiryUS"] == 14*3698000
assert summary["listenerExpiryToNextArmUS"] == 13*1302000
parts = summary["restartTiming"]
assert parts["renewalArmIndex"] == [13]
assert parts["fullRestartUS"] == dict(count=13, min=1302000, median=1302000, p95=1302000, max=1302000)
assert sum(parts[k]["median"] for k in ("listenerStopUS", "sourceResponseUS", "sourceStopUS",
                                        "nextSetupDelayUS", "nextArmUS")) == 1302000
# The first two longest intervals are outside the rolling 32. Delays in
# different parts of the handoff can cancel each other in the total.
handoffs = []
for i in range(35):
    t = 1000*i
    handoffs.append(dict(listenerCycle=dict(observedUS=t, publishedUS=t+4, renewalOffered=i == 16),
                         sourceCycle=dict(observedUS=t+4+i, publishedUS=t+50,
                                          beganUS=t-945, armedUS=t-900+max(0, 35-i),
                                          renewalOffered=i in (16, 33, 34))))
delays = list(range(134, 100, -1))
all_parts = idle_restart_times(handoffs, delays)
assert all_parts["sourceResponseUS"]["p95"] == 32 and all_parts["sourceStopUS"]["p95"] == 45
assert all_parts["renewalArmIndex"] == [17, 34]
assert all_parts["fullRestartUS"] == dict(count=34, min=101, median=117.5, p95=133, max=134)
for defect in ("gap", "peer", "stale", "short", "different", "missing"):
    broken = deepcopy(runs)
    waits = broken[1]["arms"]
    if defect == "gap":
        # Delay the following software clocks only, leaving each raw
        # hardware interval valid and the two REF counters in lockstep.
        for row in broken[2]["arms"]:
            shift_host_clocks(row, 2000000)
        traced(broken[2])
        follow(proof, broken)
    elif defect == "peer":
        waits[-1]["listenerCycle"]["leaseFirst"] -= 1
    elif defect == "stale":
        waits[-1]["sourceHeader"][14] = "0x0"
    elif defect == "short":
        broken.pop()
    elif defect == "different":
        broken[1]["input"] = "CH 0"
    else:
        waits[-2]["sourceCycle"]["renewalOffered"] = False
    try:
        follow(proof, broken, require_renewal=True)
    except ValueError:
        continue
    raise AssertionError(defect)
print("Shared hardware time across a renewed Normal run and six incorrect proofs passed")
