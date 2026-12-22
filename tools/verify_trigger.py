"""Offline check of PXI_Trig0 passive waits on the two dedicated boards."""
import contextlib
import io
import hashlib
from pathlib import Path
import json
import sys
import argparse

if __package__:
    from .prepare_pair import Pair
    from .verify_session import require,check
    from .verify_stream import pair
else:
    from prepare_pair import Pair
    from verify_session import require,check
    from verify_stream import pair


def verify_report(e,role,rid):
    s,v,t=(e[k] for k in ('path','control','trace'))
    require(all(len(k)==16 for k in (s,v,t)),role+' response length')
    for x in (*s,*v,*t):
        pair(x)
    a,b=pair(s[1])
    d,f=pair(s[2])
    selected,route=pair(s[3])
    g,h=pair(s[4])
    def status(x,y):
        return b==2 and d==y==0 and x in (0x3c076,0x3c077)
    require(a==f==g==0 and b in (0,2,0x4000) and d in (0,15) and (h in (b,0x4000) or status(h,pair(s[5])[0])) and
            pair(s[5])==(d,4) and pair(s[7])==(0x10108,0x6000f) and not any(s[12:]),
            role+' output disabled and route restored')
    require(status(selected,route) or (selected==0x10108 or b==selected and b in (0,2)) and (route==0x6000f or d==route==0),
            role+' route readback')
    points=[pair(k) for k in s[8:12]]
    us=[x for x,_ in points]
    raw=[y for _,y in points]
    for i,(x,y) in enumerate(points):
        require(x<30000 and 64<=y<16777216-4096 and
                (not i or x>=us[i-1]+1900 and y>raw[i-1]),role+' no trigger and forward progress')
    reads,writes=pair(v[2])
    polls,states=pair(v[7])
    idle,serial=pair(t[4])
    cfg,mask=pair(t[5])
    require(4<=polls<=131 and 3<=idle<=384 and serial>=4 and cfg>=4 and mask&3==2 and
            reads==116+polls+idle+serial+cfg<=1100 and writes==55+2*(polls+idle)<=1000 and
            us[3]<=v[3]<150000 and not v[4],role+' I/O counts')
    check(e,role,card=role,registryID=rid,verified=True,sharedTriggerVerified=False,
          busMasterRequested=False,readbackConfirmed=(selected,route)==pair(s[7]),
          positions=raw,observedUS=us,elapsedUS=v[3],registerReads=reads,registerWrites=writes,
          polls=polls,stablePosition=v[10])
    require(pair(s[0])==(7,1) and pair(v[0])==(0,10) and pair(v[1])==(0x7c7f,1) and
            (pair(v[5]),states,t[9],pair(t[10]))==(((1,5),32,1,(0x105,0)) if polls==4 else
                ((1,3),40,2,(0x103,(polls-3)*256+5))) and pair(v[6])==(5,1),
            role+' state history')
    require(raw[-1]<=v[8]==v[10]<16777216 and v[9]==v[11]==0 and
            pair(v[12])==(pair(s[6])[1],1250) and all(not x&256 for x in pair(s[6])) and
            v[13]==0xd3 and pair(v[14])==(65535,65535) and all(x&~0x40000==0x402 for x in pair(v[15])),
            role+' stopped without closing a record')
    require(pair(t[0])[0]==pair(t[0])[1] in (0,4) and pair(t[1])[0]==pair(t[2])[0] in (0,2)
            and pair(t[1])[1]==16 and pair(t[2])[1] in (0x13,0xd3)
            and pair(t[3])==(0x8e0,0x80000440) and pair(t[6])==(2048,16777216)
            and t[7]==1250 and t[8]==0xf004 and not any(t[11:]),role+' health and cleanup')
    return dict(ListenReady=1,ListenFailure=0,ListenStage=7,ListenFlags=0x7c7f,ListenReads=reads,
                ListenWrites=writes,ListenIdle=1,ListenStopped=65535,ListenPoints=4,ListenInput=selected,
                ListenRoute=route,ListenRestored=1)


