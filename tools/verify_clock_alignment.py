#!/usr/bin/env python3
"""Check shared TDC returns, the post-capture recheck, volatile DAC receipts and the
reported 128-event coarse stability result of a completed internal alignment.
No front-panel measurement is inferred. No driver access is performed.
"""
from pathlib import Path
import argparse
import json
import math
from statistics import median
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


def paired_residuals(packet, center):
    """Spread around the two-detector phase estimate, not ADC aperture jitter.

    The first pair is the qualification pulse. Keep it in continuity() and
    the wire audit, but use the same 32 pairs as the circular phase fit here.
    Subtract within each pair so shared movement is not counted twice.
    """
    a,b=(r["samples"] for r in packet["reports"])
    require(len(a)==len(b)==33 and math.isfinite(center), "missing phase estimate")
    residual=[]
    for i,(x,y) in enumerate(zip(a,b),1):
        require(x["index"]==y["index"]==i and not x["clipped"] and not y["clipped"],
                "unpaired or clipped pulse")
        if i==1:
            continue
        # observe() has checked both integer codes and widths against the
        # scalar hardware replies. Reduce before division to avoid rounding
        # an entire detector interval into the sub-sample residual.
        u,v=((s["units"]%s["width"])/s["width"] for s in (x,y))
        residual.append(wrap(PERIOD*(v-u)-center))
    ordered=sorted(map(abs,residual))
    return dict(count=len(residual),rmsPS=math.sqrt(math.fsum(x*x for x in residual)/len(residual)),
                p95AbsPS=ordered[math.ceil(0.95*len(residual))-1],maxAbsPS=ordered[-1],
                peakToPeakPS=max(residual)-min(residual))


def check_events(report, packet, alignment):
    """Join the bounded driver calls and the final common pulse.

    The REF and fine-event arrays are the same raw headers returned by
    live-bus. Eliminate the independent counter starts before converting
    ticks to floating point. No assumption about a symmetric route.
    """
    from verify_live_bus import audit, MASK, CYCLES
    docs = report["detector"]["triggers"]
    n=len(report["detector"]["packets"])
    require([len(d["arms"]) for d in docs]==[4]*n+[64,64], "missing diagnostic trigger receipts")
    prior = None
    events = []
    for k,doc in enumerate(docs):
        audit(doc)
        require(doc["input"]=="CH 1" and not doc["rising"] and doc["programmedMV"]==40 and
                doc["points"]==4096 and doc["segments"]==1 and doc["diagnostic"] and
                doc["bandMHz"]==(20,175,300)[report["controls"][0][0]["words"][15]>>14] and
                all(doc[side]==report[side] for side in CYCLES), "different setup")
        for row in doc["arms"]:
            require(row["hit"] and not row["partial"] and not row["cancelled"], "incomplete digital pair")
            if prior:
                for name in CYCLES:
                    head = [int(w,0) for w in row[name+"Header"]]
                    require(row[name+"Cycle"]["ordinal"]==prior[name+"Cycle"]["ordinal"]+1 and
                            head[14]==prior[name+"REF"] and
                            row[name+"Cycle"]["beganUS"]>=prior[name+"Cycle"]["publishedUS"],
                            "trigger batch discontinuity")
            prior=row
            if k>=n:
                events.append(row)
        if k!=n:
            pair=report["controls"][min(k,n)]
            for side,c in zip(CYCLES,pair):
                require(c["ordinal"]==prior[side+"Cycle"]["ordinal"] and c["reference"]==prior[side+"REF"],
                        "command does not match last trigger")
    require(report["controls"][0][0]["sessionUS"]==docs[0]["arms"][-1]["b"]["readyUS"], "session start")
    for k,group in enumerate(report["detector"]["packets"]):
        last=docs[k]["arms"][-1]
        next_arm=docs[k+1]["arms"][0]
        for i,side in enumerate(CYCLES):
            h=[int(u,0) for u in next_arm[side+"Header"]]
            require(group["handoffs"][0]["opened"][i][0]>last[side+"Cycle"]["publishedUS"] and
                    group["handoffs"][-1]["closed"][i][-1]<next_arm[side+"Cycle"]["beganUS"] and
                    group["reports"][i]["samples"][-1]["reference"]<(h[16]&MASK), "detector out of sequence")
    tx,rx=packet["reports"]
    first=rx["samples"][0]["reference"]-tx["samples"][0]["reference"]
    points=[]
    for x,y in zip(tx["samples"][1:],rx["samples"][1:]):
        f=(y["rawCode"]-rx["lower"])/y["width"]-(x["rawCode"]-tx["lower"])/x["width"]
        points.append(6400*(y["reference"]-x["reference"]-first)+400*(y["phase"]-x["phase"]-f))
    fraction=math.fsum(points)/32
    epoch=events[0]["listenerREF"]-events[0]["sourceREF"]
    require(all(x["listenerREF"]-x["sourceREF"]==epoch for x in events), "unstable hardware REF")
    coarse=6400*(epoch-first)-fraction
    require(alignment["firstTick"]==first and alignment["triggerTick"]==epoch and 0<coarse<204800,
            "backplane counter origin")
    close(alignment["fractionalPS"],fraction)
    close(alignment["coarsePS"],coarse)
    delay=[]
    for row in events:
        w=[int(u,0) for u in row["sourceHeader"]]
        lo,hi=w[6]&65535,w[6]>>16&65535
        require((lo,hi)==(tx["lower"],tx["upper"]), "changed TDC calibration")
        fine=next(u&MASK for u in w[16:21] if u>>61==5)
        if lo <= (fine&255) <= hi:
            delay.append(coarse-400*((fine>>8&15)-((fine&255)-lo)/(hi-lo)))
    return dict(verifiedPairs=sum(len(doc["arms"]) for doc in docs),alignedPairs=len(events),
                coarsePS=coarse,validFine=len(delay),clippedFine=len(events)-len(delay),
                offsetRangePS=[min(delay),max(delay)] if delay else None,measuredAperture=False)


