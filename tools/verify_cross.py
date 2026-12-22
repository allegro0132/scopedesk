"""Independent replay of a pair of externally correlated reference waits."""
import argparse
import contextlib
import io
import json
from pathlib import Path
import sys

if __package__:
    from .prepare_pair import Pair
    from .verify_session import require, check
    from .verify_stream import pair
else:
    from prepare_pair import Pair
    from verify_session import require, check
    from verify_stream import pair


def geometry(full_rate):
    return (1,268435456) if full_rate else (1250,16777216)


def verify_burst(e, name, rid, event_dma=False, barrier=False,full_rate=False):
    divisor,stride=geometry(full_rate)
    s,v,t,u=(e[k] for k in ('path','control','trace','times'))
    require(all(len(x)==16 for x in (s,v,t,u)),name+' vector length')
    for x in (*s,*v,*t,*u):
        pair(x)
    source=name=='A'
    check(e,name,card=name,registryID=rid,verified=True,source=source,busMasterRequested=event_dma,
          registerReads=pair(v[2])[0],registerWrites=pair(v[2])[1],elapsedUS=v[3])
    initial=pair(s[1])
    value,route=pair(s[3])
    restored=pair(s[4])
    status=(0x3c076,0x3c077)
    require(pair(s[0])==(9,1) and initial[0]==restored[0]==s[2]==0 and
            initial[1] in (0,2,0x4000) and route in (0,0x6000f) and pair(s[5])[0]==0 and
            pair(s[6])==(2,2) and pair(s[7])==(29 if source else 6,3 if event_dma else 0),name+' routing evidence')
    if source:
        w1,w2=pair(s[13])
        require(pair(s[5])[1] in (0,0x2322) and 0<w1<w2<e['registerWrites'] and
                0<u[10]<=s[8]<=s[10]<=s[9] and u[9]<=s[11]<=s[12] and
                s[10]-u[10]<100000 and u[9]-u[10]<160000,name+' TX lifetime')
    else:
        require(pair(s[5])[1]==0xffffffff and s[10]==s[11]==s[13]==u[10]==0 and
                (value==0x10108 or value==initial[1] in (0,2) or
                 (initial[1]==2 and value in status and not route)) and
                (restored[1] in (initial[1],0x4000) or (initial[1]==2 and restored[1] in status)),
                name+' receiver never drives')
    require(0<s[8]<=s[9]<=u[0] and u[2]<=u[5] and s[12]-s[8]==v[3]<350000
            and (barrier or not any(u[13:])),name+' epoch')
    if barrier:
        require(not source and event_dma and u[7]<=u[13]<=u[14]<=u[11] and
                u[14]-u[13]<110000 and 1<=u[15]<=550,name+' missing receiver deadline')
    if event_dma:
        require(u[7]<=u[11]<=u[12]<=s[12] and (not source or s[11]<=u[11]),name+' DMA before STOP')
    else:
        require(not any(u[11:13]),name+' unexpected DMA')
    for n in range(2):
        first,last,left,pulse,end=u[n*5:n*5+5]
        raw,done=pair(s[14+n])
        require(0<first<=last<=left<=s[12] and done==n and 64<=raw<stride-4096,
                name+' pretrigger '+str(n))
        if source:
            require(max(first+8000,last)<=pulse<=end<=left,name+' observed pulse')
        else:
            require(pulse==end==0,name+' no local pulse')
    polls,seen=pair(v[7])
    idle,serial=pair(t[4])
    config,mask=pair(t[5])
    require(3<=polls<=320 and 3<=idle<=384 and serial>=4 and config>=4 and mask&3==2 and
            e['registerReads']==(107 if source else 105)+polls+idle+serial+config<=1100 and
            e['registerWrites']==(61 if source else 53)-int(event_dma)+2*(polls+idle)<=1700,name+' I/O totals')
    count,pulses=pair(t[9])
    hist=[x for word in t[10:14] for x in pair(word)]
    require(3<=count<=8 and not any(hist[count:]),name+' history size')
    history=[x&255 for x in hist[:count]]
    at=[x>>8 for x in hist[:count]]
    require(history==e['history'] and set(history)<={3,5,6,10} and history.count(5)==2
            and history[-1]==10 and history.count(10)==1 and history[0] in (3,5)
            and all(x!=y for x,y in zip(history,history[1:])) and seen==sum(1<<k for k in set(history))
            and at==sorted(set(at)) and at[0]==1 and at[-1]==polls,name+' two separate waits')
    require(pair(v[0])==(0,10) and pair(v[1])==(0x7fff,1) and not v[4]
            and pair(v[5])==(1,history[0]) and pair(v[6])==(10,1) and v[8]==v[10] in (0,4160)
            and v[9]==v[11]==2 and pair(v[12])==(0xc03,divisor) and v[13]==0xd3 and
            pair(v[14])==(65535,65535) and all(x&~0x40000==0x402 for x in pair(v[15])),
            name+' stable completion')
    require(pair(t[0])[0]==pair(t[0])[1] in (0,4) and pair(t[1])[0]==pair(t[2])[0] in (0,2)
            and pair(t[1])[1]==16 and pair(t[2])[1] in (0x13,0xd3)
            and pair(t[3])==(0x8e0,0x80000440) and pair(t[6])==(2048,stride)
            and t[7]==divisor and pair(t[8])==(0xf004,12 if source else 0) and
            pulses==(2 if source else 0) and not any(t[14:]),name+' mode and health')
    fields=dict(CrossArmed=0,CrossSource=int(source),CrossReady=1,CrossFailure=0,CrossStage=9,
                CrossFlags=0x7fff,CrossReads=e['registerReads'],CrossWrites=e['registerWrites'],
                CrossIdle=1,CrossStopped=65535,CrossEntered=2,CrossPassed=2,CrossPulses=pulses,
                CrossReleased=int(source),CrossRestored=1)
    if not source:
        fields['CrossWaitUS']=u[0]
    return fields