def check_stop(p,result,name,rid,digest,fields):
    key=name+'-listen'
    e=p.read(key)
    require(hashlib.sha256(p.path(key).read_bytes()).hexdigest()==digest,'first stop evidence changed')
    check(e,name,verified=False,busMasterRequested=False,sharedTriggerVerified=False,
          card=name,registryID=rid,registerReads=fields['ListenReads'],registerWrites=fields['ListenWrites'])
    require(fields['ListenRestored']==1 and fields['ListenFailure'] and not fields['ListenReady'],
            'failure flags or command restore')
    old=p.last[name]
    require(not old.keys() & fields.keys(),'duplicate listen')
    current=p.snapshot('listen-'+name.lower(),changed=name,aligned=True)
    require(current==dict(old,**fields),'unexpected stop properties')
    require(p.read('preflight')['chassis']==p.read('host-listen-'+name.lower()),'changed after failure')
    for k in (['B-listen','listen-b','host-listen-b'] if name=='A' else [])+[
            'A-recheck-both','B-recheck-both','both','live']:
        require(not p.path(k).exists(),'unexpected action after stop '+k)
    result['cards'][name]=e
    result.update(stoppedAt=name,snapshots=result['snapshots']+1)
    return result


def verify_binding(root,version=71,through='live'):
    require(version in (71,72,73) and through in ('A','B','live'),'unsupported passive test')
    p=Pair(version,root)
    with contextlib.redirect_stdout(io.StringIO()):
        p.run()
    reports={}
    result=dict(probeVersion=version,referenceSource='PXI_Clk10',cards=reports,snapshots=15,
                triggerOutputRequested=False,sharedTriggerVerified=False,synchronized=False)
    for name,rid in zip('AB',p.ids):
        stage='listen-'+name.lower()
        event=p.read(name+'-listen')
        if version==71:
            require(name=='A' and through=='live' and pair(event['path'][1])==(0,2) and
                    pair(event['path'][2])==(0,0xffffffff) and event['control'][4]==0x20b1c,
                    'v71 stopped at preflight')
            return check_stop(p,result,name,rid,'c7b4dbf65ac65d95d1da21f5be6099c31d82431b971df098e566553e4f9359d2',
                              dict(ListenReady=0,ListenFailure=5,ListenStage=1,ListenFlags=0x4003,
                                   ListenReads=48,ListenWrites=0,ListenIdle=0xffffffff,ListenStopped=0,
                                   ListenPoints=0,ListenInput=0xffffffff,ListenRoute=0xffffffff,ListenRestored=1))
        if version==72:
            require(name=='A' and through=='live' and pair(event['path'][1])==(0,2) and
                    pair(event['path'][3])==(0x3c077,0) and pair(event['path'][4])==(0,0x3c076)
                    and event['control'][4]==0x20b1c,'v72 stopped before arm')
            return check_stop(p,result,name,rid,'e9c28fd93f9609d23c2fec5b10ea81efdd181330924878cd99ab21dc0ce32dd3',
                              dict(ListenReady=0,ListenFailure=10,ListenStage=3,ListenFlags=0x7c1f,
                                   ListenReads=189,ListenWrites=49,ListenIdle=1,ListenStopped=65535,
                                   ListenPoints=0,ListenInput=0x3c077,ListenRoute=0,ListenRestored=1))
        fields=verify_report(event,name,rid)
        old=p.last[name]
        require(not old.keys() & fields.keys(),name+' second attempt')
        current=p.snapshot(stage,changed=name,aligned=True)
        require(current==dict(old,**fields),name+' unexpected change')
        reports[name]=event
        result['snapshots']+=1
        if through==name:
            return result
    for name,rid in zip('AB',p.ids):
        check(p.read(name+'-recheck-both'),name,registryID=rid,card=name,configStatus='0x00000020',
              done=True,pciRestored=True,sequence=3,signature='0x4F68696F',verified=True)
        p.last[name]=dict(p.last[name],Recheck=3)
    for phase in ('both','live'):
        p.snapshot(phase,aligned=True)
        result['snapshots']+=1
    require(p.read('preflight')['chassis']==p.read('host-live'),'preflight mismatch')
    return result


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path,nargs='?',default=Path('build'))
    parser.add_argument('--version',type=int,choices=(71,72,73),default=73)
    parser.add_argument('--through',choices=('A','B','live'),default='live')
    args=parser.parse_args()
    try:
        print(json.dumps(verify_binding(args.root,version=args.version,through=args.through),indent=2))
    except (KeyError,TypeError,ValueError,RuntimeError,IndexError,OSError) as exc:
        sys.exit(f'Invalid receive wait: {exc}')
