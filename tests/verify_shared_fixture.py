"""Check Swift's four-window test package with the independent decoder."""
import json
from pathlib import Path
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_shared import read_manifest
from tools.verify_routed import verify_joint


def main(root):
    paths=list(root.glob('v*-session.json'))
    assert len(paths)==1
    capture=json.loads(paths[0].read_bytes())
    version=capture['probeVersion']
    ids=['0x123','0x234']
    t=capture['sharedReference']
    verify_joint(t,ids,full_rate=version>=82)
    _,summary=read_manifest(root,version,ids,t)
    assert sorted(summary)==['A1','A2','B1','B2']
    assert all(w['referenceGroup']==1024 and w['words']==8192 for w in summary.values())
    assert len(set(w['croppedSHA256'] for w in summary.values()))==4
    assert sum(w['words'] for w in summary.values())==32768
    print('Paired replay: crossing, handoff, 2 slots per device, four independent digests verified')


if __name__=='__main__':
    main(Path(sys.argv[1]))

