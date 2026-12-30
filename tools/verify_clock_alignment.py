#!/usr/bin/env python3
"""Check 3 x 33 shared TDC returns, all four volatile DAC receipts and the
reported 128-event coarse stability result of a completed internal alignment.
No front-panel measurement is inferred. No driver access is performed.
"""
from pathlib import Path
import argparse
import json
import math
from verify_clock_pulse import integer, flag, phase_pair, require
from verify_clock_response import analyze, observe, compare, wrap, PERIOD


def close(a, b):
    require(type(a) in (float,int) and math.isfinite(a) and abs(a-b)<=1e-6, "computed value mismatch")


def level(display, data):
    for key in ("phasePS", "envelopePS"):
        close(display[key],data[key])
    require(len(display["blocksPS"])==4,"blocks")
    for x,y in zip(display["blocksPS"],data["blocksPS"]):
        close(x,y)


def setting(r):
    return (r["code"]-r["zero"])*r["stepAS"]/1e6


def continuity(packet):
    a,b=packet["reports"]
    rows=list(zip(a["samples"], b["samples"]))
    require(len(rows)==33,"missing detector records")
    def coordinate(x,y):
        tick=y["reference"]-x["reference"]
        phase=y["phase"]-x["phase"]
        fine=400*((y["rawCode"]-b["lower"])/y["width"]-(x["rawCode"]-a["lower"])/x["width"])
        return tick, phase, fine
    t0,p0,f0=coordinate(*rows[0])
    offsets=[]
    coarse=samples=0
    for x,y in rows:
        t,p,f=coordinate(x,y)
        require(abs(t-t0)<=1,"invalid tick change")
        delta=(t-t0)*16+p-p0
        coarse+=int(t!=t0)
        samples+=int(delta!=0)
        offsets.append(delta*400-(f-f0))
    span=max(offsets)-min(offsets)
    require(span<=80,"unresolved sample slip")
    mean=math.fsum(offsets)/len(offsets)
    rms=math.sqrt(math.fsum((p-mean)**2 for p in offsets)/len(offsets))
    return dict(coarseChanges=coarse,sampleChanges=samples,spanPS=span,rmsPS=rms)


def inspect(report):
    require(report["mode"]=="clock-align-disconnected" and report["acquisitions"]==[4,4,4,128],
            "not a completed internal clock alignment")
    for k in ("measuredAperture","absoluteDelayVerified","includesProbesAndAnalogPaths","storedOnDevice"):
        flag(report,k,False)
    flag(report,"referencePeriodAmbiguous",True)
    require(not report.get("fit") and report["groups"]==[], "unexpected waveform evidence")
    summary=report["detector"]
    for k in ("measuredAperture","measuredExternalSignal","storedOnDevice"):
        flag(summary,k,False)
    flag(summary,"held",True)
    require(summary["periodPS"]==400 and summary.get("rejection") is None, "invalid detector result")
    controls=report["controls"]
    packets,rounds=summary["packets"],summary["rounds"]
    require(len(controls)==4 and len(packets)==len(rounds)==3,"incomplete stages")
    for k,receipts in enumerate(controls):
        phase_pair(receipts)
        for i,c in enumerate(receipts):
            require(c["step"]==k+1 and c["id"]==report[("source","listener")[i]], "wrong owner or step")
            if k:
                p=controls[k-1][i]
                require(c["previous"]==p["code"] and c["sequence"]==p["sequence"]+1 and
                        c["ordinal"]==p["ordinal"]+(128 if k==3 else 4) and
                        all(c[name]==p[name] for name in ("id","role","zero","stepAS","sessionUS","tableSHA256")),
                        "stale or switched controls")
    require(len(summary["continuity"])==3,"missing continuity proof")
    checks=[]
    for k,packet in enumerate(packets):
        require(len(packet["handoffs"])==33, "detector count")
        data, stamps=observe(controls[k],[packet],k+1,True)
        require(data["commonPulse"], "local measurements cannot certify shared capture")
        for side in range(2):
            d=data["phase"][side]
            row=rounds[k][("source","listener")[side]]
            require(stamps[side][-1]==8 and controls[k+1][side]["reference"]>stamps[side][3] and
                    row["count"]==32, "missing detector sequence")
            if k:
                require(stamps[side][:3]==checks[k-1][1][side][:3] and stamps[side][4:]==checks[k-1][1][side][4:]
                        and packet["handoffs"][0]["opened"][side][0]>
                        packets[k-1]["handoffs"][-1]["closed"][side][-1],"detector context changed")
            level(row["level"],d)
            close(row["firstPS"],wrap(data["qualificationPS"][side]))
            for field in ("concentration","rmsPS","maxPS"):
                close(row[field],d[field])
        level(rounds[k]["difference"],data["difference"])
        for key,value in continuity(packet).items():
            close(summary["continuity"][k][key],value)
        checks.append((data,stamps))
    fit=summary["fit"]
    proof=analyze((controls[0],[packets[0]]),(controls[1],[packets[1]]),True)
    for k,key in (("sourceDrift","sourceChange"),("relativeChange","relativeChange"),
                  ("listenerChange","receiverChange")):
        level(fit[k],proof[key])
    pilot=setting(controls[1][1])
    require(abs(pilot-100)<=0.02, "pilot code")
    gain=proof["relativeChange"]["phasePS"]/pilot
    origin=proof["center"]["difference"]["phasePS"]
    target=((-origin if gain>0 else origin)%PERIOD)/abs(gain)
    command=controls[2][1]["fs"]
    require(0<=target<400 and abs(wrap(target-pilot)*1000-command)<=0.500001 and
            fit["commandFS"]==command, "wrong correction")
    calculated=(pilot+command/1000)%PERIOD
    close(fit["pilotPS"],pilot)
    close(fit["gain"],gain)
    close(fit["targetPS"],calculated)
    actual=setting(controls[2][1])
    require(abs(actual-calculated)<=0.02 and abs(calculated-target)<0.001,"codes do not match correction")
    final=checks[-1][0]
    for c in (proof["center"],proof["pilot"]):
        source=compare(c["phase"][0],final["phase"][0])
        require(source["qualified"] and abs(source["phasePS"])<=12 and
                max(map(abs,source["blocksPS"]))<=20, "unstable reference")
    end=final["difference"]
    delta=compare(proof["pilot"]["difference"],end)
    require(delta["qualified"] and abs(wrap(delta["phasePS"]-(actual-pilot)*gain))<=15 and
            abs(end["phasePS"])<=12 and max(map(abs,end["blocksPS"]))<=20,"unverified residual")
    require(len(report["stability"])==1, "stability report")
    z=report["stability"][0]
    require(z["changes"]==z["minority"]==0 and z["ticksFromFirst"]==[0]*128 and
            abs(z["receiverRequestPS"]-actual)<=0.500001,"reference moved")
    return dict(source=controls[0][0]["id"]["port"],listener=controls[0][1]["id"]["port"],
                beforePS=origin,trialPS=proof["pilot"]["difference"]["phasePS"],
                responsePS=proof["relativeChange"]["phasePS"],commandFS=command,
                heldCode=controls[3][1]["code"],finalPS=end["phasePS"],blocksPS=end["blocksPS"],
                digitalEvents=128,reportedTickChanges=0,periodPS=400,measuredAperture=False)


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipt",type=Path)
    args=parser.parse_args()
    try:
        print(json.dumps(inspect(json.loads(args.receipt.read_bytes())),indent=2,allow_nan=False))
    except (KeyError,ValueError,TypeError,IndexError,OverflowError,OSError) as e:
        parser.error(str(e))
