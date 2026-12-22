"""Independent burst self-test, including rehashed damaged receipts."""
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_full_analog import canonical, HEADER
from tools.verify_burst import read_file, SIZES
from tools.verify_trigger_list import expected, compare


class NoPage(BytesIO):
    def read(self, n=-1):
        if self.tell() >= HEADER:
            raise AssertionError('bad header reached the ADC pages')
        return super().read(n)


def check_orders(receipt, n, alternate):
    from itertools import permutations
    from tools.verify_edge_record import event_payload
    packet = receipt[20+12*n:]
    def parse(blob, local):
        try:
            return event_payload(blob, records=n, burst_us=receipt[13]>>32,
                                 local_steps=local)
        except ValueError:
            return None
    reference = parse(packet, True)
    assert reference is not None and (parse(packet, False) is None)==alternate
    base = packet.copy()
    base[36],base[37] = base[37],base[36]
    for start in range(32,32+5*n,5):
        by_tag = {u>>61:u for u in base[start:start+5]}
        base[start:start+5] = [by_tag[t] for t in (2,3,7,5,4)]
    allowed = 0
    for order in permutations(range(5)):
        data = base.copy()
        data[37:42] = [base[37+i] for i in order]
        ordinary = order[:2]==(0,1)
        triplet = order[0]==0 and order[4]==4
        assert parse(data, False)==(reference if ordinary else None)
        assert parse(data, True)==(reference if ordinary or triplet else None)
        allowed += int(ordinary or triplet)
        if triplet:
            for boundaries in ((36,), (41,), (36,41)):
                mixed = data.copy()
                for i in boundaries:
                    mixed[i],mixed[i+1] = mixed[i+1],mixed[i]
                assert parse(mixed, False)==(reference if ordinary else None)
                assert parse(mixed, True)==reference
    assert allowed==10


def check(path, csv, alternate=False, depth=4):
    assert SIZES[path.stat().st_size] == depth
    points=6*depth-2
    with path.open('rb') as f:
        report = read_file(f)
    name = path.stem
    fields = report['receipt']['fields']
    choice = (66 if name=='A' else 3) if alternate else (33 if name=='A' else 36)
    assert fields['InputStimulus'] == 1 and fields['InputKey'] == choice
    assert report['comparatorInput'] == (choice-1) % 2 and report['rising'] is (name=='A')
    assert report['levelMV'] == ((choice-1)//4-8)*5
    if alternate:
        # Exercise the CSV and step-audit selection independently. Older
        # code silently requested the default 0 mV trigger for this format.
        from verify_analog_lanes import expected as analog_expected
        _,owner,_,t,slots=analog_expected(path,False)
        assert owner==name and len(slots)==depth and t['input']==report['comparatorInput']
        assert t['rising']==report['rising'] and t['levelMV']==report['levelMV']
    assert fields['InputTarget'] == fields['InputRecords'] == depth
    assert fields['InputEventBytes'] == 40*depth and fields['InputTransfers'] == 691*depth
    assert fields['InputPages'] == 53*depth and fields['InputFrames'] == 689*depth
    assert report['summary']['splitWindows'] == 2*depth and report['summary']['seams'] == 687*depth
    assert report['summary']['retainedBytes'] == 21119488*depth and len(report['summary']['deltas']) == depth
    refs = report['referenceTicks']
    triggers = expected(path)
    assert len(triggers)==depth and [int(row[3]) for row in triggers] == refs
    if csv:
        compare(Path(str(path)+'.csv').read_bytes(),triggers)
    with path.open('rb') as f:
        raw=f.read(HEADER)
    count,=struct.unpack_from('<Q',raw,8)
    doc=json.loads(raw[48:48+count])
    original=doc['source']['receipt']
    check_orders(original,depth,alternate)
    denied=0

    def reject(v):
        nonlocal denied
        doc['source']['receipt']=v
        body=canonical(doc)
        header=raw[:8]+struct.pack('<Q',len(body))+sha256(body).digest()+body
        assert len(header)<HEADER
        try:
            read_file(NoPage(header.ljust(HEADER,b'\0')))
        except ValueError:
            denied+=1
        else:
            raise AssertionError('invalid comparator record accepted')

    for key in range(70):
        if key != choice:
            wrong=original.copy()
            wrong[2]=(original[2]>>32<<32)|key
            reject(wrong)
    changed=original.copy()
    changed[15]^=1<<56
    reject(changed)
    for n in range(58+17*depth):
        wrong=original.copy()
        wrong[n]=(1<<64)-1
        reject(wrong)
    for n in range(points):
        k=24+2*n
        for index,mask in [(k,1<<32),(k+1,1<<16),(k+1,1<<32)]:
            wrong=original.copy()
            wrong[index]^=mask
            reject(wrong)
        if n:
            wrong=original.copy()
            wrong[k]=(wrong[k]&0xffffffff00000000)|(wrong[k-2]&0xffffffff)
            if n==points-1:
                wrong[13]=((wrong[k]&0xffffffff)<<32)|points
            reject(wrong)
    for tag in [0x5160f101,0x5160f10a,0x5160b104,0x5160b108,0x5160b110,0x5160b304,0x5160b308,0x5160b310]:
        if tag==original[0]>>32: continue
        reject([(tag<<32)|(original[0]&0xffffffff)]+original[1:])
    for n in [0,2,3,4,5,12,14,15,16,17,18,19,20,21,22,23]:
        wrong=original.copy()
        # The outer elapsed time may differ by a few microseconds.
        # It cannot end before the link interval it contains.
        if n==5:
            wrong[n]=(((original[23+12*depth]&0xffffffff)-1)<<32)|(original[5]&0xffffffff)
        else:
            wrong[n]^=1<<32
        reject(wrong)
    for n in [0,16,59,64,74,78,94,106,125]:
        reject(original[:n])
    reject(original+[0])
    print('Comparator',name,'all',depth,'references and',53*depth,'pages verified,',denied,'rehashed headers rejected')


if __name__=='__main__':
    depth=16 if '--16' in sys.argv else 8 if '--8' in sys.argv else 4
    for name in {4:'AB',8:'A',16:'B'}[depth]:
        check(Path(sys.argv[1])/(name+'.pxburst'),'--csv' in sys.argv[2:],
              depth>4 or '--alternate' in sys.argv[2:],depth)
