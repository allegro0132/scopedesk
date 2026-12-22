"""Check each edge DAC pair and two-channel front end against the C++ trace."""
from copy import deepcopy
from functools import lru_cache
from pathlib import Path
from struct import unpack_from
import sys
import json
from tempfile import TemporaryDirectory

from verify_stream_wait import (FRAME, HEADER, inspect, inspect_no_start, front_fields,
                                pairs, check_stream_order, wait_names, seal, encode, reject)
from tools.verify_analog import SWEEP_ITEMS, pack_preset
from tools.verify_ring import match_front, wait_selector
from tools.verify_manual import centers
from tools.verify_sense import settings
from tools.verify_stream_levels import read_start, evidence, read as estimates, same


def preset(a,b,version):
    return pack_preset(*SWEEP_ITEMS[a],version) if a==b else 0xd000+30*a+b


def marker(field,key):
    return (0x5160b600 if field==1000 else (0x5a000000 | (field<<9))) | key


def fine_tag(field,point):
    side,step,w=point
    return 0x60000000|(field<<12)|(w<<10)|((100+step)<<2)|side


def audit(binary,root,grid=False,seconds=40):
    assert __debug__
    total=fractional=quiet=active=codes=denied=0
    keys=[*range(1,33),*(k for k in range(264,496) if ((k-256)//8)%10)]
    assert len(keys)==248
    with binary.open('rb') as src,TemporaryDirectory(dir=root) as work:
        meta=unpack_from('<16Q',src.read(128))
        version=meta[0]-0x51600000+5
        assert version>=208 and (seconds==40 or version>=210)
        flag=1<<28 if seconds==20 else 0
        table=src.read(28672)
        bad=Path(work)/'bad'

        @lru_cache(maxsize=None)
        def threshold(mv,band,key):
            # Calculate from the selected input in an equal-range plan.
            # Recompute the other input's offset and capacitor independently.
            plan=settings(table,mv,key,band,version=version,receive=True)[0]
            return plan['lowDAC'],plan['highDAC']

        def signed_grid():
            nonlocal total,fractional,denied
            observed=set()
            for side in range(4):
                for step in range(-100,101):
                    base=None
                    for w,pct in enumerate((0,1,5,10)):
                        point=(side,step,w)
                        unit=inputs[side&1][0]*5//2
                        if abs(step+(-4 if side<2 else 4)*pct)>110:
                            invalid=fine_tag(field,point)^flag
                            denied+=reject(lambda:wait_selector(invalid,field,inputs,version))
                            fractional+=1
                            continue
                        key,tag,low,high=unpack_from('<IIHH',src.read(12))
                        assert tag not in observed
                        observed.add(tag)
                        assert tag^flag==(marker(field,key) if key<=495 else fine_tag(field,point))
                        k,i,rising,uv,percent=wait_selector(tag,field,inputs,version)
                        assert (k,i,rising,uv,percent)==(key,side&1,side<2,unit*step,pct)
                        plan=settings(table,x[0],key,x[1],version=version,receive=True)[0]
                        assert (plan['lowDAC'],plan['highDAC'])==(low,high)
                        assert plan['levelMV']*1000==uv and plan['input']==i and plan['rising']==rising
                        assert plan['offsetDAC']==offsets
                        fixed=high if rising else low
                        if w==0:
                            base=fixed
                        assert fixed==base
                        total+=1
            assert len(observed)==3056

        def recording(a,b,n,key=None,point=None):
            nonlocal quiet,active,codes,denied
            prefix='level' if grid else 'range'
            folder=root/f'{prefix}-{a}-{b}-{n}'
            path=folder/('A.pxstream' if n else 'A-no-start.json')
            expected={path}
            if grid and version>=211 and (n or a==b):
                expected.update([folder/'A-front.json',folder/'start.json'])
                observed_start=read_start(path,fixture=True)
                assert same(json.loads((folder/'start.json').read_bytes()),observed_start)
                assert observed_start['expired']==(n==0) and ('frameSHA256' in observed_start)==bool(n)
                comparator=observed_start['comparator']
                assert comparator['rising']==(observed_start['activeMV']>observed_start['rearmMV'])
                assert comparator['requestedMV']*1000==observed_start['levelUV']
                if n and seconds==20:
                    expected.add(folder/'levels.json')
                    levels=estimates(path,fixture=True)
                    assert same(json.loads((folder/'levels.json').read_bytes()),levels)
                    assert levels[0]['start']==observed_start
                    assert [lane['input'] for lane in levels[0]['lanes']]==[0,1,0,1]
                elif n:
                    info=evidence(path,fixture=True)[0]
                    assert info['start']==observed_start and info['streamInputLayout']=='unknown' and 'scales' not in info
                    denied+=reject(lambda:estimates(path,fixture=True))
                else:
                    denied+=reject(lambda:estimates(path,fixture=True))
            assert set(folder.iterdir())==expected
            if n:
                active+=1
                report,regs,details=inspect(path,fixture=True)
                assert details['groups']==n*3840 and details['stoppedEarly']==(n==3)
                with path.open('rb') as f:
                    f.seek(HEADER)
                    for _ in range(n):
                        frame=f.read(FRAME)
                        assert len(frame)==FRAME and frame[:-16]==src.read(FRAME-16)
                    assert not f.read(1)
                codes+=n*3840*4
            else:
                quiet+=1
                report,regs,details=inspect_no_start(path,fixture=True,table=table)
                assert details['noStart'] and not details['waveformDMA'] and not regs['RingAck']
            check_stream_order({},regs,seconds,passive=True)
            assert report['seconds']==seconds
            denied+=reject(lambda:check_stream_order({},regs,60-seconds,passive=True))
            final=pairs(report['summary'])[13][1]
            cfg=front_fields(report,final,table=table)
            start=cfg['start']
            if grid:
                side,step,w=point
                channel=side&1
                rise=side<2
                tag=start['tag']
                key=wait_selector(tag,field,inputs,version)[0]
                expected=marker(field,key) if key<=495 else fine_tag(field,point)
                assert start['hysteresisPercent']==(None,1,5,10)[w]
            else:
                slot=key-1
                channel=slot&1
                rise=slot&2==0
                step=-40 if slot&4 else 40
                expected=marker(field,key)
            span,band=inputs[channel]
            assert start['source']=='analogInputEdge' and start['tag']==(expected^flag)
            assert start['channel']==channel and start['rising']==rise
            assert start['rangeMV']==span and start['bandwidthMHz']==band
            assert start['thresholdDAC']==list(threshold(span,band,key)) and start['centerDAC']==offsets
            assert start['levelMV']*1000==span*step*5//2
            if version>=209:
                assert start['levelUV']==span*step*5//2
            assert start['expired']==(n==0) and not start['voltageVerified'] and not start['settlingGroups']
            assert cfg['capacitors']==caps and report['probeVersion']==version
            row=dict(ProbeVersion=version)
            if a==b:
                row.update(AnalogRangeMV=span,AnalogBandwidthMHz=band)
            else:
                row.update(AnalogSweep=field)
                for i,(mv,bw) in enumerate(inputs):
                    row[f'AnalogRange{i}MV']=mv
                    row[f'AnalogBandwidth{i}MHz']=bw
            match_front(cfg,row)
            other=f'AnalogBandwidth{1-channel}MHz' if a!=b else 'AnalogBandwidthMHz'
            changed=dict(row,**{other:175 if row[other]==20 else 20})
            denied+=reject(lambda:match_front(cfg,changed))

            block=src.read(424+18*8)
            assert unpack_from('<2QI',block)==(meta[0],456,2 if n else 4)
            assert [list(unpack_from('<16Q',block,o)) for o in (32,160,288)]==[
                report[k] for k in ('summary','control','trace')]
            head=unpack_from('<18Q',block,424)
            names=('Key Offset0 Offset1 Cap0 Cap1 Commands Writes AtArm ReadyPolls WaitUS SetupUS '
                   'ReleaseUS IdleChecks Returned Phase Failure Ready').split()
            assert head[:17]==tuple(regs['RingFront'+k] for k in names)
            assert head[:6]==(field,*offsets,*caps,commands+9) and head[9]==delay+2000
            proof=wait_names(report['front']['fields'])
            assert head[17]+11==len(proof)
            assert unpack_from('<%dQ'%len(proof),src.read(8*len(proof)))==tuple(
                regs['RingFrontEdge'+k] for k in proof)

            # Mutate the unused input without changing the trigger channel.
            # Alter both copies of the tag to defeat a simple equality check.
            if n==1042:
                return
            original=path.read_bytes()[HEADER:] if n else b''
            def deny(tag=None,selector=None,v=version,length=seconds):
                nonlocal denied
                x=deepcopy(report)
                f=x['front']['fields']
                if tag is not None:
                    tag^=flag
                    f['RingFrontEdgeTag']=tag
                    x['trace'][11]=(x['trace'][11]&~0xffffffff)|tag
                if selector is not None:
                    f['RingFrontKey']=selector
                x['probeVersion']=v
                x['seconds']=length
                bad.write_bytes(seal(x,original) if n else encode(x))
                def read():
                    if n:
                        z=inspect(bad,fixture=True)[0]
                        return front_fields(z,pairs(z['summary'])[13][1],table=table)
                    return inspect_no_start(bad,True,table=table)
                denied+=reject(read)
            alt=preset((a+10)%30,b,version) if channel else preset(a,(b+10)%30,version)
            deny(expected^(1<<28))
            deny(length=60-seconds)
            if seconds==20:
                deny(v=209)
            if grid:
                deny(selector=alt)
                deny(fine_tag(alt,point))
                deny(fine_tag(field,(side,101,w)))
                deny(fine_tag(field,(side,-100 if rise else 100,3)))
                deny(fine_tag(field,(side,40,0)))  # existing code, no second encoding
                deny(fine_tag(field,(side,step,w^1)))
                deny(fine_tag(field,(side,step+1,w)))
                deny(tag|(1<<32))
                deny(v=206)
                if key>495:
                    deny(v=208)
            else:
                deny(marker(alt,key))
                deny(selector=alt)
                deny(marker(field,0))
                deny(marker(field,256))
                deny(marker(field,496))
                deny(marker(field,key)^(1<<25))
                deny(selector=field|1<<24)
                if field==1000:
                    deny(0x5a000000|(field<<9)|key)
                else:
                    deny(0x5160b600|key)
                    deny(v=207)
                if a==b:
                    alias=0xd000+31*a
                    deny(marker(alias,key),alias)
                if span%200:
                    deny(marker(field,264+slot))

        for a,x in enumerate(SWEEP_ITEMS):
            for b,y in enumerate(SWEEP_ITEMS):
                field=preset(a,b,version)
                inputs=(x,y)
                offsets,caps,commands,delay=centers(table,*x,other=y)
                if grid:
                    if a==b:
                        signed_grid()
                    case=((a+2*b)%4,0 if a==b else (27*a+13*b)%135-67,(a+b)%4)
                    recording(a,b,0,point=case)
                    if a==b or (a+11)%30==b:
                        case=(2*(a%2)+(a!=b),1 if a%3 else -1,(a+b//2)%4)
                        recording(a,b,1042 if (a,b)==(0,11) else 3,point=case)
                else:
                    for key in keys:
                        slot=key-1 if key<=32 else key-256
                        span,band=inputs[slot&1]
                        steps=20+slot//8*(10 if key<=32 else 1)
                        if span*steps%200:
                            fractional+=1
                            continue
                        values=unpack_from('<I6H',src.read(16))
                        assert values==(marker(field,key)^flag,*threshold(span,band,key),*offsets,*caps)
                        total+=1
                    recording(a,b,0,1+((3*a+b)&7))
                    if a==b or (a+11)%30==b:
                        recording(a,b,1042 if (a,b)==(0,11) else 3,1+(a%4)*2+(a!=b))
        assert not src.read(1)
    assert (quiet,active,codes)==(900,60,18723840)
    assert (total,fractional)==((91680,4800) if grid else (185040,38160))
    print(f'Input waits: {total} DAC pairs, {fractional} excluded requests, {quiet} quiet, '
          f'{active} streams, {codes} ADC codes, {denied} rejections')


if __name__=='__main__':
    args=sys.argv[3:]
    assert args in ([],['--levels'],['--20'],['--levels','--20'])
    audit(Path(sys.argv[1]),Path(sys.argv[2]),'--levels' in args,20 if '--20' in args else 40)