def check_hold(summary):
    """Verify the pause between arms 64 and 65 against both device counters."""
    hold = summary["hold"]
    require(type(hold) is dict and set(hold) == {"seconds", "idleUS", "referenceTicks"} and
            all(type(n) is int for n in hold.values()) and hold["seconds"] in (60, 300, 900) and
            summary.get("recheck") is not None, "invalid hold request")
    before, after = summary["triggers"][-2:]
    x, y = before["arms"][-1], after["arms"][0]
    require(x["sequence"] == 64 and y["sequence"] == 1 and x["hit"] and y["hit"], "hold boundary")
    a, b = x["sourceCycle"], x["listenerCycle"]
    c, d = y["sourceCycle"], y["listenerCycle"]
    idle = min(c["beganUS"], d["beganUS"])-max(a["publishedUS"], b["publishedUS"])
    lower = min(c["armedUS"], d["armedUS"])-max(a["observedUS"], b["observedUS"])
    upper = max(c["observedUS"], d["observedUS"])-min(a["armedUS"], b["armedUS"])
    ticks = y["sourceREF"]-x["sourceREF"]
    goal = hold["seconds"]*1_000_000
    margin = 4000 + goal//1000
    require(hold["idleUS"] == idle and goal <= idle <= goal+5_000_000 and
            idle <= lower <= upper <= goal+6_000_000, "unproven idle time")
    require(hold["referenceTicks"] == ticks == y["listenerREF"]-x["listenerREF"] and
            goal*625 <= ticks*4 <= (goal+6_000_000)*625 and
            (lower-margin)*625 <= ticks*4 <= (upper+margin)*625, "counter hold interval")
    return dict(seconds=hold["seconds"], idleUS=idle, referenceTicks=ticks)


def adjustment(previous,fit,checks,trim,after):
    """Recompute a non-wrapping feedback step from three measurements."""
    corrected = checks[2][0]
    measured = checks[3][0]
    origin = corrected["difference"]["phasePS"]
    require(4<abs(origin)<=12 and all(x*origin>0 for x in corrected["difference"]["blocksPS"]),
            "unstable or unnecessary small correction")
    travel = previous-fit["pilotPS"]
    predicted = travel*fit["gain"]
    actual = compare(checks[1][0]["difference"],corrected["difference"])["phasePS"]
    slope = (predicted+wrap(actual-predicted))/travel if abs(travel)>=50 else fit["gain"]
    require(0.85<=abs(slope)<=1.15 and slope*fit["gain"]>0,"invalid local gain")
    close(trim["localGain"],slope)
    close(trim["previousPS"],previous)
    command=after["fs"]
    require(trim["commandFS"]==command and abs(command+origin*1000/slope)<=0.500001,"invalid feedback code")
    target=previous+command/1000
    close(trim["targetPS"],target)
    final=setting(after)
    require(0.05<=target<=399.95 and abs(final-target)<=0.02,"new DAC branch")
    for prior,_ in checks[:3]:
        change=compare(prior["phase"][0],measured["phase"][0])
        require(change["qualified"] and abs(change["phasePS"])<=12 and
                max(map(abs,change["blocksPS"]))<=20,"drifting reference after feedback")
    change=compare(corrected["difference"],measured["difference"])
    move=(final-previous)*slope
    end=measured["difference"]
    require(change["qualified"] and abs(wrap(change["phasePS"]-move))<=5 and
            change["phasePS"]*move>0 and abs(end["phasePS"])<=4 and
            max(map(abs,end["blocksPS"]))<=12, "invalid refined residual")
    return final, move


