"""Use the original C++ fixtures and an independently calculated key map."""
from base64 import b64encode
from hashlib import sha256
from pathlib import Path
import struct
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_analog import validate_report


def changed(report, payload):
    return dict(report, payload=b64encode(payload).decode(), sha256=sha256(payload).hexdigest())


def rejects(fn, *args):
    try:
        fn(*args)
    except (RuntimeError, ValueError):
        return
    raise AssertionError("damaged evidence accepted")


def main(root):
    front = (root/'analog.fixture').read_bytes()
    table = front[-28672:]
    edge = (root/'analog-edge.fixture').read_bytes()
    assert len(front)==128+2688+28672 and len(edge)==2*488
    cases = 0
    for key,packet in [('front-a',front[:-28672]),('edge-a',edge[:488]),('edge-b',edge[488:])]:
        test,role = key.split('-')
        m = list(struct.unpack_from('<16Q',packet))
        version = m[0]-0x51600000+5
        rid = hex(m[1])
        blob = packet[128:]
        report = changed(dict(test=test,card=role.upper(),meta=m,registryID=rid,
                              tableSHA256=sha256(table).hexdigest(),passed=True),blob)
        rest = (key,table,rid,version)
        summary,props = validate_report(report,*rest)
        assert summary['filterMHz']==20
        assert summary['controllerRestored'] and len(props)==8+(test=='front')*(1+(version>=114))
        assert summary['rangeMV']==1000
        if test=='front':
            assert props['AnalogRangeMV']==1000
            if version>=114:
                assert props['AnalogBandwidthMHz']==20
        for span in (0,20,1001,5000,10000,0x43e8,0x83e8,0xc3e8,65535):
            v=m[:]
            i=5 if test=='front' else 6
            v[i]=(m[i]&((1<<48)-1))|(span<<48)
            rejects(validate_report,dict(report,meta=v),*rest)
            cases+=1
        for fault in (dict(meta=m[:15]),dict(meta=[True]+m[1:]),dict(passed=1),dict(card='a'),
                      dict(sha256='0'*64),dict(registryID='0xff'),dict(tableSHA256='0'*64)):
            rejects(validate_report,dict(report,**fault),*rest)
            cases+=1
        for i in range(16):
            v=m[:]
            v[i]=2**64-1
            rejects(validate_report,dict(report,meta=v),*rest)
            cases+=1
        if test=='front':
            for j in range(7):
                edited=bytearray(blob)
                struct.pack_into('<I',edited,j*384,511)
                rejects(validate_report,changed(report,edited),*rest)
                cases+=1
        else:
            for j in range(45):
                edited=bytearray(blob)
                struct.pack_into('<Q',edited,j*8,2**64-1)
                rejects(validate_report,changed(report,edited),*rest)
                cases+=1
    print("Analog evidence: verified C++ responses, two polarities and",cases,"invalid reports rejected")


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python3 tests/verify_analog.py BUILD_FIXTURE_DIRECTORY")
    main(Path(sys.argv[1]))
