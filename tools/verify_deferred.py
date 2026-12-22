"""Validate after-stop DMA from native preparation up to a named checkpoint."""
import argparse
from hashlib import sha256
from pathlib import Path
import json
import sys

if __package__:
    from .verify_native import NativePair
    from .verify_session import require,check,check_record,check_timed,check_wave,window_position
    from .rearm import controller,published
else:
    from verify_native import NativePair
    from verify_session import require,check,check_record,check_timed,check_wave,window_position
    from rearm import controller,published

PHASES=['deferred-a','deferred-b','wave-a1','wave-a2','wave-b1','wave-b2','live']


def verify_binding(root,version=75,through='live'):
    require(version in (75,76,77) and through in PHASES,'unsupported deferred capture')
    p=NativePair(version,root)
    result=p.run()
    cards={}
    result.update(cards=cards,referenceSource='PXI_Clk10',synchronized=False,
                  timebaseVerified=False,calibrated=False)

    def compare(stage,name,delta):
        additions={k.removeprefix('Again'):v for k,v in delta.items()}
        old=p.last[name]
        require(not old.keys() & additions.keys(),stage+' duplicate action')
        new=p.snapshot(stage,changed=name,aligned=True)
        require(new==dict(old,**additions),stage+' unexpected properties')
        result['independentSnapshots']+=1

    for name,rid in zip('AB',p.ids):
        phase='deferred-'+name.lower()
        timed=p.read(name+'-deferred')
        if version in (75,76):
            # The control flow completed without consuming any event credit.
            # Preserve each original timing observation and the zero payload.
            digest=sha256(p.path(name+'-deferred').read_bytes()).hexdigest()
            original={75:'c552c98f295ce62fd688c1bc66a0fcd6eb3d3e41dfc47fc25a2212d27e14ec2c',
                      76:'c44be250e305a93b910c5054a0f060d2355326e1491e4911722f0d48310e0c77'}
            require(name=='A' and digest==original[version],f'v{version} first report mismatch')
            check(timed,phase,card=name,registryID=rid,verified=False,registerReads=5940 if version==75 else 5968,registerWrites=129)
            check_record(timed['record'],phase,name,rid,points=2048,segments=2,stride=262144,resets=2,normal=True)
            check(timed['record'],phase,states=[1,3,10,1],recordCounts=[2,2],status='0x00000C03')
            event=timed['events']
            check(event,phase,deferred=True,verified=False,observedBytes=0,transferVerified=False,
                  changedWords=0,flags=12935,preArmCount=16,preArmCredit=0,credits=[0,88,88,88],
                  events=[],segments=[],route=[0,8192,8192,0],memoryState=[211,211])
            check(event['dma'],phase,engine=2,stage='transfer',error='transfer',transferredBytes=0,
                  faultOffset='0x00026810',faultValue='0x00000058',linkFetched=True,busMasterDisabled=True,
                  buffersIntact=True,buffersRetained=False,prepared=3,completed=3,pciRestored=True,
                  engineStopped=True,addressModeRestored=True,linkCleared=True,afterStopMask=65535)
            delta=controller(timed)
            delta.update(AgainEventsFailure=29,AgainEventsFlags=12935,AgainEventsReady=0,
                         AgainEventsDeferred=1)
            if version==76:
                check(event,phase,zeroCreditChecks=4)
                delta.update(AgainEventsZeroCreditChecks=4)
            compare(phase,name,delta)
            require(through in ('deferred-a','live') and not p.path('B-deferred').exists()
                    and not any(p.path(n+'-wave'+s).exists() for n in 'AB' for s in '12'),
                    'unexpected continuation after failed event transfer')
            if through=='live':
                require(p.read('preflight')['chassis']==p.read('host-'+phase),'preflight changed')
            cards[name]=dict(record=timed['record'],recordEvents=event)
            result.update(stoppedAt=phase,verified=False,reason='noEventCreditUsed',
                          firstReportSHA256=digest,cleanupVerified=True)
            return result
        check_timed(timed,phase,name,rid,version=version)
        event=timed['events']
        check(event,phase,deferred=True,preArmCredit=0)
        check(timed['record'],phase,byteCounts=[0,0],status='0x00000C03')
        delta=controller(timed)
        delta['AgainEventsDeferred']=1
        delta['AgainEventsZeroCreditChecks']=4
        delta['AgainEventsCompletionStatus']=event['statusAtCompletion']
        compare(phase,name,delta)
        cards[name]=dict(record=timed['record'],recordEvents=event)
        if through==phase:
            return result
    for name,rid in zip('AB',p.ids):
        for i in (1,2):
            key='wave' if i==1 else 'secondWave'
            phase='wave-'+name.lower()+str(i)
            sample=p.read(name+'-wave'+str(i))
            pos=window_position(cards[name]['recordEvents']['segments'][i-1],1)
            require(pos['seekBytes']==1920 and pos['groups']==2048,'unexpected fetch range')
            raw=check_wave(sample,phase,name,rid,size=16640,record=i,stride=262144,
                           normal=True,seek=1920,seek_pair=True)
            compare(phase,name,published('Wave' if i==1 else 'SecondWave',sample))
            cards[name][key]=dict(sample,rawWords16=[],sha256=sha256(raw).hexdigest())
            if through==phase:
                return result
    # Read-only export of the same records must preserve each input byte.
    dp=Path(root)/f'v{version}-finite'
    manifest=json.loads((dp/f'v{version}-session.json').read_bytes())
    check(manifest,'finite',probeVersion=version,mode='finite',round=1,
          source='driverCache',referenceSource='PXI_Clk10',synchronized=False,
          calibrated=False,timebaseVerified=False)
    require(not (dp/'INCOMPLETE.txt').exists(),'rejected export')
    for n,rid in zip('AB',p.ids):
        card=manifest['cards'][n]
        for key in ('record','recordEvents'):
            require(card[key]==cards[n][key],n+' cached report mismatch')
        for key in ('wave','secondWave'):
            w=card[key]
            require(w['sha256']==cards[n][key]['sha256'] and w['rawWords16']==[],n+' cached sample mismatch')
            suffix='wave' if key=='wave' else 'wave2'
            raw=(dp/f'v{version}-{n}-{suffix}.raw').read_bytes()
            require(len(raw)==16640 and sha256(raw).hexdigest()==w['sha256'],n+' exported bytes')
        check(p.read(n+'-recheck-both'),n,registryID=rid,card=n,configStatus='0x00000020',
              done=True,pciRestored=True,sequence=3,signature='0x4F68696F',verified=True)
        p.last[n]=dict(p.last[n],Recheck=3)
    for stage in ('both','live'):
        p.snapshot(stage,aligned=True)
        result['independentSnapshots']+=1
    require(p.read('preflight')['chassis']==p.read('host-live'),'preflight mismatch')
    return result


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path,nargs='?',default=Path('build'))
    parser.add_argument('--version',type=int,default=75)
    parser.add_argument('--through',choices=PHASES,default='live')
    args=parser.parse_args()
    try:
        print(json.dumps(verify_binding(args.root,args.version,args.through),indent=2))
    except (KeyError,TypeError,ValueError,RuntimeError,IndexError,OSError) as exc:
        sys.exit(f'Invalid deferred capture: {exc}')

