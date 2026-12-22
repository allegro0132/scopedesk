"""Replay a complete dual-card finite acquisition with shared PXI reference."""
from hashlib import sha256
import json
from pathlib import Path
import struct

if __package__:
    from .verify_session import check, check_wave, require
    from .rearm import published
else:
    from verify_session import check, check_wave, require
    from rearm import published


def read_manifest(directory,version,ids,trial,source='directDMA'):
    directory=Path(directory)
    m=json.loads((directory/f'v{version}-session.json').read_bytes())
    require(not (directory/'INCOMPLETE.txt').exists(),'unfinished shared reference capture')
    def raw(name,suffix):
        return (directory/f'v{version}-{name}-{suffix}.raw').read_bytes()
    return validate_manifest(m,version,ids,trial,raw,source)


def validate_manifest(m,version,ids,trial,raw,source='directDMA'):
    check(m,'shared pair',probeVersion=version,mode='finite',round=1,source=source,
          referenceSource='PXI_Clk10',synchronized=False,timebaseVerified=False,
          calibrated=False,sharedReference=trial)
    require(set(m['cards'])=={'A','B'},'paired card count')
    result={}
    for side,name,rid in zip(('source','receiver'),'AB',ids):
        board=m['cards'][name]
        require(set(board)=={'registryID','wave','secondWave'} and board['registryID']==rid,
                name+' record identity or extra data')
        for index,key in enumerate(('wave','secondWave')):
            slot=name+str(index+1)
            window=trial[side+'Windows'][index]
            suffix='wave2' if index else 'wave'
            data=raw(name,suffix)
            require(len(data)==16640,slot+' raw length')
            wave=board[key]
            check(wave,slot,sha256=sha256(data).hexdigest(),rawWords16=[])
            words=list(struct.unpack('<8320H',data))
            recovered=check_wave(dict(wave,rawWords16=words),slot,name,rid,
                                 record=index+1,stride=268435456 if version>=82 else 16777216,size=16640,
                                 seek=window['seekBytes'],normal=True,seek_pair=True,routed=True)
            require(recovered==data,slot+' altered samples')
            lower=window['discardBefore']*8
            last=lower+2048*8
            require(len(data)-last==window['discardAfter']*8 and
                    window['firstGroup']*8==window['seekBytes']+lower,slot+' invalid cut')
            values=struct.unpack('<8192h',data[lower:last])
            codes=[v>>6 for v in values]
            result[slot]=dict(sha256=wave['sha256'],startGroup=window['firstGroup'],
                              referenceGroup=window['referenceGroup'],seek=window['seekBytes'],
                              words=len(codes),low=min(codes),high=max(codes),
                              croppedSHA256=sha256(data[lower:last]).hexdigest())
    return m,result


def read_checks(p,trial,result):
    root=p.logs.parent/f'v{p.version}-finite'
    m,windows=read_manifest(root,p.version,p.ids,trial)

    def read(label):
        return json.loads((root/'checks'/(label+'.json')).read_bytes())

    before=p.read('host-cross')
    require(read('before')==read('pair')==before and read('pair-events')==trial,
            'shared reference snapshots or cached timestamps differ')
    require(not (root/'checks'/'pair-trigger.json').exists(),'a second arming is forbidden')
    for n in 'AB':
        for i,key in enumerate(('wave','secondWave')):
            slot=n+str(i+1)
            new=published('SecondWave' if i else 'Wave',m['cards'][n][key])
            fields={'Cross'+k.removeprefix('Again'):v for k,v in new.items()}
            require(not fields.keys() & p.last[n].keys(),slot+' duplicate DMA')
            p.last[n]=dict(p.last[n],**fields)
            updated=read('wave-'+slot)
            expected=dict(before,cards=[dict(c,probe=p.last[role]) for c,role in zip(before['cards'],'AB')])
            require(updated==expected,slot+' unexpected drift or change to peer')
    p.snapshot('waves',aligned=True)
    require(updated==p.read('host-waves'),'last state changed')
    result['independentSnapshots']+=1
    result['hostSnapshots']+=6
    result.update(sharedWindows=windows,waveformsTransferred=True,dmaBytes=66560,adcWords=32768,
                  simultaneousSamplingCalibrated=False,calibrated=False,timebaseVerified=False)

