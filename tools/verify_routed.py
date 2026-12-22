"""Verify coarse references, aligned fetch positions, and isolated event DMA."""
import argparse
import json
from pathlib import Path
import sys

if __package__:
    from .verify_native import NativePair
    from .verify_cross import geometry, verify_burst, verify_trial
    from .verify_session import check, check_events, require
else:
    from verify_native import NativePair
    from verify_cross import geometry, verify_burst, verify_trial
    from verify_session import check, check_events, require


def verify_events(burst,event,windows,barrier=False,full_rate=False):
    """Each card uses its own start and reference counters. Never subtract epochs."""
    name=burst['card']
    rid=burst['registryID']
    verify_burst(burst,name,rid,True,barrier,full_rate)
    divisor,stride=geometry(full_rate)
    check_events(event,name,name,rid,segments=2,coarse=True,deferred=True,completion_latch=True)
    check(event,name,statusAtCompletion=0xc03,zeroCreditChecks=4,changedWords=8,tagMask=0x9c)
    dma=event['dma']
    a,b=event['hostWindowUS']
    u,p=burst['times'],burst['path']
    require(p[8]<=a<=p[9] and u[11]<=b<=u[12] and u[12]-u[11]>=dma['busMasterWindowUS'],
            name+' event DMA bracket')
    require(len(windows)==2,name+' two routed slots')
    for i,(segment,window) in enumerate(zip(event['segments'],windows)):
        ticks=int(segment['referenceMinusStart'])
        require(160000<=ticks<=stride//64*divisor,name+' wrapped timestamp')
        group=ticks*8//divisor
        seek=(group-1024)//16*128
        skip=group-1024-seek//8
        raw=p[14+i]&0xffffffff
        end=int(segment['stopCount'])*64
        require(0<=seek and (full_rate or seek//128<=65535) and seek+16640<=end<=stride and raw<end
                and raw-64<=group*8 and 0<=skip<16,name+' slot coverage')
        check(window,name,record=i+1,firstGroup=group-1024,seekBytes=seek,groups=2048,
              referenceGroup=1024,discardBefore=skip,discardAfter=32-skip)
    i=3 if name=='A' else 1
    spacing=int(event['segments'][1]['referenceSpacing'])
    lower=max(0,u[i+5]-u[2]-1)*625//4
    upper=((u[7]-u[i]+1)*625+3)//4
    require(lower<=spacing<=upper,name+' interval outside host observations')
    fields=dict(Ready=1,Failure=0,Flags=13959,DMA=0xeff,Reads=dma['registerReads'],
                Writes=dma['registerWrites'],Prepared=3,Completed=3,Stopped=65535,Tags=0x9c,
                Changed=8,Evidence=dma['evidence'],Bytes=64,Status=0xc03,Zero=4,Retained=0)
    return {'CrossEvents'+k:v for k,v in fields.items()}


def verify_joint(report,ids,both=True,full_rate=False):
    """Rebuild both timing brackets before accepting the result or any data windows."""
    names='AB' if both else 'B'
    extra=verify_trial(report,ids,events=names,barrier=both,full_rate=full_rate)
    receiver=report['receiverEvents']
    extra['B'].update(verify_events(report['pair']['b'],receiver,report['receiverWindows'],both,full_rate))
    if both:
        sender=report['sourceEvents']
        extra['A'].update(verify_events(report['pair']['a'],sender,report['sourceWindows'],full_rate=full_rate))
        a,b=report['pair']['a'],report['pair']['b']
        require(a['times'][12]<b['times'][11] and a['path'][12]<=b['times'][14],
                'overlapping event readouts')
        ia,ib=(int(e['segments'][1]['referenceSpacing']) for e in (sender,receiver))
        require(abs(ia-ib)*8<geometry(full_rate)[0],'event intervals differ by at least a group')
        check(report['timing'],'timing',verified=True,intervalTicksA=ia,intervalTicksB=ib,
              intervalDifferenceBMinusA=ib-ia,withinOneGroup=True,fitsHostObservations=True,
              sampleSkewCalibrated=False,absoluteEpochShared=False,timebaseVerified=False,
              windowsA=report['sourceWindows'],windowsB=report['receiverWindows'])
    else:
        require(not {'sourceEvents','sourceWindows','timing'} & report.keys(),'unexpected sender transfer')
    return extra


def verify_binding(root,version=78,through='live'):
    depth=version in (85,87)
    require(version in (78,79,80,82,85,87) and (through in ('cross','live') or
            version==87 and through in ('a','stream','again-a','again') or version>=80 and through=='waves' or
            depth and through in ('depth-a1','depth-a2','depth-b1','depth-b2')),'unknown paired event protocol')
    p=NativePair(version,Path(root))
    result=p.run()
    report=p.read('pair-events')
    names='AB' if version>=79 else 'B'
    extra=verify_joint(report,p.ids,version>=79,full_rate=version>=82)
    result.update(trial=report,referenceSource='PXI_Clk10',sampleSkewCalibrated=False,
                  sharedTriggerVerified=True,waveformsTransferred=False,eventCards=list(names))
    for n in 'AB':
        require(not p.last[n].keys() & extra[n].keys(),n+' repeated trigger')
        p.last[n]=dict(p.last[n],**extra[n])
    p.snapshot('cross',aligned=True)
    result['independentSnapshots']+=1
    if through=='cross':
        return result
    if version>=80:
        if __package__:
            from .verify_shared import read_checks
        else:
            from verify_shared import read_checks
        read_checks(p,report,result)
        if through=='waves':
            return result
    if version==85 and through=='live':
        if __package__:
            from .verify_depth import verify_unpublished_v85
        else:
            from verify_depth import verify_unpublished_v85
        return verify_unpublished_v85(p,result)
    if depth:
        if __package__:
            from .verify_depth import verify_slots
        else:
            from verify_depth import verify_slots
        verify_slots(p,result,through)
        if version==87 and not through.startswith('depth-'):
            if __package__:
                from .verify_ring import finish_stream
            else:
                from verify_ring import finish_stream
            return finish_stream(p,result,p.read('host-depth-b2'),through,source=3)
        if through!='live':
            return result
    for name,rid in zip('AB',p.ids):
        check(p.read(name+'-recheck-both'),name,registryID=rid,card=name,configStatus='0x00000020',
              done=True,pciRestored=True,sequence=3,signature='0x4F68696F',verified=True)
        p.last[name]=dict(p.last[name],Recheck=3)
    for stage in ('both','live'):
        p.snapshot(stage,aligned=True)
        result['independentSnapshots']+=1
    require(p.read('preflight')['chassis']==p.read('host-live'),'preflight changed')
    return result


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path,nargs='?',default=Path('build'))
    parser.add_argument('--version',type=int,default=78)
    parser.add_argument('--through',choices=('cross','waves','depth-a1','depth-a2','depth-b1','depth-b2','a','stream','again-a','again','live'),default='live')
    options=parser.parse_args()
    try:
        print(json.dumps(verify_binding(options.root,options.version,options.through),indent=2))
    except (KeyError,ValueError,TypeError,RuntimeError,IndexError,OSError) as exc:
        sys.exit(f'Invalid cross event report: {exc}')

