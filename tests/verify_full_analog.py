"""Negative tests for SD200F01. All inputs are C++ virtual-bus fixtures."""
from copy import deepcopy
from hashlib import sha256
from pathlib import Path
from types import SimpleNamespace
import io
import json
import struct
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_full_analog import verify,fast_fields,canonical,geometry,HEADER,PAGE,FRAME,SLOT,SHORT,LONG,PRE,TOTAL


class Changed:
    """Expose modified slices to the reader without copying the entire file."""
    def __init__(self,data,*edits):
        self.data=data
        self.pos=0
        self.edits=edits

    def read(self,n):
        p=self.pos
        self.pos+=n
        chunk=self.data[p:p+n]
        for a,b in self.edits:
            if p<=a<p+n:
                assert a+len(b)<=p+len(chunk)
                chunk=chunk[:a-p]+b+chunk[a-p+len(b):]
        return chunk


def header(doc):
    data=canonical(doc)
    return (b'SD200F01'+struct.pack('<Q',len(data))+sha256(data).digest()+data).ljust(HEADER,b'\0')


def trial(folder):
    failures=0
    def reject(file,fixture=True,expected=None,session=None):
        nonlocal failures
        try:
            verify(file,fixture,session=session)
        except ValueError as error:
            if expected:
                assert expected in str(error),str(error)
            failures+=1
        else:
            raise AssertionError('invalid archive accepted')
    for name in 'AB':
        raw=(folder/f'test-{name}.pxfast').read_bytes()
        result=verify(io.BytesIO(raw),True)
        assert result['card']==name and result['retainedBytes']==42238976
        assert result['physicalReads']==1382 and result['anchors']==2 and result['seams']==1374
        assert result['splitWindows']==4 and not result['sharedTrigger']
        reject(io.BytesIO(raw),False)
        reject(io.BytesIO(raw[:HEADER-1]))
        n,=struct.unpack_from('<Q',raw,8)
        original=json.loads(raw[48:48+n])
        # Exercise the live envelope verifier in memory. No test data
        # is written as a direct device session.
        src=original['source']
        assert src['round'].get('previousReceiver')==(0x3c076 if name=='B' else None)
        if name=='B':
            assert result['receiver']==[0x3c076,0x46,0x3c076]
        for rx in (None,False,2,0x46,0x3c077,0x3c076 if name=='A' else 0):
            doc=deepcopy(original)
            doc['source']['round']['previousReceiver']=rx
            reject(Changed(raw,(0,header(doc))))
        if name=='B':
            doc=deepcopy(original)
            del doc['source']['round']['previousReceiver']
            reject(Changed(raw,(0,header(doc))))
        if src['table']['version']>=91:
            bound=deepcopy(original)
            tokens=['0xa1','0xb1']
            bound['source'].update(source='directDMA',bindings=tokens)
            files={name+'-calibration':src['table'],name+'-front':src['front'],name+'-full'+('' if name=='A' else '-2'):original['summary']}
            assert ('trim' in src)==(name=='B')
            if 'trim' in src:
                files[name+'-adc-trim']=src['trim']
            last={name:{'TrimReady':1} if 'trim' in src else {}}
            p=SimpleNamespace(version=src['table']['version'],read=files.__getitem__,last=last)
            session=(p,name,tokens)
            def controlled():
                return Changed(raw,(0,header(bound)))
            assert verify(controlled(),session=session)['physicalReads']==1382
            assert fast_fields(int(name=='B'),1382)['FastTransfers']==1382
            reject(io.BytesIO(raw),session=session)
            reject(controlled(),False,session=(p,name,tokens[::-1]))
            reject(controlled(),False,session=(p,'BA'['AB'.index(name)],tokens))
            if 'trim' in src:
                temp=bound['source'].pop('trim')
                reject(controlled(),False,session=session)
                bound['source']['trim']=temp
            for key in files:
                old=files[key]
                files[key]={}
                reject(controlled(),False,session=session)
                files[key]=old
            for bad in (tokens[:1],['0x0','0xb1'],['0xA1','0xb1'],tokens[:1]*2,[],[None,None]):
                bound['source']['bindings']=bad
                reject(controlled(),False)
        for offset in [0,8,16,48,HEADER-1]:
            reject(Changed(raw,(offset,bytes([raw[offset]^1]))))
        for k in ('front','edge'):
            for i in (0,1,2,4,5,11,13):
                doc=deepcopy(original)
                doc['source'][k]['meta'][i]^=1
                reject(Changed(raw,(0,header(doc))))
        for delta in (1<<16,4<<16,1<<32):
            doc=deepcopy(original)
            doc['source']['edge']['meta'][4]^=delta
            reject(Changed(raw,(0,header(doc))))
        for i in (17,28,30,37,40,42,43,47):
            doc=deepcopy(original)
            doc['source']['events'][i]^=1<<12 if i<32 else 1<<60
            reject(Changed(raw,(0,header(doc))))
        for k in range(16):
            pos=HEADER+8*k
            reject(Changed(raw,(pos,bytes([raw[pos]^1]))))
        for k in list(range(8))+[8,9,13,14,19,24,25,29,31,34,35,39]:
            pos=HEADER+128+8*k
            reject(Changed(raw,(pos,bytes([raw[pos]^1]))))
        reject(Changed(raw,(HEADER,raw[HEADER+PAGE:HEADER+PAGE*2])))
        reject(Changed(raw,(HEADER+PAGE-1,b'\x01')))
        # Mutation in discarded bytes of a split. Recompute the entire
        # archive checksum without changing the retained sample checksum.
        pos=HEADER+128+320+64
        changed=bytes([raw[pos]^64])
        h=sha256()
        h.update(memoryview(raw)[HEADER:pos])
        h.update(changed)
        h.update(memoryview(raw)[pos+1:])
        doc=deepcopy(original)
        doc['summary']['bodySHA256']=h.hexdigest()
        reject(Changed(raw,(0,header(doc)),(pos,changed)),expected='discarded split')
        # Corrupt the first long-to-long seam. The byte is still aligned.
        pos=HEADER+128+3*FRAME+320
        reject(Changed(raw,(pos,bytes([raw[pos]^64]))),expected='overlap')
        reject(Changed(raw,(HEADER+PAGE*105,bytes(PAGE))))
    cuts=0
    for length,which in ((SHORT,0),(LONG,1)):
        for left in range(128,length,128):
            logical=SLOT-left
            first=logical-(PRE-1024)*8 if not which else logical
            start,size,skip,keep,parts=geometry(first,first+TOTAL+1024,which)
            assert start==logical and size==length and skip==0 and keep>0
            assert parts==[(SLOT-length,length-left,left),(0,0,length-left)]
            cuts+=1
    assert cuts==370
    print(f'Full analog audit: both pairs verified, {failures} mutations rejected, {cuts} split positions checked')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 tests/verify_full_analog.py TEST_DIRECTORY')
    trial(Path(sys.argv[1]))

