"""Cross-check the binary evidence and reject internally rehashed forgeries."""
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import HEADER,FRAME,inspect
from tools.verify_stream_clock import compare, measure


def main():
    folder=Path(sys.argv[1])
    cli=Path(sys.argv[2]) if len(sys.argv)>2 else None
    base=folder/'valid/A.pxstream'
    slow=folder/'slow/A.pxstream'
    sample,slow_meta,slow_stats=inspect(slow,True)
    assert sample['probeVersion']==86 and sample['seconds']==300 and slow_meta['StreamDivisor']==12500
    assert slow_stats['nominalGroupPeriodUS']==10 and slow_stats['lastReceiveUS']>40000000
    assert slow_stats['lastEndUS']>40000000 and slow_stats['frames'] in (1111,7813)
    assert slow_stats['groups']==slow_stats['frames']*3840
    quick=folder/'quick/A.pxstream'
    fast,meta,stats=inspect(quick,True)
    assert fast['probeVersion']==137 and fast['seconds']==1 and meta['StreamDivisor']==500
    assert stats['nominalGroupPeriodUS']==0.4 and stats['frames']==652 and not stats['stoppedEarly']
    assert stats['groups']==2503680 and 1_000_000<stats['lastEndUS']<1_010_000
    data=base.read_bytes()
    r,fields,summary=inspect(base,True)
    second,additional,more=inspect(folder/'second/A.pxstream',True)
    assert additional['RingClosed']==additional['RingRound']==more['round']==2
    assert more['previousStop']==fields['StreamStable']==more['retainedAtArm']
    assert inspect(folder/'reset/A.pxstream',True)[2]['retainedAtArm']==0
    assert inspect(folder/'initial/A.pxstream',True)[2]['round']==1
    assert more['retainedSHA256']==summary['retainedSHA256']
    bridged,extra,info=inspect(folder/'depth/A.pxstream',True)
    assert extra['RingSource']==info['finiteSource']==3 and info['recordsAtArm']==2
    assert extra['StreamPrior']==1 and info['retainedSHA256']==summary['retainedSHA256']
    for source in (1,2,3):
        for number,leaf in enumerate(('from','next'),1):
            _,extra,info=inspect(folder/f'{leaf}-{source}/A.pxstream',True)
            assert extra['RingSource']==info['finiteSource']==source and info['recordsAtArm']==0
            assert extra['StreamPrior']==(1 if source==3 else source) and info['round']==number
    assert summary['groups']==272640 and summary['stoppedEarly'] and fields['RingLimit']==1042
    assert inspect(folder/'worker-ok/A.pxstream',True)[2]['retainedSHA256']==summary['retainedSHA256']
    try:
        inspect(base)
    except ValueError:
        pass
    else:
        raise AssertionError('fixture passed for direct capture')
    def command(method,*args,success=True):
        run=subprocess.run([cli,method,*args],stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=40)
        assert (run.returncode==0 if success else run.returncode==1),run.stderr[-120:]
        if success:
            assert json.loads(run.stdout)==r
    if cli:
        command('stream-info',base)
        export=folder/'cli.csv'
        command('stream-export',base,export)
        assert export.read_bytes()==(folder/'codes.csv').read_bytes()
        command('stream-export',base,export,success=False)
        command('stream-info',folder/'corrupt.pxstream',success=False)
    modified=folder/'modified.pxstream'
    timing=folder/'held-5/A.pxstream'
    clock,seen,details=inspect(timing,True)
    assert clock['seconds']==5 and details['round']==1 and seen['StreamClockSteps']==31
    assert seen['StreamClockRatio']==0x020001f4 and seen['StreamDivisor']==500
    for key,slot,bit in [('summary',10,16),('control',2,33),('control',12,57),
                         ('trace',11,4),('trace',11,57),('trace',12,31),
                         ('trace',12,63),('trace',13,25),('trace',13,57)]:
        header={**clock,key:list(clock[key])}
        header[key][slot]^=1<<bit
        encoded=json.dumps(header).encode()
        prefix=b'SD200R01'+struct.pack('<Q',len(encoded))+sha256(encoded).digest()+encoded
        modified.write_bytes(prefix.ljust(HEADER,bytes(1))+timing.read_bytes()[HEADER:])
        try:
            inspect(modified,True)
        except ValueError:
            pass
        else:
            raise AssertionError((key,slot,bit))
        if cli:
            command('stream-info',modified,success=False)
    for version,tag,done in ((86,0x300,2),(87,0,2),(87,0x300,1),(87,0x400,0),(87,0x10100,0)):
        header=dict(bridged,probeVersion=version,summary=list(bridged['summary']),trace=list(bridged['trace']))
        header['summary'][10]=tag
        header['trace'][15]=done
        encoded=json.dumps(header).encode()
        prefix=b'SD200R01'+struct.pack('<Q',len(encoded))+sha256(encoded).digest()+encoded
        payload=(folder/'depth/A.pxstream').read_bytes()[HEADER:]
        modified.write_bytes(prefix.ljust(HEADER,bytes(1))+payload)
        try:
            inspect(modified,True)
        except ValueError:
            pass
        else:
            raise AssertionError((version,tag,done))
        if cli:
            command('stream-info',modified,success=False)
    for sec, expected, other in [(3,1303,2),(18,7813,12)]:
        path=folder/f'rate750-{sec}/A.pxstream'
        mid,meta,info=inspect(path,True)
        n=info['frames']
        assert n==expected or (sec==18 and n==65)
        assert mid['probeVersion']==183 and mid['seconds']==sec and meta['StreamDivisor']==750
        assert info['nominalGroupPeriodUS']==0.6 and info['groups']==n*3840
        assert info['stoppedEarly']==(n<expected) and info['matches']==n-1
        assert n*2304<info['lastEndUS']<n*2304+10000
        fitted=measure(path,n,mid['sha256'],750)
        assert fitted['nominalGroupsPerSecond']==5_000_000/3 and abs(fitted['fit']['relativePPM'])<1e-6
        if cli:
            host_clock=json.loads(subprocess.check_output([cli,'stream-clock',path],timeout=90))
            compare(path,host_clock,n,mid['sha256'],750)
        body=path.read_bytes()[HEADER:]
        for version,seconds in [(182,sec),(183,other),(183,21-sec),(183,20),(183,0)]:
            altered=dict(mid,probeVersion=version,seconds=seconds)
            encoded=json.dumps(altered,sort_keys=True,separators=(',',':')).encode()
            prefix=b'SD200R01'+struct.pack('<Q',len(encoded))+sha256(encoded).digest()+encoded
            modified.write_bytes(prefix.ljust(HEADER,bytes(1))+body)
            try:
                inspect(modified,True)
            except ValueError:
                pass
            else:
                raise AssertionError((sec,version,seconds))
            if cli:
                command('stream-info',modified,success=False)
        print(f'600 ns profile, {n} windows, {n-1} seams, 5 rehashed changes rejected')
        del body
    # Valid, canonically rehashed files still need the exact rate and version.
    quick_payload=quick.read_bytes()[HEADER:]
    for version,sec in ((136,1),(137,2),(137,12),(137,4),(137,30)):
        header=dict(fast,probeVersion=version,seconds=sec)
        encoded=json.dumps(header,sort_keys=True,separators=(',',':')).encode()
        prefix=b'SD200R01'+struct.pack('<Q',len(encoded))+sha256(encoded).digest()+encoded
        modified.write_bytes(prefix.ljust(HEADER,bytes(1))+quick_payload)
        try:
            inspect(modified,True)
        except ValueError:
            pass
        else:
            raise AssertionError('wrong period or unsupported fast stream')
        if cli:
            command('stream-info',modified,success=False)
    # Rebuild the header digest after changing the profile, divider,
    # virtual deadline or version. The fixed telemetry must still match.
    for version,seconds in ((86,8),(86,40),(86,60),(86,120),(86,300),(85,4),(86,4)):
        header=dict(r,probeVersion=version,seconds=seconds)
        if seconds==4:
            header['seconds']=8
            header['summary']=list(header['summary'])
            header['summary'][3]=2500 | (1<<32)
            header['summary'][5]=(1<<28) | (64000000<<32)
            header['trace']=list(header['trace'])
            header['trace'][7]=2500 | (30720<<32)
            header['control']=list(header['control'])
            header['control'][12]=(header['control'][12]&0xffffffff) | (2500<<32)
        payload=json.dumps(header).encode()
        prefix=b'SD200R01'+struct.pack('<Q',len(payload))+sha256(payload).digest()+payload
        modified.write_bytes(prefix.ljust(HEADER,b'\0')+data[HEADER:])
        try:
            inspect(modified,True)
        except ValueError:
            pass
        else:
            raise AssertionError('accepted changed stream profile')
        if cli:
            command('stream-info',modified,success=False)
    for field,offset in [('summary',3),('summary',5),('summary',4),('summary',10),('control',14),('trace',5),('trace',11),
                         ('stats','lastEndUS')]+[('frame',n) for n in
                         (0,4,28,40,56,64,72,80,104,112,124,160,184,192,196,248,256,320,642,31308)]:
        header=json.loads(json.dumps(r))
        frames=bytearray(data[HEADER:])
        if field=='frame':
            frames[FRAME+offset]^=64 if offset==320 else 1
        else:
            header[field][offset]^=(1<<32 if field=='trace' and offset==5 else 1)
        header['sha256']=sha256(frames).hexdigest()
        payload=json.dumps(header).encode()
        prefix=b'SD200R01'+struct.pack('<Q',len(payload))+sha256(payload).digest()+payload
        modified.write_bytes(prefix.ljust(HEADER,b'\0')+frames)
        try:
            inspect(modified,True)
        except ValueError:
            pass
        else:
            raise AssertionError((field,offset))
        if cli:
            command('stream-info',modified,success=False)
    print('Independent ring verification: fixture flag, offsets, DMA proof, overlap and rehashed mutations rejected')


if __name__=='__main__':
    main()
