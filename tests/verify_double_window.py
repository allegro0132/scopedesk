"""Compare original D500 transactions, display blocks and the independent decoder."""
from array import array
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.read_stream_arrays import header, read
from tools.verify_ring import inspect, check_stream_order
from tools.verify_stream_budget import measure as budget
from tools.verify_stream_clock import measure as clock, compare
from tools.verify_stream_codes import measurement

HEADER, FRAME, WIDTH = 16384, 62032, 61440


def audit_export(cli, path, report, count, blocks, mapping):
    # Physical reads cover two blocks per ACK. The last page can contain
    # a single read, even when the recording spans many complete pages.
    total=count*7680
    assert mapping['origin']=='fixture' and mapping['groups']==total
    assert mapping['columns']==[[0,2],[1,3]] and mapping['divisor']==500
    assert mapping['frameSHA256']==report['sha256']
    assert not any(mapping[k] for k in ('physicalChannelsVerified','sampleOrderVerified','timebaseVerified'))
    pages=mapping['pages']
    assert len(pages)==(count+15)//16 and mapping['stoppedEarly']==(count<326)
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        directory=Path(tmp)/'check.pxadc'
        args=[cli,'desk-stream-arrays',path,directory]
        assert subprocess.run(args,capture_output=True,timeout=60).returncode==1
        assert not directory.exists()
        info=json.loads(subprocess.check_output([*args,'--fixture'],timeout=60))
        assert info==json.loads((directory/'index.json').read_bytes())
        card,=info['cards']
        assert card['retainedGroups']==total and card['frameSHA256']==report['sha256']
        assert info['origin']=='fixture' and info['nominalIntervalNS']==200
        with (directory/'A.npy').open('rb') as npy:
            assert npy.read(128)==header(total*2)
            for i,row in enumerate(pages):
                first=i*16
                reads=min(16,count-first)
                assert row['number']==i+1 and row['firstRead']==first and row['reads']==reads
                assert row['firstGroup']==first*7680 and row['groups']==reads*7680
                adc=array('h',b''.join(blocks[2*first:2*(first+reads)]))
                if sys.byteorder!='little':
                    adc.byteswap()
                assert len(adc)==row['groups']*4 and all(v%64==0 for v in adc)
                decoded=array('h',(w>>6 for w in adc))
                for j,band in enumerate(row['bands']):
                    seq=decoded[j::2]
                    assert band==dict(low=min(seq),high=max(seq),sum=sum(seq),
                                      atHighRail=seq.count(511),atLowRail=seq.count(-512))
                assert len(row['bands'])==2
                if i in (0,len(pages)-1):
                    mode='codes' if not i else 'nominal'
                    args=[cli,'desk-stream-pairs',path,'A',str(i+1),mode,'--fixture']
                    result=subprocess.check_output(args,timeout=60).splitlines()
                    assert result[0].split(b',')[0]==(b'nominal_time_s' if i else b'sample')
                    assert len(result)==1+len(decoded)//2
                    for k,line in enumerate(result[1:]):
                        x,a,b=line.split(b',')
                        index=first*15360+k
                        assert (int(x)==index if not i else abs(float(x)-index*2e-7)<1e-14)
                        assert (int(a),int(b))==(decoded[2*k],decoded[2*k+1])
                if sys.byteorder!='little':
                    decoded.byteswap()
                assert npy.read(len(decoded)*2)==decoded.tobytes()
            assert not npy.read(1)
        _,rows=read(directory,'A',2*total-2,2,fixture=True,nominal=True)
        assert [s[:2] for s in rows]==[[i,i*200] for i in (total*2-2,total*2-1)]


