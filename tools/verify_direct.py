"""Offline proof for a direct finite series followed by streaming on the same binding.

Every file comes from the Swift host, inventory or literal driver properties.
This module has no command execution path. Pair is always in replay mode.
"""
import argparse
import contextlib
import hashlib
import io
import json
from pathlib import Path
import sys

if __package__:
    from .prepare_pair import Pair
    from .rearm import controller, published
    from .verify_session import check, check_timed, require, window_position
    from .verify_stream import properties, reconstruct
    from .wave_codes import decode
else:
    from prepare_pair import Pair
    from rearm import controller, published
    from verify_session import check, check_timed, require, window_position
    from verify_stream import properties, reconstruct
    from wave_codes import decode


def load(p):
    return json.loads(p.read_bytes())


def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def verify_binding(root, version=70, stop='live'):
    require(version==70 and stop in ('first','second','stream','live'), 'unknown workflow')
    root=Path(root)
    session=f'v{version}-session.json'
    pair=Pair(version,root)
    with contextlib.redirect_stdout(io.StringIO()):
        pair.run()
    probes=pair.last.copy()
    ids=dict(zip('AB',pair.ids))
    counters=dict(A=0,B=0)
    last_end=0
    bundles=[]
    n=15  # before + 4 stages per card + 3 DMA checks per card
    local=0
    def host(snapshot, label):
        check(snapshot,label,identityOK=True,capabilitiesOK=True,adcAlignmentOK=True,errors=[])
        require(len(snapshot['cards'])==2,label+' board count')
        for slot,name in enumerate('AB'):
            check(snapshot['cards'][slot],label,registryID=int(ids[name],16),port=slot+2,probe=probes[name])

    def compare(phase):
        nonlocal n
        raw=pair.read(phase)
        host(pair.read('host-'+phase),phase)
        check(raw,phase,enumeration_ok=True,identity_ok=True,capabilities_ok=True,routing_ok=True,
              adc_alignment_ok=True,errors=[])
        require(len(raw['cards'])==2,phase+' endpoint count')
        for i,card in enumerate(pair.read('stamp-b')['cards']):
            name='AB'[i]
            require(raw['cards'][i]==dict(card,probe=probes[name]),phase+' changed '+name)
        n+=1
    def snapshot(dp,key,name=None,delta=None):
        nonlocal local
        if name:
            require(not probes[name].keys() & delta.keys(),key+' repeated')
            probes[name]=dict(probes[name],**delta)
        host(load(dp/'checks'/(key+'.json')),key)
        local+=1
    def start(phase,kind,round_number):
        dp=root/f'v{version}-{phase}'
        report=load(dp/session)
        check(report,phase,probeVersion=version,mode=kind,round=round_number,source='directDMA',
              referenceSource='PXI_Clk10',synchronized=False,calibrated=False,timebaseVerified=False)
        require(set(report['cards'])=={'A','B'},phase+' incomplete pair')
        require(not (dp/'INCOMPLETE.txt').exists() and not (dp/'checks/stopped.json').exists(),
                phase+' evidence of failure')
        for role in 'AB':
            check(report['cards'][role],phase,registryID=ids[role])
            check(probes[role],phase,StartControl=0x10df,StartClock=0x80000440,StartPLL=8,
                  AlignADC=0x8e0,PatternMatched=1,PCICommand=0,Recheck=2)
        snapshot(dp,'before')
        bundle=dict(phase=phase,manifestSHA256=digest(dp/session),cards={})
        bundles.append(bundle)
        return dp,report['cards'],bundle['cards']
    def result():
        return dict(probeVersion=version,snapshots=n,hostActionSnapshots=local,
                    referenceSource='PXI_Clk10',synchronized=False,calibrated=False,timebaseVerified=False,
                    bindings=ids,runs=bundles)

    for index,key in enumerate(('first','second'),1):
        dp,cards,items=start(key,'finite',index)
        def fields(values):
            return values if index==2 else {k.removeprefix('Again'):v for k,v in values.items()}
        for name in 'AB':
            card=cards[name]
            require(set(card)=={'registryID','record','recordEvents','wave','secondWave'},key+' finite fields')
            timed=load(dp/'checks'/f'timed-{name}.json')
            check_timed(timed,key,name,ids[name],version=version,previous_reference=counters[name])
            events=timed['events']
            check(card,key,record=timed['record'],recordEvents=events)
            a,b=events['hostWindowUS']
            require(a>last_end and b>=a,key+' overlap/clock reset')
            last_end=b
            require(int(events['segments'][0]['start'])>counters[name],name+' stale events')
            counters[name]=int(events['segments'][-1]['reference'])
            items[name]=dict(initial=timed['record']['counterBaseline'],references=[
                e['reference'] for e in events['segments']],windows=[])
            snapshot(dp,'record-'+name,name,fields(controller(timed)))
        for name in 'AB':
            card=cards[name]
            for slot,label in enumerate(('wave','secondWave'),1):
                sample=card[label]
                check(sample,key,rawWords16=[])
                values=decode(dp,version,name,slot)
                event=card['recordEvents']['segments'][slot-1]
                plan=window_position(event,1)
                require(len(values)==8320 and plan['groups']==2048 and len(set(values))>1,key+' raw data')
                items[name]['windows'].append(dict(sha256=sample['sha256'],firstGroup=plan['firstGroup'],
                                                   masterUS=sample['dma']['busMasterWindowUS']))
                snapshot(dp,f'wave-{name}{slot}',name,fields(published('Wave' if slot==1 else 'SecondWave',sample)))
        compare(key)
        if stop==key:
            return result()


    dp,cards,items=start('stream','continuous',1)
    for name in 'AB':
        require(set(cards[name])=={'registryID','streamBlocks'},name+' continuous fields')
        report=cards[name]['streamBlocks']
        check(report,name,registryID=ids[name],priorFiniteRounds=2)
        data,tail=reconstruct(dp,version,name,report)
        require(len(data)==8110080 and len(tail)==256,name+' stream length')
        snapshot(dp,'stream-'+name,name,properties(report))
        items[name]=dict(initial=report['trace'][14:16],sha256=report['sha256'],
                         tailSHA256=report['tailSHA256'],windows=report['completed'],matched=report['matched'],
                         masterMaxUS=max(b['wave']['dma']['busMasterWindowUS'] for b in report['windows']),
                         bytes=len(data),elapsedUS=report['elapsedUS'])
    compare('stream')
    if stop=='stream':
        return result()
    for name in 'AB':
        check(pair.read(f'{name}-recheck-both'),name,registryID=ids[name],card=name,
              configStatus='0x00000020',done=True,pciRestored=True,sequence=3,
              signature='0x4F68696F',verified=True)
        probes[name]=dict(probes[name],Recheck=3)
    compare('both')
    compare('live')
    require(pair.read('preflight')['chassis']==pair.read('host-live'),'final host snapshot')
    return result()


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('root',type=Path,nargs='?',default=Path('build'))
    cli.add_argument('--version',type=int,default=70)
    cli.add_argument('--through',choices=['first','second','stream','live'],default='live')
    options=cli.parse_args()
    try:
        print(json.dumps(verify_binding(options.root,options.version,options.through),indent=2))
    except (KeyError,TypeError,ValueError,IndexError,OSError,RuntimeError) as exc:
        sys.exit(f'Invalid direct capture: {exc}')
