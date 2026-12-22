"""Check edge wait and DMA archives against the private C++ memory model."""
from base64 import b64encode
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
from struct import unpack_from
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import (FRAME,HEADER,inspect,inspect_no_start,front_fields,
                               pairs,check_stream_order,wait_names)
from tools.verify_front_stream import check_recording,copy_verified,names


def encode(x):
    return json.dumps(x,sort_keys=True,separators=(',',':'),allow_nan=False).encode()


def seal(report,body):
    report['sha256']=sha256(body).hexdigest()
    payload=encode(report)
    header=b'SD200R01'+len(payload).to_bytes(8,'little')+sha256(payload).digest()+payload
    assert len(header)<HEADER
    return header.ljust(HEADER,b'\0')+body


def reject(action):
    try:
        action()
    except ValueError:
        return 1
    raise AssertionError('accepted inconsistent input start')


def mix(folder,version,meta,table,kinds,wave,quiet):
    """Create fixture-only private session trees. No connection to a driver."""
    src=folder/'model'
    src.mkdir()
    dst=folder/'checked'
    def write(k,v):
        (src/k).write_bytes(encode(v))
    bindings=[456,457]
    write('bindings.json',bindings)
    ids=['0x1c8','0x1c9']
    old=dict(AnalogRangeMV=1000,AnalogBandwidthMHz=20,AnalogReady=1,TrimReady=1)
    pair=SimpleNamespace(ids=ids,last={'A':dict(old),'B':dict(old)})
    status=dict(cards=[dict(probe=dict(old)),dict(probe=dict(old))])
    checks=[x&65535 for x in meta[10:16]]
    failures=0
    for j,name in enumerate('AB'):
        r,fields,obj=deepcopy(quiet if kinds[j] else wave)
        r.update(card=name,registryID=ids[j],origin='directDMA')
        r['front']['binding']=bindings[j]
        if kinds[j]:
            target=src/(name+'-no-start.json')
            write(target.name,r)
        else:
            target=src/(name+'.pxstream')
            target.write_bytes(seal(r,obj))
        label='test'
        cal=dict(card=name,registryID=ids[j],failure='none',version=version,pciRestored=True,pageRestored=True,
                 matched=63,count=len(table),offset=meta[3],changes=meta[5],uniform=meta[9],
                 elapsedUS=meta[6],expected=checks,actual=checks,numeric=b64encode(table).decode(),
                 sha256=sha256(table).hexdigest())
        reports={name+'-stream-front-desk':dict(sessionID=label,report=r),name+'-calibration':cal,
                 name+'-adc-trim':{},name+'-front':{}}
        pair.read=reports.__getitem__
        write(name+'-front.json',dict(binding=bindings[j],table=cal,trim={},front={}))
        write(name+'-report.json',r)
        write(name+'-before.json',status)
        after=deepcopy(status)
        after['cards'][j]['probe'].update(fields)
        write(name+'-closed.json',after)
        opened=deepcopy(after)
        opened['cards'][j]['probe']['RingClosed']=0
        write(name+'-after.json',opened)
        def audit(d):
            return check_recording(d,pair,name,j,label,status,version,1)
        assert set(x.name for x in src.iterdir())==names(name,src)
        assert audit(src)[0]==after
        copy_verified(src,dst,name)
        assert audit(dst)[0]==after
        wrong=src/(name+('.pxstream' if kinds[j] else '-no-start.json'))
        wrong.write_bytes(b'conflict')
        failures+=reject(lambda:audit(src))
        wrong.unlink()
        wrong.symlink_to(target)
        failures+=reject(lambda:audit(src))
        wrong.unlink()
        for field in ('StreamReady','RingAck','RingNoStart','StreamStable','RingClosed'):
            bad=deepcopy(after)
            bad['cards'][j]['probe'][field]=42
            write(name+'-closed.json',bad)
            failures+=reject(lambda:audit(src))
        write(name+'-closed.json',after)
        if j:
            pair.last['A']['RingFrontStepTag']=0x5160b501
            failures+=reject(lambda:audit(src))
        pair.last[name]=after['cards'][j]['probe']
        status=after
    return failures


