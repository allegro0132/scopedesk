"""Verify unforced PXI_Trig0 records and the separate no-DMA expiries."""
from copy import deepcopy
from io import BytesIO
import json
from pathlib import Path
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_joint_input import expiry, input_rows, levels, validate, verify
from tools.verify_levels import same
from tools.verify_paired import canonical, HEADER
from tools.verify_trigger_list import expected
from tools import package_paired as pack


def run(root,slots=4,audit=None,extended=False):
    size,magic,percent,delay={4:(160,b'SD200J04',50,2500),
                              8:(192,b'SD200J07',25,5000),
                              16:(248,b'SD200J08',75,0)}[slots]
    if extended:
        assert slots==16
        delay=10000
    end=134+5*slots
    interval_count=slots*(slots-1)//2
    file=root/'AB.pxjoint'
    retained=[]
    context={}
    with file.open('rb') as stream:
        info=verify(stream, True, retain=retained, context=context)
    assert info['recordsPerCard']==info['target']==info['count']==slots
    assert info['eventBytes']==[40*slots,32*slots] and info['waveformPages']==106*slots
    assert info['transferOrder']==['B','A'] and info['calibrated'] is False
    assert len(info['intervals'])==interval_count and info['equalSpacing'] is True
    assert len(retained)==2*slots and sum(map(len,retained))==42238976*slots
    scales=levels(info,context,retained)
    assert same(json.loads((root/'fixed-levels.json').read_bytes()),scales)
    if audit is not None:
        # Even the index for a 16-record pair can exceed 64 KiB before
        # the 48 CSV parts, because each card has its own calibration.
        data=pack.read(audit,pack.index_limit(info))
        meta=json.loads(data,object_pairs_hook=pack.unique)
        assert meta.pop("parts")==[]
        checked=pack.metadata(file,file.read_bytes(),info,retained,fixed_levels=scales)
        pack.match(meta,checked,"fixed pair")
        assert "internalSteps" not in meta and "offsetStepScale" not in meta
    del retained
    assert len(expected(file,True))==2*slots
    with file.open('rb') as stream:
        raw=stream.read(HEADER)
    assert raw[:8]==magic
    source=context['source']
    summaries=info['summaries']
    tests=0

    def must_fail(call,*args):
        nonlocal tests
        try:
            call(*args)
        except ValueError:
            tests+=1
        else:
            raise AssertionError(('incorrectly accepted',call.__name__,tests))

    for other in b'12345678':
        if other==magic[-1]:continue
        must_fail(verify, BytesIO(raw[:7]+bytes([other])+raw[8:]), True)
    must_fail(validate,source,summaries,False)
    must_fail(validate,source,None,True)
    for i in range(slots+1):
        if i==slots:
            sample=source
            receipts=summaries
        else:
            payload=(root/f'expiry-{i}.json').read_bytes()
            sample=json.loads(payload)
            expired=expiry(payload,True)
            assert canonical(sample)==payload
            assert expired['target']==slots and expired['count']==i and expired['expired']
            assert expired['transferOrder']==[] and expired['eventBytes']==[0,0] and expired['waveformPages']==0
            assert expired['masterWindowsUS']==[[0,0],[0,0]]
            must_fail(expiry,payload,False)
            must_fail(expiry,payload+b'\n',True)
            must_fail(validate,sample,summaries,True)
            receipts=None
        report,positions,config,unused=validate(sample,receipts,True)
        assert report['pretriggerPercent']==percent and report.get('holdoffTicks',0)*4==delay*625
        assert config['fields']['InputTarget']==slots
        if extended:
            assert report['edgeWaitLimitUS']==config['fields']['InputDeadlineUS']==200000
            assert report['edgePollIntervalUS']==2500 and report['listenerLimitUS']==260000
        else:
            assert 'edgeWaitLimitUS' not in report and 'InputDeadlineUS' not in config['fields']
        assert [len(member) for member in positions]==([slots]*2 if i==slots else [0,0])
        rows=input_rows(sample,config,receipts or [])
        for j,row in enumerate(rows):
            assert row.get('JointDeadlineUS')==(200000 if extended else None)
            assert row['JointInputTarget']==slots and row['JointInputCount']==i
            assert row['JointMaster']==row['JointReady']==int(i==slots)
            assert row['JointExpired']==int(i!=slots)
            assert row['JointNoCreditReason']==(0 if i==slots else 28)
            assert row['JointPages']==(slots*53 if i==slots else 0)
            assert row['JointEventBytes']==([40*slots,32*slots][j] if i==slots else 0)
            assert row['JointFrames']==(slots*689 if i==slots else 0)
        for name in 'ab':
            for n in [*range(16),*range(end,size),24,25,26,27,28,29,31,32,33,39,40,41,43,46,
                      48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69,70,
                      71,72,73,74,75,76,77,78,79,80,81,82,87,88,89,90,91,92,93,94,95]:
                bad=deepcopy(sample)
                bad[name]['words'][n]^=(1<<64)-1
                must_fail(validate,bad,receipts,True)
            for n in range(96,end) if not i==slots else [96,97,112,118,126,end-2,end-1]:
                bad=deepcopy(sample)
                bad[name]['words'][n]^=(1<<64)-1
                must_fail(validate,bad,receipts,True)
        for bit in [32,36,40,48,50,57,58]:
            bad=deepcopy(sample)
            for member in 'ab':
                bad[member]['words'][0]^=1<<bit
            must_fail(validate,bad,receipts,True)
        if extended:
            for k,mask in [(32,1<<57),(40,1<<48),(40,1<<61)]:
                bad=deepcopy(sample)
                bad['a']['words'][k]^=mask
                must_fail(validate,bad,receipts,True)
            if i<slots:
                bad=deepcopy(sample)
                bad['b']['words'][40]=9*268435456
                must_fail(validate,bad,receipts,True)
        for channel in 'ab':
            bad=deepcopy(sample)
            bad[channel]['words']=bad[channel]['words'][:144]
            must_fail(validate,bad,receipts,True)
    # Refuse adjacent depths, an older version carrying a new signature,
    # reordering, wrong count and ambiguous B transition boundaries.
    for name in 'ab':
        for count in [2,4,8,16]:
            if count==slots:continue
            bad=deepcopy(source)
            bad[name]['words'][11]=count
            must_fail(validate,bad,summaries,True)
        if slots>4:
            bad=deepcopy(source)
            bad[name]['table']['version']=264
            must_fail(validate,bad,summaries,True)
        for k in range(128,128+(5 if name=='a' else 4)*slots):
            bad=deepcopy(source)
            bad[name]['words'][k]^=1<<61
            must_fail(validate,bad,summaries,True)
        for j in range(slots):
            bad=deepcopy(source)
            w=bad[name]['words']
            k=128+j*(5 if name=='a' else 4)
            w[k],w[k+1]=w[k+1],w[k]
            must_fail(validate,bad,summaries,True)
    for i in range(end+2*slots-4,size):
        bad=deepcopy(source)
        bad['b']['words'][i]=1
        must_fail(validate,bad,summaries,True)
    # All adjacent intervals can agree within a tick yet a
    # nonadjacent comparison can still fail. Preserve both outer edges.
    for delta in ((0,2,0,0),(0,-1,1,0),(0,1,2,1)):
        bad=deepcopy(source)
        for n,shift in enumerate(delta):
            for k in (1,2,3):
                bad['b']['words'][128+4*n+k]+=shift
        must_fail(validate,bad,summaries,True)
    print(f'{slots} shared inputs: {tests} rejected reports, all partial counts, {interval_count} spacings, {21119488*slots} codes')


if __name__=='__main__':
    if not __debug__ or len(sys.argv) not in (2,3,4,5) or (len(sys.argv)==5 and sys.argv[4]!="--extended"):
        sys.exit('expected a fixture directory')
    run(Path(sys.argv[1]),int(sys.argv[2]) if len(sys.argv)>=3 else 4,Path(sys.argv[3]) if len(sys.argv)>=4 else None,len(sys.argv)==5)