def inspect(report):
    trim=report["detector"].get("refinement")
    stages=[1,2,3,6] if trim is not None else [1,2,3]
    n=len(stages)
    require(report["mode"]=="clock-align-disconnected" and report["acquisitions"]==[4]*n+[128],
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
    require(len(controls)==n+1 and len(packets)==len(rounds)==n,"incomplete stages")
    for k,receipts in enumerate(controls):
        phase_pair(receipts)
        for i,c in enumerate(receipts):
            require(c["step"]==(stages+[4])[k] and c["id"]==report[("source","listener")[i]], "wrong owner or step")
            if k:
                p=controls[k-1][i]
                require(c["previous"]==p["code"] and c["sequence"]==p["sequence"]+1 and
                        c["words"][15]==p["words"][15] and
                        c["ordinal"]==p["ordinal"]+(128 if k==n else 4) and
                        all(c[name]==p[name] for name in ("id","role","zero","stepAS","sessionUS","tableSHA256")),
                        "stale or switched controls")
    require(len(summary["continuity"])==n,"missing continuity proof")
    checks=[]
    post=summary.get("recheck")
    trials=list(zip(packets,rounds,summary["continuity"],stages))
    if post is not None:
        trials.append((post["packet"],post["round"],post["continuity"],4))
    for k,(packet,measured,data0,step) in enumerate(trials):
        require(len(packet["handoffs"])==33, "detector count")
        data, stamps=observe(controls[k],[packet],step,True)
        require(data["commonPulse"], "local measurements cannot certify shared capture")
        for side in range(2):
            d=data["phase"][side]
            name=("source","listener")[side]
            row=measured[name]
            require(stamps[side][-1] in (8,9,10,11) and row["count"]==32, "missing detector sequence")
            if k<n:
                require(controls[k+1][side]["reference"]>stamps[side][3], "stale trigger")
            else:
                last=summary["triggers"][-1]["arms"][-1]
                require(packet["handoffs"][0]["opened"][side][0]>last[name+"Cycle"]["publishedUS"] and
                        packet["reports"][side]["samples"][0]["start"]>last[name+"REF"] and
                        controls[k][side]["writes"]==0 and controls[k][side]["code"]==controls[k-1][side]["code"],
                        "recheck not after held trigger pair")
            if k:
                require(stamps[side][:3]==checks[k-1][1][side][:3] and stamps[side][4:]==checks[k-1][1][side][4:]
                        and packet["handoffs"][0]["opened"][side][0]>
                        packets[k-1]["handoffs"][-1]["closed"][side][-1],"detector context changed")
            level(row["level"],d)
            close(row["firstPS"],wrap(data["qualificationPS"][side]))
            for field in ("concentration","rmsPS","maxPS"):
                close(row[field],d[field])
        level(measured["difference"],data["difference"])
        if "triggers" in summary:
            x,y=packet["reports"]
            dt=y["samples"][0]["reference"]-x["samples"][0]["reference"]
            require(data0["firstTick"]==dt,"wrong counter origin")
            close(data0["fractionalPS"],math.fsum(6400*(b["reference"]-a["reference"]-dt)+
                  400*(b["phase"]-a["phase"]+(a["rawCode"]-x["lower"])/a["width"]-
                       (b["rawCode"]-y["lower"])/b["width"])
                  for a,b in zip(x["samples"][1:],y["samples"][1:]))/32)
        for key,value in continuity(packet).items():
            close(data0[key],value)
        checks.append((data,stamps))
    follow={}
    if checks[0][1][0][-1]==11:
        require(post is not None,"missing post-trigger clock recheck")
        current,_=checks.pop()
        previous=checks[-1][0]
        for start,finish in zip(previous["phase"],current["phase"]):
            move=compare(start,finish)
            require(move["qualified"] and abs(move["phasePS"])<=12 and
                    max(map(abs,move["blocksPS"]))<=20,"clock moved during trigger series")
        latest=current["difference"]
        delta=compare(previous["difference"],latest)
        drift=delta["phasePS"]
        close(post["driftPS"],drift)
        require(delta["qualified"] and abs(latest["phasePS"])<=6 and abs(drift)<=6 and
                max(map(abs,latest["blocksPS"]+delta["blocksPS"]))<=12,"recheck failed")
        a,b=summary["continuity"][-1],post["continuity"]
        shift=6400*(b["firstTick"]-a["firstTick"])+b["fractionalPS"]-a["fractionalPS"]
        require(abs(shift)<=6 and abs(shift+drift)<=0.1,"counter slipped during trigger series")
        live=6400*(summary["reference"]["triggerTick"]-b["firstTick"])-b["fractionalPS"]
        require(0<live<204800,"invalid rechecked origin")
        follow=dict(recheckPS=latest["phasePS"],driftPS=drift,liveCoarsePS=live,
                    pairedResiduals=dict(
                        aligned=paired_residuals(packets[-1],previous["difference"]["phasePS"]),
                        rechecked=paired_residuals(post["packet"],latest["phasePS"])))
    else:
        require(post is None,"unsupported post-trigger evidence")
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
    final=checks[2][0]
    for c in (proof["center"],proof["pilot"]):
        source=compare(c["phase"][0],final["phase"][0])
        require(source["qualified"] and abs(source["phasePS"])<=12 and
                max(map(abs,source["blocksPS"]))<=20, "unstable reference")
    end=final["difference"]
    delta=compare(proof["pilot"]["difference"],end)
    require(delta["qualified"] and abs(wrap(delta["phasePS"]-(actual-pilot)*gain))<=15 and
            abs(end["phasePS"])<=12 and max(map(abs,end["blocksPS"]))<=20,"unverified residual")
    movements=[fit["relativeChange"]["phasePS"],(actual-pilot)*gain]
    if trim is not None:
        actual,motion=adjustment(actual,fit,checks,trim,controls[3][1])
        movements.append(motion)
        end=checks[-1][0]["difference"]
    if checks[0][1][0][-1]>=9:
        require("triggers" in summary and "reference" in summary, "missing event evidence")
        for i,motion in enumerate(movements):
            a,b=summary["continuity"][i:i+2]
            change=6400*(b["firstTick"]-a["firstTick"])+b["fractionalPS"]-a["fractionalPS"]
            require(abs(change+motion)<=20,"whole-period phase error")
    require(len(report["stability"])==1, "stability report")
    z=report["stability"][0]
    require(z["changes"]==z["minority"]==0 and z["ticksFromFirst"]==[0]*128 and
            abs(z["receiverRequestPS"]-actual)<=0.500001,"reference moved")
    detail=dict(refinementFS=trim["commandFS"]) if trim else {}
    detail.update(follow)
    if "triggers" in summary or "reference" in summary or "firstTick" in summary["continuity"][0]:
        detail["backplane"]=check_events(report,packets[-1],summary["reference"])
    if "hold" in summary:
        require("backplane" in detail, "unverified hold")
        detail["hold"]=check_hold(summary)
    return dict(source=controls[0][0]["id"]["port"],listener=controls[0][1]["id"]["port"],
                bandMHz=(20,175,300)[controls[0][0]["words"][15]>>14],
                beforePS=origin,trialPS=proof["pilot"]["difference"]["phasePS"],
                responsePS=proof["relativeChange"]["phasePS"],commandFS=command,
                heldCode=controls[-1][1]["code"],finalPS=end["phasePS"],blocksPS=end["blocksPS"],
                digitalEvents=128,reportedTickChanges=0,periodPS=400,measuredAperture=False,**detail)


def idle_restart_times(rows, restarts):
    """Split the complete listener-expiry to next-source-arm intervals.

    This includes every adjacent pair, not just the 32 most recent intervals
    in the UI. Compute total percentiles from actual totals, never as a sum
    of marginal percentiles. Count a renewal on either side once.
    """
    def distribution(us):
        return dict(count=len(us), min=min(us), median=median(us),
                    p95=sorted(us)[(95*len(us)-1)//100], max=max(us))

    intervals = []
    boundaries = []
    for index, (a, b) in enumerate(zip(rows, rows[1:]), 1):
        listener, source, upcoming = a["listenerCycle"], a["sourceCycle"], b["sourceCycle"]
        times = [listener["observedUS"], listener["publishedUS"], source["observedUS"],
                 source["publishedUS"], upcoming["beganUS"], upcoming["armedUS"]]
        costs = [y-x for x, y in zip(times, times[1:])]
        require(min(costs) >= 0 and sum(costs) == restarts[index-1], "invalid restart chronology")
        intervals.append(costs)
        if listener["renewalOffered"] or source["renewalOffered"]:
            boundaries.append(index)
    names = ("listenerStopUS", "sourceResponseUS", "sourceStopUS", "nextSetupDelayUS", "nextArmUS")
    return dict(zip(names, map(distribution, zip(*intervals))),
                fullRestartUS=distribution(restarts), renewalArmIndex=boundaries)


def renewed_wait(sessions, checked):
    """Cross-check a Normal run bracketed by two independently audited step runs.

    The host times bracket the two events. Only the reference counters
    establish whether both devices retained the same coarse tick across
    the wait. No analog phase estimate is made here.
    """
    require(len(sessions) == len(checked) == 3, "provide before, Normal and after in order")
    first, wait, last = checked
    keys = ("input", "edge", "requestedMV", "segments", "bandMHz", "sourcePort", "listenerPort")
    require(all(first[k] == wait[k] == last[k] for k in keys) and first["segments"] == 1 and
            first["points"] == last["points"] and first["programmedMV"] == last["programmedMV"] and
            all(x["testStep"] and x["completedPairs"] == x["arms"] and x["arms"] >= 2 and
                not x["backplane"]["nonzeroTicks"] and not x["backplane"]["outsideWindow"] and
                x["physicalWindowReads"] >= 4*x["arms"] for x in (first, last)), "event witnesses")
    require(not wait["testStep"] and wait["gatedReadout"] and not wait["completedPairs"] and
            not wait["physicalWindowReads"] and not wait["partialPairs"] and not wait["cancellations"] and
            all(wait["renewals"][k] for k in ("source", "listener")), "no complete paired renewal")
    rows = sessions[1]["arms"]
    windows = [(row["sourceCycle"]["armedUS"], row["listenerCycle"]["observedUS"]) for row in rows]
    span = windows[-1][1]-windows[0][0]
    active = sum(stop-start for start, stop in windows)
    restarts = [new[0]-old[1] for old, new in zip(windows, windows[1:])]
    require(span >= 60_000_000 and 0 < active <= span and min(restarts) > 0 and
            active+sum(restarts) == span, "invalid Normal interval")
    left, right = sessions[0]["arms"][-1], sessions[2]["arms"][0]
    a, b = left["sourceCycle"], left["listenerCycle"]
    c, d = right["sourceCycle"], right["listenerCycle"]
    lower = min(c["armedUS"], d["armedUS"])-max(a["observedUS"], b["observedUS"])
    upper = max(c["observedUS"], d["observedUS"])-min(a["armedUS"], b["armedUS"])
    ticks = right["sourceREF"]-left["sourceREF"]
    margin = 4000+upper//1000
    require(0 < span <= lower <= upper and ticks == right["listenerREF"]-left["listenerREF"] and
            (lower-margin)*625 <= ticks*4 <= (upper+margin)*625, "clock moved across Normal")
    return dict(normalArms=len(windows), sourceRenewals=len(wait["renewals"]["source"]),
                listenerRenewals=len(wait["renewals"]["listener"]), normalSpanUS=span,
                sourceArmToListenerExpiryUS=active, listenerExpiryToNextArmUS=sum(restarts),
                restartTiming=idle_restart_times(rows, restarts),
                witnessIntervalTicks=ticks, witnessBoundsUS=[lower, upper], measuredAperture=False)


def follow(report, sessions, require_renewal=False):
    """Audit a contiguous series of shared-trigger receipts after alignment.

    Clock alignment only sets an origin. Subsequent bus headers confirm
    counters, roles, routes and timestamps but contain no phase DAC readback.
    They cannot establish that the phase stayed fixed during a gap.
    """
    from verify_live_bus import audit, MASK, CYCLES
    verified=inspect(report)
    detail=verified.get("backplane")
    require(detail is not None and sessions, "missing alignment events or shared receipts")
    d=report["detector"]
    latest=d.get("recheck")
    packet=latest["packet"] if latest else d["packets"][-1]
    origin=verified.get("liveCoarsePS",detail["coarsePS"])
    epoch=d["reference"]["triggerTick"]
    require(type(epoch) is int and abs(epoch)<1<<61, "bad trigger epoch")
    heads=report["controls"][-1]
    ordinals=[c["ordinal"] for c in heads]
    refs=[c["reference"] for c in heads]
    reports=packet["reports"]
    end=max(d["triggers"][-1]["arms"][-1][s+"Cycle"]["publishedUS"] for s in CYCLES)
    if latest:
        end=max(end,*[c[-1] for c in packet["handoffs"][-1]["closed"]])
    lastHardware=[max(r["samples"][-1]["reference"],ref) for r,ref in zip(reports,refs)]
    results=[]
    for doc in sessions:
        stats=audit(doc)
        require(doc["bandMHz"]==verified["bandMHz"] and all(doc[s]==report[s] for s in CYCLES),
                "binding, role or bandwidth changed")
        delays=[]
        changes=[]
        clipped=outside=0
        for row in doc["arms"]:
            for i,(name,sensor) in enumerate(zip(CYCLES,reports)):
                head=[int(w,0) for w in row[name+"Header"]]
                cycle=row[name+"Cycle"]
                require(cycle["ordinal"]==ordinals[i]+1 and head[14]==refs[i] and
                        cycle["beganUS"]>=end,"gap or replay in shared trigger chain")
                require((head[6]&65535,(head[6]>>16)&65535)==(sensor["lower"],sensor["upper"]),
                        "changed TDC endpoints")
                ordinals[i]+=1
                if row["hit"]:
                    require((head[16]&MASK)>lastHardware[i],"replayed hardware timestamp")
                    lastHardware[i]=refs[i]=row[name+"REF"]
                if i==0:
                    fine=[x&MASK for x in head[16:21]+head[32:37] if x>>61==5]
            end=max(row[s+"Cycle"]["publishedUS"] for s in CYCLES)
            if not row["hit"]:
                continue
            require(len(fine)==doc["segments"], "missing fine timestamp")
            lo,hi=reports[0]["lower"],reports[0]["upper"]
            for key,raw in zip(("First","REF") if len(fine)==2 else ("REF",),fine):
                change=row["listener"+key]-row["source"+key]-epoch
                changes.append(change)
                if not lo<=raw&255<=hi:
                    clipped+=1
                    continue
                ps=origin+6400*change-400*((raw>>8&15)-((raw&255)-lo)/(hi-lo))
                if abs(change)>1 or not 0<ps<204800:
                    outside+=1
                else:
                    delays.append(ps)
        require(len(changes)==stats["recordsPerModule"]==len(delays)+clipped+outside,"timing count")
        stats["backplane"]=dict(validFine=len(delays),clippedFine=clipped,outsideWindow=outside,
            nonzeroTicks=sum(t!=0 for t in changes),tickRange=[min(changes),max(changes)] if changes else None,
            offsetRangePS=[min(delays),max(delays)] if delays else None)
        results.append(stats)
    verified["following"]=dict(originPS=origin,rechecked=bool(latest),phaseReadBackDuringCapture=False,
                               measuredAperture=False,sessions=results)
    if require_renewal:
        require(latest is not None, "renewal needs a post-trigger clock check")
        verified["following"]["renewedWait"] = renewed_wait(sessions, results)
    return verified


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipt",type=Path)
    parser.add_argument("--require-trigger-evidence", action="store_true",
                        help="require original event headers and an independently verified backplane origin")
    parser.add_argument("--require-recheck", action="store_true",
                        help="require 33 independently measured pulses after the last 128 pairs")
    parser.add_argument("--require-hold",type=int,choices=(60,300,900),
                        help="require a verified interval in seconds between pairs 64 and 65")
    parser.add_argument("--require-renewal", action="store_true",
                        help="verify clock continuity across a full quiet Live renewal between two step runs")
    parser.add_argument("--follow",type=Path,nargs="+",
                        help="audit uninterrupted live-bus receipt files in capture order after alignment")
    args=parser.parse_args()
    try:
        record=json.loads(args.receipt.read_bytes())
        require(not args.require_renewal or args.follow, "renewal requires --follow")
        result=follow(record,[json.loads(p.read_bytes()) for p in args.follow],
                      args.require_renewal) if args.follow else inspect(record)
        if args.require_hold is not None:
            require(result.get("hold",{}).get("seconds")==args.require_hold,"missing or different hold duration")
        if args.require_recheck:
            require("recheckPS" in result,"missing post-trigger recheck")
        if args.require_trigger_evidence:
            require("backplane" in result, "missing raw hardware trigger evidence")
        print(json.dumps(result,indent=2,allow_nan=False))
    except (KeyError,ValueError,TypeError,IndexError,OverflowError,OSError) as e:
        parser.error(str(e))