def audit(binary,root,seconds):
    assert __debug__
    failures=total=0
    wave=quiet=None
    keys=[*range(1,33),*(i for i in range(264,496) if (i-256)//8%10)]
    assert len(keys)==248
    with binary.open('rb') as src,TemporaryDirectory(dir=root) as work:
        meta=unpack_from('<16Q',src.read(128))
        table=src.read(28672)
        work=Path(work)
        bad=work/'reject'
        for pos,key in enumerate(keys+keys[::12]):
            i=pos if pos<248 else pos-248
            n=0 if pos<248 else 1042 if i in (0,20) else 3
            folder=root/f'wait-{key}-{n}'
            if n:
                path=folder/'A.pxstream'
                r,regs,details=inspect(path,fixture=True)
                assert details['groups']==n*3840 and details['stoppedEarly']==(n==3)
                with path.open('rb') as f:
                    f.seek(HEADER)
                    for _ in range(n):
                        assert f.read(FRAME)[:-16]==src.read(FRAME-16)
                    assert not f.read(1)
                total+=n*3840*4
            else:
                path=folder/'A-no-start.json'
                r,regs,details=inspect_no_start(path,fixture=True,table=table)
                assert not (folder/'A.pxstream').exists() and details['noStart'] and not details['waveformDMA']
                assert regs['RingNoStart']==1 and regs['StreamReady']==regs['StreamCompleted']==0
            assert not (folder/'A.incomplete').exists()
            info=front_fields(r,pairs(r['summary'])[13][1],table=table)
            start=info['start']
            assert r['seconds']==seconds and regs['StreamDivisor']==(6250 if seconds==20 else 12500)
            assert start['source']=='analogInputEdge' and start['tag']==((0x4160b600 if seconds==20 else 0x5160b600)|key)
            assert start['expired']==(not n) and not start['voltageVerified'] and not start['settlingGroups']
            assert start['thresholdDAC'][0]!=start['thresholdDAC'][1] and 100<=abs(start['levelMV'])<=250
            check_stream_order({},None,seconds,passive=True)
            check_stream_order({},regs,seconds,passive=True)
            failures+=reject(lambda:check_stream_order({},regs,60-seconds,passive=True))
            wrong=dict(regs,RingFrontEdgeTag=regs['RingFrontEdgeTag']^(1<<28))
            failures+=reject(lambda:check_stream_order({},wrong,seconds,passive=True))
            for args in (({},regs,seconds,True),({},regs,seconds,False)):
                failures+=reject(lambda:check_stream_order(*args))
            failures+=reject(lambda:check_stream_order(regs,None,seconds,passive=True))
            block=src.read(424+18*8)
            assert [list(unpack_from('<16Q',block,off)) for off in (32,160,288)]==[
                r[k] for k in ('summary','control','trace')]
            count=unpack_from('<Q',block,424+17*8)[0]
            assert count==len(start['observationUS'])==(21 if not n else i+(8 if i==20 else i%9)+3)
            names=wait_names(r['front']['fields'])
            assert unpack_from('<%dQ'%len(names),src.read(8*len(names)))==tuple(regs['RingFrontEdge'+k] for k in names)
            if not n and i==0:
                quiet=(r,regs,None)
            if n==3 and wave is None:
                wave=(r,regs,path.read_bytes()[HEADER:])
            if n==1042 or (not n and i%31):
                continue
            original=path.read_bytes()[HEADER:] if n else b''
            def deny(update,flip=None):
                nonlocal failures
                x=deepcopy(r)
                update(x)
                if not n:
                    bad.write_bytes(encode(x))
                    failures+=reject(lambda:inspect_no_start(bad,True,table=table))
                else:
                    body=bytearray(original)
                    if flip is not None:
                        body[flip]^=1
                    bad.write_bytes(seal(x,body))
                    def validate():
                        copy=inspect(bad,True)[0]
                        return front_fields(copy,pairs(copy['summary'])[13][1],table=table)
                    failures+=reject(validate)
            def change(k,value):
                deny(lambda x:x['front']['fields'].__setitem__('RingFrontEdge'+k,value))
            for k in names:
                deny(lambda x:x['front']['fields'].pop('RingFrontEdge'+k))
                for value in (-1,2**63,False):
                    change(k,value)
            for j in range(count):
                change(str(j),regs['RingFrontEdge'+str(j)]^1<<32)
            local=regs['RingFrontEdgeActive']&0xffffffff==0x47
            assert regs['RingFrontEdgeBefore']&0xffffffff==(0x51b40002 if local else 0x51b20002)
            if local:
                for value in (2,0x51a40002,0x51b20000,0x51b40000,0x51b44000,0x51b50002):
                    change('Before',(0x10df<<32)|value)
                deny(lambda x:x.__setitem__('probeVersion',237))
                deny(lambda x:x['control'].__setitem__(2,x['control'][2]-1))
                for name,value in [('Before',0),('Before',0x4000),('Active',0x45),('Active',0x48),
                                   ('After',0),('After',2),('After',0x4000),('After',0x47)]:
                    change(name,(regs['RingFrontEdge'+name]&~0xffffffff)|value)
                deny(lambda x:x.__setitem__('probeVersion',229))
            for k in ('Checks','Modes','Inputs','Center','Fill','Before','Active','After'):
                change(k,regs['RingFrontEdge'+k]^1<<32)
            def hidden(x):
                x['front']['fields']['RingFrontEdgeDAC']^=1
                x['trace'][12]^=1
            deny(hidden)
            for k,v in [('probeVersion',206),('seconds',60-seconds),('pairedArm',{}),('calibrated',True)]:
                deny(lambda x:x.__setitem__(k,v))
            if n:
                for j in range(3):
                    for off in (44,48,52,56,60):
                        deny(lambda x:None,j*FRAME+off)
            else:
                for k in ('summary','control','trace'):
                    for j in range(16):
                        # The last DMA engine is stopped when status & 3 == 2.
                        # Unrelated flags may differ, so flip a tested bit.
                        bit=32 if k=='trace' and j==5 else 63
                        deny(lambda x:x[k].__setitem__(j,x[k][j]^(1<<bit)))
                for k in r['stats']:
                    deny(lambda x:x['stats'].__setitem__(k,1))
                for v in (path.read_bytes()+b'\n',b'{}',encode(dict(r,sha256='0'*64))):
                    bad.write_bytes(v)
                    failures+=reject(lambda:inspect_no_start(bad,True,table=table))
        assert not src.read(1)
        for a in (True,False):
            for b in (True,False):
                with TemporaryDirectory(dir=work) as d:
                    failures+=mix(Path(d),meta[0]-0x51600000+5,meta,table,[a,b],wave,quiet)
    print(f'Input start audit: 248 quiet, 21 triggered, {total} ADC words, 4 A/B combinations, {failures} rejections')


if __name__=='__main__':
    assert sys.argv[3:] in ([],['--20'])
    audit(Path(sys.argv[1]),Path(sys.argv[2]),20 if sys.argv[3:] else 40)