def verify_trial(report,ids,events=(),barrier=False,full_rate=False):
    check(report,'trial',verified=True,errors=[])
    require(not {'receiverOnly','sourceOnly'} & report.keys(),'incomplete trial')
    p=report['pair']
    check(p,'pair',verified=True,referenceSource='PXI_Clk10',triggerSource='A → PXI_Trig0 → B',
          sampleSkewCalibrated=False,waveformsTransferred=False)
    a,b=p['a'],p['b']
    fields={n:verify_burst(d,n,rid,n in events,barrier and n=='B',full_rate) for n,d,rid in zip('AB',(a,b),ids)}
    ua,ub=a['times'],b['times']
    require(ids[0]!=ids[1] and report['announcedUS']==ub[0]==ua[10] and
            ub[0]<=a['path'][10] and ub[7]<=a['path'][11],'peer inactive at submit')
    windows=[]
    for i in (0,5):
        width=ub[i+2]-ub[i+1]
        require(ub[i+1]<=ua[i+3]<=ua[i+4]<=ub[i+2] and width<=5000,'unmatched edge')
        windows.append(width)
    require(windows==p['observationWindowsUS'],'time bracket mismatch')
    return fields


def verify_binding(root,version=74,through='live'):
    require(version==74 and through in ('cross','live'),'unsupported reference version')
    p=Pair(version,root)
    with contextlib.redirect_stdout(io.StringIO()):
        p.run()
    report=p.read('pair-trigger')
    result=dict(probeVersion=version,referenceSource='PXI_Clk10',trial=report,snapshots=16,
                sharedTriggerVerified=True,sampleSkewCalibrated=False,waveformsTransferred=False)
    extra=verify_trial(report,p.ids)
    for n in 'AB':
        require(not p.last[n].keys() & extra[n].keys(),n+' stale trial')
        p.last[n]=dict(p.last[n],**extra[n])
    p.snapshot('cross',aligned=True)
    if through=='cross':
        return result
    for name,rid in zip('AB',p.ids):
        check(p.read(name+'-recheck-both'),name,registryID=rid,card=name,configStatus='0x00000020',
              done=True,pciRestored=True,sequence=3,signature='0x4F68696F',verified=True)
        p.last[name]=dict(p.last[name],Recheck=3)
    for stage in ('both','live'):
        p.snapshot(stage,aligned=True)
        result['snapshots']+=1
    require(p.read('preflight')['chassis']==p.read('host-live'),'preflight mismatch')
    return result


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path,nargs='?',default=Path('build'))
    parser.add_argument('--version',type=int,default=74)
    parser.add_argument('--through',choices=('cross','live'),default='live')
    args=parser.parse_args()
    try:
        print(json.dumps(verify_binding(args.root,args.version,args.through),indent=2))
    except (KeyError,TypeError,ValueError,RuntimeError,IndexError,OSError) as exc:
        sys.exit(f'Invalid reference trial: {exc}')

