"""Offline validation of the on-board timer → internal reference probe."""
import argparse
import json
from pathlib import Path
import sys

if __package__:
    from .verify_calibration import NativePair, inspect_pair, final_checks
    from .verify_edge_record import event_payload
    from .verify_ring import pairs
    from .verify_session import require, check
else:
    from verify_calibration import NativePair, inspect_pair, final_checks
    from verify_edge_record import event_payload
    from verify_ring import pairs
    from verify_session import require, check


def decode(words,name,rid,version):
    require(type(words) is list and len(words) in (16,64) and name in ('A','B') and
            type(version) is int and 115<=version<65536 and int(rid,16)>0,'timer identity')
    lo,hi=zip(*pairs(words[:16]))
    full=len(words)==64
    tagged=version>=202
    tone=hi[0] in (0x5160b430,0x5160b431)
    require(not tone or tagged,'unsupported test tone')
    marker=(0x5160b430 if full else 0x5160b431) if tone else (0x5160f105 if full else 0x5160f106)
    checks=0x20004 if version>=117 else 4
    if tagged:
        checks|=(51 if tone else 36)<<24
    route=(hi[2]==3 and lo[3]==0) if version>=117 else (
        hi[2] in (2,0x10130,0x3c076,0x3c077) and lo[3] in (0,0x6000f))
    require(lo[0]==0x51600000+version-5 and hi[0]==marker and rid==hex(words[1]) and
            lo[2]==2 and route and hi[3] in (2,0x4000,0x3c076,0x3c077),'internal route')
    quiet=hi[4:7]
    start,end=lo[7],hi[7]
    span=end-start
    require(lo[4]+1000<=lo[5] and lo[5]+1000<=lo[6]<=start<6000 and
            all(not x%8 for x in quiet) and 64<=quiet[0]<quiet[1]<quiet[2]<1<<28 and
            250<=span<21000 and end<=hi[12]<350000,'quiet latches or timer interval')
    polls,seen=lo[8],hi[8]
    first,last=lo[9],hi[9]
    n,status=lo[10],hi[10]
    require(4<=polls<=96 and seen&32 and not seen&~0x468 and first in (3,5) and seen&(1<<first) and
            0<status<=65535 and not status&256 and 1<=lo[13]<=2304 and 1<=hi[13]<=1120 and
            lo[14] in (0,2) and hi[14] in (0,4) and lo[15]==checks and hi[15]==1,'capture state')
    info=dict(card=name,registryID=rid,words=words,records=n,activeUS=span,quietBytes=list(quiet),
              segments=[],masterUS=0)
    if tagged:
        info['receiver']='TestTone' if tone else 'FrequencyOut'
    if not full:
        require(n<2 and span>=16000 and lo[12]==0x7d7f and last in (3,5,6) and seen&(1<<last)
                and not seen&1024 and 64<=lo[11]<1<<28 and not lo[11]%8 and
                (not hi[11] or (lo[11]<=hi[11]<1<<28 and not hi[11]%8)),'unclean expiration')
        return info
    require(n==2 and span<16000 and last==10 and seen&1024 and status==0xc03 and words[11]==0
            and lo[12]==0x7fff,'two completed records')
    master,slots=event_payload(words[16:],routed=True,counter_us=end)
    require(0<master<=words[62]-words[61]<=hi[12] and
            words[33]==hi[14]+(lo[14]<<32),'timing ownership')
    info['masterUS']=master
    for i in range(2):
        a,r,sync,z=(slots[k][i] for k in (2,3,7,4))
        require(0<a<r==sync and 160000<=r-a and r-a+170001<=z<=1<<22,'counter slot bounds')
        segment=dict(record=i+1,start=str(a),reference=str(r),sync=str(sync),stopCount=str(z),
                     referenceMinusStart=str(r-a))
        if not i:
            require(r-a>=quiet[2]//64,'event before internal source')
        else:
            require(a-slots[3][0]>=170001 and r-slots[2][0]+170001<=200*end+512,'counter chronology')
            info['spacingTicks']=r-slots[3][0]
            segment['referenceSpacing']=str(info['spacingTicks'])
        info['segments'].append(segment)
    return info


def verify(report,*,name=None,rid=None,version=None):
    words=report['words']
    require(type(words) is list and len(words) in (16,64),'timer word count')
    pairs(words[:16])
    if version is None:
        version=(words[0]&0xffff_ffff)-0x51600000+5
    expected=decode(words,name or report['card'],rid or report['registryID'],version)
    require(json.dumps(report,sort_keys=True)==json.dumps(expected,sort_keys=True),'timer receipt fields')
    return {k:v for k,v in expected.items() if k!='words'}



def published(report):
    info=verify(report)
    lo,hi=zip(*pairs(report['words'][:16]))
    expired=info['records']<2
    fields=dict(Ready=1,Phase=2 if expired else 3,Stage=9,Failure=0,
                SourceStarted=1,SourceStopped=1,Selected=1,Released=1,Before=2,Active=hi[2],
                After=hi[3],Mux=lo[3],Checks=4,Quiet=3,StartUS=lo[7],StopUS=hi[7],At=0,Observed=0,
                Flags=lo[12],Status=hi[10],State=hi[9],Records=info['records'],Raw=lo[11],
                Final=1,Reads=lo[13],Writes=hi[13],EventBytes=0 if expired else 64,
                Delta=info.get('spacingTicks',0),DMAFault=28 if expired else 0,
                DMAPhase=13 if expired else 0,DMAFlags=192 if expired else 0xeff,
                MasterUS=info['masterUS'],Retained=0)
    if lo[0]>=0x51600070:
        fields['RouteChecks']=(lo[15]>>16)&255
    if 'receiver' in info:
        fields['Receiver']={'FrequencyOut':36,'TestTone':51}[info['receiver']]
    return {'Tick'+k:v for k,v in fields.items()}


def same(a,b):
    return json.dumps(a,sort_keys=True,allow_nan=False)==json.dumps(b,sort_keys=True,allow_nan=False)


class RouteStop(NativePair):
    """The v115 host printed the two uninitialised UInt64 counters as signed Int."""
    def read(self,key):
        row=super().read(key)
        if key=='host-tick-a':
            probe=row['cards'][0]['probe']
            for field in ('TickRecords','TickRaw'):
                require(type(probe[field]) is int and probe[field]==-1,'missing signed sentinel')
                probe[field]=(1<<64)-1
        return row


def verify_route_stop(p,result,old,through):
    require(p.version==115 and through in ('live','tick-a'),'v115 stopped before arm')
    stopped=dict(Ready=0,State=0xffffffff,Writes=49,Selected=1,DMAFlags=192,
                 Records=(1<<64)-1,Observed=0,StartUS=0,MasterUS=0,EventBytes=0,At=0x20b1c,
                 SourceStarted=0,Raw=(1<<64)-1,Status=0xffffffff,Mux=0,Stage=3,Released=1,
                 Flags=0x7c1f,SourceStopped=0,Checks=2,StopUS=0,Phase=1,Reads=188,
                 DMAFault=28,DMAPhase=13,Delta=0,Failure=10,Before=2,Retained=0,Quiet=0,
                 Active=3,After=0x3c076,Final=1)
    path=p.path('A-tick')
    require(path.is_file() and not path.is_symlink() and not path.stat().st_size,'no receipt on fault')
    for k in ('A-tick-cache','B-tick','B-tick-cache','tick-b','host-tick-b','desk-tick',
              'A-recheck-both','B-recheck-both','both','host-both','live','host-live','preflight'):
        file=p.path(k)
        require(not file.exists() and not file.is_symlink(),'work after route stop')
    p.snapshot('tick-a',changed='A',aligned=True)
    fields={'Tick'+k:x for k,x in stopped.items()}
    require(same(p.last['A'],dict(old,**fields)),'different route stop')
    result['independentSnapshots']+=1
    result.update(stoppedAt='tick-a',armed=False,sourceStarted=False,eventDMA=False,
                  peerAttempted=False,routeStop=fields)
    return result


def verify_binding(root,version,through='live'):
    require(type(version) is int and version>=115 and through in ('tick-a','tick-b','live'),
            'counter protocol')
    p=(RouteStop if version==115 else NativePair)(version,Path(root))
    result=p.run()
    inspect_pair(p,result)
    initial=p.read('desk-tick-before')
    check(initial,'ScopeDesk',applicationVersion=version,installedHost=True,ready=True,transport='inProcess',
          tables=2,adjusted=0,reports=0,edgeWindows=0,frontResponses=[])
    require(set(initial)=={'applicationVersion','transport','installedHost','ready','tables','adjusted',
                           'reports','edgeWindows','frontResponses','screening','endpoints'} and
            same(initial['endpoints'],[dict(port=i+2,registryID=k,version=version) for i,k in enumerate(p.ids)]) and
            [r['card'] for r in initial['screening']]==list('AB'),'two fresh calibration screens')
    result.update(internalReference={},pinOutputTested=False,frequencyVerified=False)
    receipts=[]
    for name,rid in zip('AB',p.ids):
        phase='tick-'+name.lower()
        old=p.last[name].copy()
        require(not any(k.startswith(('Trim','Tick','Analog','Edge','Fast','Sense','Input','Joint','Ring',
                                      'Cross','Stream','Record','Depth')) for k in old),
                'counter predecessor')
        if version==115:
            return verify_route_stop(p,result,old,through)
        report=p.read(name+'-tick')
        info=verify(report,name=name,rid=rid,version=version)
        require(same(report,p.read(name+'-tick-cache')),'counter cache changed')
        p.snapshot(phase,changed=name,aligned=True)
        require(same(p.last[name],dict(old,**published(report))),'counter registry transition')
        if receipts and version>=202:
            require(info['receiver']==receipts[0]['receiver'],'receivers differ')
        receipts.append(report)
        result['internalReference'][name]=info
        result['independentSnapshots']+=1
        if through==phase:
            return result
    require(same(p.read('desk-tick'),dict(initial,tickChecks=receipts)),'ScopeDesk counter cache')
    return final_checks(p,result)


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('receipt',type=Path)
    ap.add_argument('--version',type=int,help='validate a session directory')
    ap.add_argument('--through',choices=('tick-a','tick-b','live'),default='live')
    args=ap.parse_args()
    try:
        if args.version is None and args.through!='live':
            ap.error('--through requires --version')
        result=verify(json.loads(args.receipt.read_bytes())) if args.version is None else \
            verify_binding(args.receipt,args.version,args.through)
        print(json.dumps(result,indent=2,sort_keys=True))
    except (OSError,ValueError,KeyError,TypeError) as e:
        sys.exit('Invalid counter receipt: '+str(e))