def verify(folder, cli=None):
    def call(method, path, success=True):
        status = subprocess.run([cli, method, path], capture_output=True, timeout=60)
        assert status.returncode == (0 if success else 1), (method, status.stderr[-160:])
        if success:
            return json.loads(status.stdout)
    for count, checksum in [
        (326, 'c91f859a6971fb910c48445c020171b927a6f4f73d9d23340faac79ece63a110'),
        (1, '5d2d94108489cc6a013d6254f332d4efd9edce1fd8fb4c4c2f2a6b3dce18623a'),
        (33, '91542c9e4f1ee042f7ebaa621d4ea123c1ec47e1114e982dbcf176bf1d9bcf1d'),
    ]:
        path = folder / f'wide-{count}-ok' / 'A.pxstream'
        blocks, preview, stamps = [], [], []
        r, p, s = inspect(path, True, retained_block=blocks.append, final_samples=preview.append,
                         observe_frame=lambda f: stamps.append(struct.unpack_from('<4I', f)))
        assert r['origin']=='fixture' and r['probeVersion']>=268 and r['seconds']==1
        assert p['RingWindowBytes']==61696 and p['RingLimit']==326 and p['RingRound']==1
        assert p['StreamClockRatio']==0x020001f4 and p['StreamClockSteps']==31
        assert p['StreamCompleted']==count and p['StreamMatches']==count-1
        assert len(blocks)==s['logicalWindows']==2*count and s['groups']==7680*count
        assert s['retainedSHA256']==checksum==sha256(b''.join(blocks)).hexdigest()
        assert len(preview)==1 and preview[0][:30720]==blocks[-1]
        assert len(stamps)==count and all(i==k and seek==k*WIDTH and a<b
                                          for k,(i,seek,a,b) in enumerate(stamps))
        assert path.stat().st_size==HEADER+count*FRAME
        stats, = budget(path, True)
        assert stats['frames']==count and stats['logicalWindows']==count*2
        assert stats['nominalBlockNS']==3072000
        assert stats['nominalBytesPerSecond']==20000000 and stats['projections']==[]
        cadence=clock(path,count,r['sha256'],500)
        assert cadence['latches']==count
        if count==1:
            assert not {'blockInterval','payloadBytesPerSecond','excessElapsedNS'} & stats.keys()
            assert 'fit' not in cadence
        else:
            assert stats['blockInterval']['count']==count-1 and cadence['fit']['relativePPM']==0
            assert stats['payloadBytesPerSecond']==(count-1)*WIDTH*10**6//(stamps[-1][3]-stamps[0][3])
        check_stream_order({},None,1,wide=True)
        check_stream_order({},p,1,wide=True)
        for old,first,wide in [(p,None,True),(p,None,False),({},p,False),({},{},True)]:
            try:
                check_stream_order(old,first,1,wide=wide)
            except ValueError:
                continue
            raise AssertionError('mixed physical formats')
        if cli:
            assert call('stream-info',path)==r
            assert subprocess.run([cli,'desk-stream-map',path,'A'],capture_output=True,timeout=60).returncode==1
            overview=json.loads(subprocess.check_output(
                [cli,'desk-stream-map',path,'A','--fixture'],timeout=60))
            audit_export(cli,path,r,count,blocks,overview)
            assert call('stream-budget',path)==[stats]
            compare(path,call('stream-clock',path),count,r['sha256'],500)
            codes=call('stream-codes',path)
            expected=measurement(path,True)[0]
            assert codes.keys()==expected.keys()
            assert all(codes[k]==expected[k] for k in expected if k!='lanes')
            for a,b in zip(codes['lanes'],expected['lanes'],strict=True):
                assert a.keys()==b.keys() and all(abs(a[k]-b[k])<=1e-10 for k in a)
    original=path.read_bytes()
    assert original[0:8]==b'SD200R02'
    errors=0
    with tempfile.TemporaryDirectory(dir=folder) as tmp:
        bad=Path(tmp)/'A.pxstream'
        def alter(field, edit):
            nonlocal errors
            header=bytearray(original[:HEADER])
            payload=bytearray(original[HEADER:])
            report=json.loads(header[48:48+int.from_bytes(header[8:16],'little')])
            edit(header,report,payload)
            report['sha256']=sha256(payload).hexdigest()
            text=json.dumps(report,sort_keys=True,separators=(',',':')).encode()
            header[8:16]=len(text).to_bytes(8,'little')
            header[16:48]=sha256(text).digest()
            header[48:]=text.ljust(HEADER-48,b'\0')
            bad.write_bytes(header+payload)
            try:
                inspect(bad,True)
            except ValueError:
                if cli:
                    call('stream-info',bad,False)
                errors+=1
                return
            raise AssertionError(field)
        alter('magic',lambda h,r,p:h.__setitem__(7,49))
        alter('version',lambda h,r,p:r.update(probeVersion=267))
        alter('duration',lambda h,r,p:r.update(seconds=2))
        alter('missing front',lambda h,r,p:r.pop('front'))
        for key,i,value in [('summary',4,30720|(256<<32)),('summary',11,652|(1<<32)),
                            ('summary',10,0x401),('trace',7,500|(30720<<32)),
                            ('trace',11,31|(500<<32)),('control',12,3075|(500<<32))]:
            alter((key,i),lambda h,r,p:r[key].__setitem__(i,value))
        # Recompute both SHA-256 digests after each isolated change.
        for start,value in [(0,2),(4,30720),(24,100000),(40,3),(64,1),(312,30976),
                            (320,64^((30720%73)<<6)),(320+55600,1),(FRAME-18,1),(FRAME-8,35)]:
            n=2 if 320<=start<FRAME-16 else 4
            alter(start,lambda h,r,p:p.__setitem__(slice(FRAME+start,FRAME+start+n),value.to_bytes(n,'little')))
        alter('cut',lambda h,r,p:p.pop())
        alter('extra',lambda h,r,p:p.append(0))
    assert errors==22
    print('Wide replay: 326 + 1 + 33 physical reads, 720 display blocks, 22 rehashed alterations rejected, host='+str(bool(cli)))


if __name__=='__main__':
    if not __debug__ or len(sys.argv) not in (2,3):
        raise SystemExit('usage: verify_double_window.py RING_DIRECTORY [HOST]')
    verify(Path(sys.argv[1]),Path(sys.argv[2]).resolve() if len(sys.argv)==3 else None)
