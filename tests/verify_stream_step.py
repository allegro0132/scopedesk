"""Cross-check private C++ simulation, Swift archives and calibration-derived DACs."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
from struct import unpack_from
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import FRAME,HEADER,STEP_NAMES,inspect,front_fields,pairs,check_stream_order,local_start_receiver

def front(r,table):
    return front_fields(r,pairs(r['summary'])[13][1],table=table)

def audit(binary,folder):
    assert __debug__
    failures,total=0,0
    valid=(0x51b10000,0x51b20002,0x51b30000,0x51b30002,0x51b34000,0x51b40002)
    for initial in valid+(0,2,0x4000,0x51a40002,0x51b40000,0x51b10002,0x51b50002):
        for version in (229,230,237,238):
            want=initial in (valid if version>=238 else (0,2,0x4000))
            for active in (0x46,0x47):
                local=local_start_receiver((initial,0x10df),(active,0x11df),(0x3c076,0x10df),version)
                assert local==(want and (active==0x46 or (version>=230 and initial&65535==2)))
    with binary.open('rb') as src,TemporaryDirectory(dir=folder) as temp:
        src.seek(128)
        table=src.read(28672)
        bad=Path(temp)/'bad.pxstream'
        for key in (1,2,67,68):
            for n in (3,1042):
                path=folder/f'step-{key}-{n}'/'A.pxstream'
                r,regs,result=inspect(path,fixture=True)
                d=front(r,table)
                s=d['start']
                assert s['tag']==0x5160b500+key and s['channel']==(key-1)&1
                assert s['rising']==(key<=2) and s['levelMV']==(-40 if key<=2 else 40)
                assert d==result['front'] and s['source']=='internalAnalogStep'
                assert result['groups']==n*3840 and result['stoppedEarly']==(n==3)
                assert not s['voltageVerified'] and 3000<=s['settlingGroups']<4400
                assert regs['RingFrontStepTag']==s['tag'] and regs['StreamDivisor']==12500
                check_stream_order({},None,40,True)
                check_stream_order({},regs,40,True)
                for args in ((regs,None,40,True),({},regs,40,False),({}, {},40,True),({},{},20,True)):
                    try:
                        check_stream_order(*args)
                    except ValueError:
                        failures+=1
                    else:
                        raise AssertionError('reused or mismatched step')
                with path.open('rb') as f:
                    f.seek(HEADER)
                    for _ in range(n):
                        assert f.read(FRAME)[:-16]==src.read(FRAME-16)
                    assert not f.read(1)
                total+=n*3840*4
                block=src.read(424+38*8)
                assert [list(unpack_from('<16Q',block,off)) for off in (32,160,288)]==[
                    r[k] for k in ('summary','control','trace')]
                assert list(unpack_from('<21Q',block,424+17*8))==[regs['RingFrontStep'+k] for k in STEP_NAMES]
                if n!=3:
                    continue
                original=path.read_bytes()[HEADER:]
                def reject(change,record=None):
                    nonlocal failures
                    x=deepcopy(r)
                    payload=bytearray(original)
                    change(x)
                    if record:
                        record(payload)
                    x['sha256']=sha256(payload).hexdigest()
                    b=json.dumps(x,sort_keys=True,separators=(',',':'),allow_nan=False).encode()
                    header=b'SD200R01'+len(b).to_bytes(8,'little')+sha256(b).digest()+b
                    bad.write_bytes(header.ljust(HEADER,b'\0')+payload)
                    try:
                        front(inspect(bad,fixture=True)[0],table)
                    except ValueError:
                        failures+=1
                    else:
                        raise AssertionError('inconsistent step accepted')
                assert regs['RingFrontStepActive']&0xffffffff==0x47
                assert regs['RingFrontStepBefore']&0xffffffff==0x51b40002
                for value in (2,0x51a40002,0x51b20000,0x51b40000,0x51b44000,0x51b50002):
                    reject(lambda x:x['front']['fields'].__setitem__('RingFrontStepBefore',(0x10df<<32)|value))
                reject(lambda x:x.__setitem__('probeVersion',237))
                reject(lambda x:x['control'].__setitem__(2,x['control'][2]-1))
                for keypart,value in [('Before',0),('Before',0x4000),('Active',0x45),('Active',0x48),
                                      ('After',0),('After',2),('After',0x4000),('After',0x47)]:
                    name='RingFrontStep'+keypart
                    reject(lambda x:x['front']['fields'].__setitem__(name,(regs[name]&~0xffffffff)|value))
                reject(lambda x:x.__setitem__('probeVersion',229))
                for k in STEP_NAMES:
                    for value in (-1,2**64-1,True):
                        reject(lambda x:x['front']['fields'].__setitem__('RingFrontStep'+k,value))
                    reject(lambda x:x['front']['fields'].pop('RingFrontStep'+k))
                for i in range(3):
                    for off in (44,48,52,56,60):
                        def flip(b):
                            b[FRAME*i+off]^=1
                        reject(lambda x:None,flip)
                for word in (11,12,13):
                    for bit in (0,15,16,31,32,48,63):
                        reject(lambda x:x['trace'].__setitem__(word,x['trace'][word]^(1<<bit)))
                # Even if all copies and hashes of the DAC codes are changed
                # together, the independent numeric table must catch it.
                for k,shift in (('DAC',0),('From',32)):
                    def mutate(x):
                        x['front']['fields']['RingFrontStep'+k]^=1
                        x['trace'][12]^=1<<shift
                    def every(b):
                        for i in range(n):
                            b[FRAME*i+48+shift//8]^=1
                    reject(mutate,every)
                def downgrade(x):
                    x['probeVersion']=205
                reject(downgrade)
                def mask(x):
                    x['front']['fields']['RingFrontStepInputs']^=1<<8
                reject(mask)
                def missing(x):
                    x['front']['fields']['RingFrontStepModes']^=1<<37
                reject(missing)
                def late(x):
                    x['front']['fields']['RingFrontStepOther']+=1<<46
                reject(late)
                def noise(x):
                    x['front']['fields']['RingFrontStep5']|=64<<32
                reject(noise)
                def shift(x):
                    x['front']['fields']['RingFrontStep7']=x['front']['fields']['RingFrontStep6']
                reject(shift)
                def remove(x):
                    f=x['front']['fields']
                    for k in STEP_NAMES:
                        f.pop('RingFrontStep'+k)
                    f['RingFrontWaitUS']-=122000
                    f['RingFrontCommands']-=21
                    f['RingFrontWrites']-=50
                    x['trace'][11:14]=[0]*3
                reject(remove)
        assert not src.read(1)
    print(f'Analog stream: 8 archives, {total} ADC codes matched, {failures} rejects')

if __name__=='__main__':
    audit(*map(Path,sys.argv[1:]))
