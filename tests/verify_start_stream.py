"""Verify Swift host files against original C++ records, including start gates."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
from struct import unpack_from,pack_into
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_duo import verify,encoded
from tools.verify_duo_clock import evaluate
from tools.verify_launch import stream_selector
from tools.verify_ring import LIMITS,FRAME,HEADER,inspect

raw,output=map(Path,sys.argv[1:3])
seconds=int(sys.argv[3]) if len(sys.argv)>3 else 20
full=1042 if seconds==20 else 65
assert seconds in (20,150,900)
bad=0
for tag in range(256):
    packed=(tag<<24)|0x2003
    for version, echo in ((277,0x2003),(278,0x2003),(278,3)):
        want={0x61:0,0x62:2,0x63:0,0x64:2,0x65:0x4000,0x66:2}.get(tag)
        try:
            result=stream_selector(packed,version,echo)
        except ValueError:
            assert want is None or version==277 or echo!=0x2003
            bad+=1
        else:
            assert version==278 and result==want and echo==0x2003
for code in range(16):
    for cold in (0,1,2,3,0x4000,0xc076,0xc077,65535):
        packed=0x51a00000 | (code<<16) | cold
        good=packed in (0x51a10000,0x51a20002,0x51a30000,0x51a30002,0x51a34000,0x51a40002)
        for version in (235,236,277,278):
            try:
                got=stream_selector(packed,version)
            except ValueError:
                assert not good or version in (235,278)
                bad+=1
            else:
                assert version in (236,277) and good and got==cold
for cold in (0,2,0x4000):
    assert stream_selector(cold,235)==cold
    try:
        stream_selector(cold,236)
    except ValueError:
        bad+=1
    else:
        raise AssertionError('missing pulse setup observations')
total=0
for name,front,small in [('raw-short',False,True),('raw-all',False,False),
                         ('front-short',True,True),('front-all',True,False)]:
    pair=output/name/'AB.pxduo'
    audit=verify(pair,fixture=True)
    index=audit['index']
    clock=evaluate(pair,True)
    assert clock['triggerShared'] and not clock['phaseVerified'] and not clock['synchronized']
    assert index['format']=='SD200U02' and index['requestedSeconds']==seconds
    assert index['stoppedEarly']==(small or full<LIMITS[seconds]) and ('fronts' in index)==front
    timing=index['timing']
    frames=3 if small else full
    assert timing['triggerShared'] and not timing['phaseVerified']
    assert timing['windowsPerCard']==frames and timing['minIdleUS']>0 and timing['maxTurnUS']==850
    assert index['groupsPerCard']==3840*frames and audit['codeCount']==8*3840*frames
    total+=audit['codeCount']
    reports=[]
    for i,board in enumerate('AB'):
        fixture=raw/(board+('-front' if front else '')+('-short' if small else '')+'.bin')
        contents=fixture.read_bytes()
        begin=(FRAME-16)*frames
        assert len(contents)==begin+424+512+(112 if front else 0)
        start,end=unpack_from('<32Q',contents,begin+424),unpack_from('<32Q',contents,begin+424+256)
        assert start[29]&0xff000000 == {20:0,150:1,900:2}[seconds]<<24
        assert start[31]==0 and start[25]&0xffffffff==0xffffffff and start[29]^end[29]==64
        packed=(0x66002003 if not i else 0x6603c077) if front else 0x64000003
        assert start[24]==(packed|((packed & 0xffffff)<<32))
        assert all(start[k]==end[k] for k in range(32) if k not in (25,29,31))
        member=pair.with_name(board+'.pxstream')
        with member.open('rb') as f:
            header=f.read(HEADER)
            report=json.loads(header[48:].rstrip(b'\0'))
            assert list(end)==report['sharedStart']['words']
            reports.append(report)
            for j in range(frames):
                b=f.read(FRAME)
                assert b[:-16]==contents[j*(FRAME-16):(j+1)*(FRAME-16)]
                assert unpack_from('<II',b,40)==(j,0x5160b440+i)
            assert not f.read(1)
        fields=audit['cards'][board]['fields']
        assert fields['RingStart']==0x5160b440+i and fields['RingStartPulse']==1-i
        assert fields['RingStartPins']==127 and fields['RingStartClosed']==fields['RingStartReady']==1
    a,b=[r['sharedStart']['words'] for r in reports]
    assert timing['start']==dict(source='A',route='PXI_Trig0',pulses=1,
                                 pulseWritesUS=a[16]-a[15],waitAfterBArmUS=a[15]-b[13])
    if not small:
        continue

    with TemporaryDirectory() as dest:
        folder=Path(dest)
        manifest=folder/'AB.pxduo'
        original=[pair.with_name(k+'.pxstream').read_bytes() for k in 'AB']
        def reject():
            global bad
            try:
                verify(manifest,fixture=True)
            except (KeyError,TypeError,ValueError):
                bad+=1
            else:
                raise AssertionError(('invalid start accepted',bad))

        def mutate(changes,doc=None):
            new=deepcopy(index if doc is None else doc)
            for k,letter in enumerate('AB'):
                path=folder/(letter+'.pxstream')
                old=original[k]
                if k not in changes:
                    path.write_bytes(old)
                    continue
                r,data=changes[k]
                r['sha256']=sha256(data).hexdigest()
                spec=encoded(r)
                new['frameSHA256'][k]=r['sha256']
                new['reportSHA256'][k]=sha256(spec).hexdigest()
                path.write_bytes((old[:8]+len(spec).to_bytes(8,'little')+sha256(spec).digest()+spec)
                                 .ljust(HEADER,b'\0')+data)
            manifest.write_bytes(encoded(new))
            reject()

        for field,value in [('format','SD200U01'),('timebaseVerified',True),
                            ('calibrated',True),('physicalChannelsVerified',True)]:
            mutate({},dict(index,**{field:value}))
        for field,value in [('route','PXI_Trig1'),('source','B'),('pulses',2),
                            ('pulseWritesUS',999),('waitAfterBArmUS',999)]:
            d=deepcopy(index)
            d['timing']['start'][field]=value
            mutate({},d)
        old=deepcopy(index)
        old['format']='SD200U01'
        old['timing']['triggerShared']=False
        del old['timing']['start']
        mutate({},old)
        for k,letter in enumerate('AB'):
            body=original[k][HEADER:]
            for mask in (1, 1<<24, 1<<32, 1<<56, 0x80<<24):
                x=deepcopy(reports[k])
                x['sharedStart']['words'][24]^=mask
                mutate({k:(x,body)})
            if front and not k:
                for index2 in (24,25):
                    x=deepcopy(reports[k])
                    w=x['sharedStart']['words']
                    w[index2]=0x200364002003 if index2==24 else ((w[25]>>32)<<32)|2
                    mutate({k:(x,body)})
            for j in range(32):
                x=deepcopy(reports[k])
                x['sharedStart']['words'][j]=(1<<64)-1
                mutate({k:(x,body)})
            for j in range(frames):
                for tag in (0,0x5160b441-k,0xdeadbeef):
                    data=bytearray(body)
                    pack_into('<I',data,j*FRAME+44,tag)
                    mutate({k:(deepcopy(reports[k]),data)})
            for j in [1,1<<32]:
                x=deepcopy(reports[k])
                x['control'][2]+=j
                mutate({k:(x,body)})
            for field in ('sharedStart','pairedArm'):
                x=deepcopy(reports[k])
                del x[field]
                mutate({k:(x,body)})
            # A plausible local interval can still violate the peer's
            # acknowledgement order. Rebuild both checksums after the change.
            x=deepcopy(reports[k])
            times=x['sharedStart']['words']
            if k==0:
                times[2]=times[3]
            else:
                times[2]=times[3]-1
            if k==1:
                mutate({k:(x,body)})
        changes={}
        for k in range(2):
            x=deepcopy(reports[k])
            del x['sharedStart']
            changes[k]=(x,original[k][HEADER:])
        mutate(changes,old)
        for k in range(2):
            x,data=changes[k]
            data=bytearray(data)
            for j in range(frames):
                pack_into('<I',data,j*FRAME+44,0)
            changes[k]=(x,data)
        mutate(changes,old)
print('Dual start: four pairs,',total,'codes, original DMA frames matched,',bad,'inconsistent pairs rejected')
