"""Independent negative cases for the two-window analog record format."""
from base64 import b64encode,b64decode
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_edge_record import verify_capture
from tools.audit_tomic import inspect


def trial(folder,second=10000,keys=(33,36)):
    bad=0
    fixtures=[json.loads((folder/f'test-{name}.pxedge').read_bytes()) for name in 'AB']
    for i,data in enumerate(fixtures):
        name='AB'[i]
        args=(name,hex(456+i),data['table']['version'],'fixture')
        summary,props=verify_capture(data,*args)
        key=keys[i]
        row,pair=divmod(key-1,4)
        input_index,rising=pair%2,pair<2
        sign=1 if rising else -1
        assert summary['triggerChoice']==props['EdgeChoice']==key and summary['levelMV']==(row-8)*5
        assert (summary['channel'],summary['rising'])==(input_index,rising)
        # Partial synthetic table. The sealed packet is valid even though
        # unused settings do not meet the calibration manager's checks.
        try:
            inspect(data)
        except ValueError:
            pass
        else:
            raise AssertionError("unmarked fixture accepted")
        review=inspect(data,allow_fixture=True)
        assert review['source']=='fixture' and review['groups']['front']['checked']==204
        assert review['flagged'] and review['groups']['tdc']['flagged']==0
        damaged=deepcopy(data)
        damaged['waves'][0]['sha256']='0'*64
        try:
            inspect(damaged,allow_fixture=True)
        except ValueError:
            pass
        else:
            raise AssertionError("damaged capture accepted by audit")
        assert [w['firstGroup'] for w in summary['windows']]==[30975,31618]
        assert [w['seekBytes'] for w in summary['windows']]==[247680,252928]
        assert all(abs(w['steps'][input_index]-250*sign)<0.1 for w in summary['windows'])

        def reject(obj):
            nonlocal bad
            try:
                verify_capture(obj,*args)
            except ValueError:
                bad+=1
                return
            raise AssertionError('changed packet accepted')

        for lead in (1,18,19,20,128):
            shifted=deepcopy(data)
            ref=data['events'][33] % (1<<61)
            shifted['events'][35]=(5<<61)|((ref-lead)<<12)|(data['events'][35]&4095)
            if lead==19:
                out,_=verify_capture(shifted,*args)
                assert out['windows'][0]['firstGroup']==30975
            else:
                reject(shifted)

        codes=[0,0] if i==0 else [0x2222,0x2223]
        assert summary['compensationCodes']==codes
        assert summary['rangeMV']==(1000 if i==0 else second)
        for key, slot in [('front',5), ('edge',6)]:
            for mv in (0,1000,2000,5000,10000,5001,65535):
                if mv == summary['rangeMV']:
                    continue
                wrong=deepcopy(data)
                wrong[key]['meta'][slot]=(wrong[key]['meta'][slot]&((1<<48)-1))|(mv<<48)
                reject(wrong)
        for j in range(2):
            for key,idx,delta in [('front',12+j,48),('edge',5,16+32*j)]:
                wrong=deepcopy(data)
                wrong[key]['meta'][idx]^=1<<delta
                reject(wrong)
        assert ('trim' in data)==(i==1)
        if 'trim' in data:
            for j in range(8,16):
                wrong=deepcopy(data)
                wrong['trim']['meta'][j]^=1<<(32 if j<12 else 0)
                reject(wrong)
        # The exact two-DAC separation in the synthetic high-Z gain rows.
        factor=(5200-10*input_index)*second//1000 if i else 48000-80*input_index
        expected=sign*((factor+4)//8+(factor+3)//8)*1024/factor
        assert abs(summary['predictedStep']-expected)<1e-8
        assert all(w['halfStepGroups']==[0,0] for w in summary['windows'])
        assert [w['tdcClamped'] for w in summary['windows']]==[172,80]
        for lo,hi in ((0,0),(180,80),(80,256),(0,0xffffffff),(172,180)):
            changed=deepcopy(data)
            cal=changed['table']
            image=bytearray(b64decode(cal['numeric']))
            struct.pack_into('<II',image,8040,hi,lo)
            cal['numeric']=b64encode(image).decode()
            cal['expected'][5]=cal['actual'][5]=sum(image[8040:])&65535
            cal['sha256']=changed['front']['tableSHA256']=changed['edge']['tableSHA256']=sha256(image).hexdigest()
            reject(changed)

        for field in ('table','edge','front','waves'):
            reject(dict(data,**{field:fixtures[1-i][field]}))
        reject(dict(data,format='SD200E02'))
        reject(dict(data,source='driverCache'))
        reject(dict(data,events=data['events'][:-1]))
        reject(dict(data,waves=data['waves'][::-1]))
        for n in range(48):
            value=deepcopy(data)
            value['events'][n]=(1<<64)-1
            reject(value)
        for idx in (0,1):
            for field in ('link','details'):
                for n in range(16):
                    value=deepcopy(data)
                    value['waves'][idx][field][n]=(1<<64)-1
                    reject(value)
            for fault in ('wrong-edge','clipped','wrong-input','no-step','late','unaligned','one-lane','stale'):
                value=deepcopy(data)
                packet=value['waves'][idx]
                raw=b64decode(packet['payload'])
                words=list(struct.unpack('<8320h',raw))
                if fault=='wrong-edge':
                    words=[-x for x in words]
                if fault=='clipped':
                    words[1024]=-32768
                if fault=='unaligned':
                    words[-1]|=1
                if fault=='no-step':
                    words=[x%128 for x in words]
                if fault=='late':
                    words=words[-1600:]+words[:-1600]
                if fault=='wrong-input':
                    words=words[1:]+words[:1]
                if fault=='one-lane':
                    words[input_index::4]=[0]*2080
                if fault=='stale':
                    words[-1]^=64
                raw=struct.pack('<8320h',*words)
                if fault!='stale':
                    packet['sha256']=sha256(raw).hexdigest()
                packet['payload']=b64encode(raw).decode()
                reject(value)
    print('Analog DMA: independently verified both fixtures and rejected',bad,'mutations')


if __name__=='__main__':
    if not __debug__ or len(sys.argv) not in (2,3,5):
        sys.exit('Run tests/verify_edge_record.py with the fixture directory')
    trial(Path(sys.argv[1]),int(sys.argv[2]) if len(sys.argv)>=3 else 10000,tuple(map(int,sys.argv[3:])) or (33,36))
