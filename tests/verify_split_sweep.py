"""Recompute each high-Z split sweep directly from the binary fixture."""
from base64 import b64encode
from hashlib import sha256
from pathlib import Path
import struct
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_analog import validate_report,unpack_sweep,SWEEP_ITEMS,pack_preset


def main(path):
    if not __debug__:
        raise SystemExit('requires assertions')
    raw=Path(path).read_bytes()
    data=raw[:28672]
    assert len(raw)==len(data)+900*2816
    errors=0
    def reject(call):
        nonlocal errors
        try:
            call()
        except ValueError:
            errors+=1
            return
        raise AssertionError('accepted invalid sweep')

    keys=set()
    for n in range(900):
        first,second=SWEEP_ITEMS[n//30],SWEEP_ITEMS[n%30]
        start=28672+n*2816
        meta=list(struct.unpack_from('<16Q',raw,start))
        version=meta[0]-0x51600000+5
        payload=raw[start+128:start+2816]
        key=meta[5]>>48
        assert unpack_sweep(key,version)==(first,second)
        assert key==(pack_preset(*first,version) if first==second else 0xd000+n)
        keys.add(key)
        report=dict(card='A',registryID='0x1c8',test='front',passed=True,tableSHA256=sha256(data).hexdigest(),
                    meta=meta,payload=b64encode(payload).decode(),sha256=sha256(payload).hexdigest())
        def audit(r):
            return validate_report(r,'front-a',data,'0x1c8',version)
        summary,props=audit(report)
        if first==second:
            assert 'sweepKey' not in summary and props['AnalogRangeMV']==first[0]
        else:
            assert summary['rangesMV']==[first[0],second[0]]
            assert summary['filtersMHz']==[first[1],second[1]]
            assert 'AnalogRangeMV' not in props and 'AnalogBandwidthMHz' not in props and props['AnalogSweep']==key
            for i,x in enumerate((first,second)):
                assert props[f'AnalogRange{i}MV']==x[0] and props[f'AnalogBandwidth{i}MHz']==x[1]
            reject(lambda:unpack_sweep(key,148))
            reject(lambda:validate_report(report,'front-a',data,'0x1c8',version,full_rate=True))
        for k in [5,7,12,13,14,15]:
            bad=meta.copy()
            bad[k]^=1
            reject(lambda:audit(dict(report,meta=bad)))
    assert len(keys)==900
    for key in range(65536):
        if key not in keys:
            reject(lambda:unpack_sweep(key,version))
    print('Mixed inputs: 900 pairs, 65536 selectors,',errors,'rejected settings and reports')


if __name__=='__main__':
    main(sys.argv[1])
