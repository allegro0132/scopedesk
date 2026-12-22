"""Cross-check the shared reference handoff without opening either device."""
import copy
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_routed import verify_joint


def main():
    report=json.load(sys.stdin)
    ids=['0x123','0x234']
    fields=verify_joint(report,ids,full_rate=True)
    assert all(fields[n]['CrossEventsBytes']==64 for n in 'AB')
    try:
        verify_joint(report,ids,full_rate=False)
    except ValueError:
        pass
    else:
        raise AssertionError("accepted the new layout as a 16 MiB session")
    invalid=1

    def reject(path, replacement):
        nonlocal invalid
        other=copy.deepcopy(report)
        node=other
        for key in path[:-1]:
            node=node[key]
        assert node[path[-1]]!=replacement
        node[path[-1]]=replacement
        try:
            verify_joint(other,ids,full_rate=True)
        except (TypeError,ValueError,RuntimeError,IndexError):
            invalid+=1
        else:
            raise AssertionError(path)

    for key in ('verified','withinOneGroup','fitsHostObservations','sampleSkewCalibrated',
                'absoluteEpochShared','timebaseVerified'):
        reject(('timing',key),not report['timing'][key])
    for key in ('intervalTicksA','intervalTicksB','intervalDifferenceBMinusA'):
        reject(('timing',key),report['timing'][key]+1)
    for side in ('a','b'):
        reject(('pair',side,'trace',7),1250)
        reject(('pair',side,'trace',6),(16777216<<32)|2048)
    for key in ('sourceEvents','receiverEvents'):
        for field in ('engineStopped','linkCleared','busMasterDisabled','pciRestored','buffersRetained'):
            reject((key,'dma',field),not report[key]['dma'][field])
    for key in ('sourceWindows','receiverWindows'):
        for k in range(2):
            reject((key,k,'seekBytes'),report[key][k]['seekBytes']+128)
    a,b=(report['pair'][n] for n in 'ab')
    for k,val in [(13,0),(13,b['times'][14]+1),(14,0),(14,a['path'][12]-1),
                  (14,b['times'][11]+1),(15,0),(15,551),(11,a['times'][12])]:
        reject(('pair','b','times',k),val)
    reject(('sourceEvents',),report['receiverEvents'])
    reject(('announcedUS',),a['times'][10]+1)
    print(f'Joint: {invalid} damaged handoffs, clock, slot or bus reports rejected')


if __name__=='__main__':
    main()

