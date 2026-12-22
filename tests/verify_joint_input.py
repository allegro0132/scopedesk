"""Cross-check the shared fixed-comparator model, expiries and all four slots."""
from copy import deepcopy
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_joint_input import expiry, levels, verify, validate, input_rows, match_input, receipt
from tools.verify_paired import canonical, header, HEADER, SIZE, PAGE
from tools.verify_levels import same
from tools.package_paired import metadata


def check_rejection(folder):
    from tools.inspect_joint_rejection import explain
    raw=(folder/'test-rejected.json').read_bytes()
    def inspect(data):
        return explain(data, fixture=True)
    def refuse(data, fn=inspect):
        try:
            fn(data)
        except (ValueError, KeyError, TypeError):
            return
        raise AssertionError('unexpected diagnostic acceptance')
    def encoded(change):
        return json.dumps(change, separators=(',', ':')).encode()
    check=inspect(raw)
    assert check['accepted'] is False and check['stage']=='decode' and check['counts']==[0,0]
    assert check['requestMismatch']==[] and check['expiryInspection']=='consistent expiry words'
    assert check['txActiveInput']=='0x46' and check['txMuxCommand']=='0x6000f'
    assert check['txMuxReadback'] in ('0x0','0x6000f')
    refuse(raw, explain)
    refuse(raw, lambda x: expiry(x, fixture=True))
    refuse(b'{"format":"old",'+raw[1:])
    refuse(b' '*(1048576+1))
    doc=json.loads(raw)
    for key in doc:
        refuse(encoded({k:v for k,v in doc.items() if k!=key}))
    for k,v in [('stage','ready'),('accepted',0),('accepted',True),('format',''),
                ('choice',False),('origin',-1),('holdoff',1<<32),('extra',1)]:
        refuse(encoded(dict(doc,**{k:v})))
    for key in ['choice','listener','origin','holdoff']:
        changed=inspect(encoded(dict(doc,**{key:doc[key]^1})))
        assert changed['requestMismatch'] and not changed['accepted']
    for name in 'ab':
        for bad in [-1,1<<64,False]:
            d=deepcopy(doc)
            d['evidence'][name]['words'][1]=bad
            refuse(encoded(d))
        d=deepcopy(doc)
        d['evidence'][name]['words'].pop()
        refuse(encoded(d))
    for name,idx in [('a',60),('a',61),('b',62),('b',63)]:
        d=deepcopy(doc)
        d['evidence'][name]['words'][idx]=0
        changed=inspect(encoded(d))
        assert changed['expiryInspection']!='consistent expiry words' and not changed['accepted']
    print('Rejected joint response checked without republishing a capture')


def run(folder, mixed=False, percent=0, ticks=0):
    check_rejection(folder)
    pre=2639936*percent//100 if percent else 1280000
    rejected = 0

    def reject(fn, *args):
        nonlocal rejected
        try:
            fn(*args)
        except (ValueError, KeyError, TypeError, IndexError, OverflowError, struct.error):
            rejected += 1
            return
        raise AssertionError('unexpected acceptance '+fn.__name__+' #'+str(rejected))

    def registry(source,summaries,info):
        _,_,config,_=validate(source,summaries,True)
        rows=input_rows(source,config,summaries or [])
        entry=dict(sessionID='192AB3B4-394A-4859-A7B8-C9D0E1F23456',
                   result=dict(report=config,summaries=summaries or []))
        assert receipt(entry)==(entry['sessionID'],entry['result'])
        for bad in ('',None,'../tmp',entry['sessionID'].lower(),entry['sessionID'].replace('4859','5859')):
            reject(receipt,dict(entry,sessionID=bad))
        reject(receipt,dict(entry,result=dict(entry['result'],summaries=[{}])))
        reject(receipt,dict(entry,metadata={}))
        count=config['records']
        assert rows[0]['JointChoice']==config['key'] and rows[1]['JointChoice']==0
        for i,row in enumerate(rows):
            assert row['JointPreset']==source['ab'[i]]['words'][12]
            assert row['JointExpired']==int(count<2) and row['JointMaster']==int(count==2)
            assert row.get('JointPretrigger')==(pre if percent else None)
            assert row.get('JointHoldoffTicks',0)==ticks
            assert info.get('holdoffTicks',0)==ticks and info.get('holdoffUS',0)==ticks*4//625
            assert row['JointNoCreditReason']==(28 if count<2 else 0)
            assert row['JointPages']==(0 if count<2 else 106)
            assert row['JointFrames']==row['JointPages']*13
            assert row['JointEventBytes']==info['eventBytes'][i]
            assert row['JointInputCount']==count and row['JointReady']==int(count==2)
            assert row['JointTransfers']==(summaries[i]['physicalReads'] if count==2 else 0)
        reject(input_rows,source,config,([] if summaries else [{},{}]))
        # Test session matching independently from the packet decoder. The
        # untouched model file must still be refused by the live decoder.
        class Session:
            version=info['version']
            ids=info['registryIDs']
            def __init__(self):
                self.last={'A':{},'B':{}}
                self.bound={'A':17,'B':34}
                self.cache={(n+'-'+name):source[n.lower()][k] for n in 'AB'
                            for name,k in [('front','front'),('adc-trim','trim'),('calibration','table')]}
            def log(self,name):
                assert name=='prepared'
                return dict(bindings=self.bound)
            def read(self,key):
                return self.cache[key]
            def snapshot(self,name,aligned):
                assert name=='joint-input' and aligned
                if self.last!=dict(zip('AB',rows)):
                    raise ValueError('registry mismatch')
        token=entry['sessionID']
        mock=dict(source,bindings=['0x11','0x22'],source='directDMA')
        expected=dict(info,fixture=False)
        assert match_input(Session(),entry,expected,mock,config)==token
        reject(match_input,Session(),entry,info,source,config)
        reject(match_input,Session(),entry,expected,source,config)
        reject(match_input,Session(),entry,expected,dict(mock,bindings=['0x22','0x11']),config)
        reject(match_input,Session(),entry,dict(expected,version=1),mock,config)
        reject(match_input,Session(),entry,dict(expected,registryIDs=info['registryIDs'][::-1]),mock,config)
        reject(match_input,Session(),entry,expected,mock,dict(config,waitUS=config['waitUS']+1))
        for i,n in enumerate('AB'):
            for label in ('front','calibration','adc-trim'):
                session=Session()
                session.cache[n+'-'+label]={}
                reject(match_input,session,entry,expected,mock,config)
            session=Session()
            session.last[n]['JointReady']=0
            reject(match_input,session,entry,expected,mock,config)
            session=Session()
            session.bound[n]+=1
            reject(match_input,session,entry,expected,mock,config)
            if summaries:
                damaged=deepcopy(entry)
                damaged['result']['summaries'][i]['physicalReads']+=1
                reject(match_input,Session(),damaged,expected,mock,config)

    cases = []
    for n in range(2):
        raw = (folder/f'expiry-{n}.json').read_bytes()
        report = expiry(raw, True)
        assert report.get('pretriggerPercent',0)==percent and report.get('pretriggerGroups',1280000)==pre
        assert report['expired'] and report['count'] == n and not report['waveformPages']
        assert report['eventBytes'] == report['eventMasterUS'] == [0, 0] and not report['transferOrder']
        assert report['masterWindowsUS'] == [[0, 0], [0, 0]] and 40000 <= report['waitUS'] < 50000
        for malformed in (raw+b'\n', raw+b'{}', raw[:-1], raw.replace(b'fixture', b'directDMA')):
            reject(expiry, malformed, True)
        reject(expiry, raw, False)
        registry(json.loads(raw),None,report)
        cases.append((json.loads(raw), None))

    path = folder/'input-AB.pxjoint'
    raw = path.read_bytes()
    assert len(raw) == SIZE
    doc = header(raw[:HEADER], fixed=True)
    reject(header, raw[:HEADER])
    reject(verify, BytesIO(raw), False)
    keep, details = [], {}
    report = verify(BytesIO(raw), True, retain=keep, context=details)
    registry(doc['source'],doc['summaries'],report)
    assert report['count'] == 2 and not report['expired'] and report['waveformPages'] == 212
    assert report['eventBytes'] == [80, 64] and report['transferOrder'] == ['B', 'A']
    assert report.get('pretriggerPercent',0)==percent and report.get('pretriggerGroups',1280000)==pre
    assert report.get('posttriggerGroups',1359936)==2639936-pre
    assert report['intervalDeltaTicks'] == 0 and report['equalSpacing']
    assert min(report['spacingTicks'])>=ticks
    expected=('A1',1,False) if mixed else ('A0',0,True)
    assert (report['triggerInput'],report['levelMV'],report['rising'])==expected
    assert not report['relativeDelayVerified'] and not report['timebaseVerified']
    assert len(keep) == 4 and all(len(s) == 8*2639936 for s in keep)
    for i, summary in enumerate(report['summaries']):
        assert summary['dataSHA256'] == [sha256(s).hexdigest() for s in keep[2*i:2*i+2]]
        assert not summary['deltas'] and summary['anchors'] == 2 and summary['seams'] == 1374
    values = levels(report, details, keep)
    assert same(json.loads((folder/'fixed-levels.json').read_bytes()), values)
    if mixed:
        assert values[0]['rangesMV']==[1000,50] and values[1]['rangesMV']==[5000,50000]
        assert values[0]['bandwidthMHz']==[300,175] and values[1]['bandwidthMHz']==[20,300]
        assert values[0]['impedanceOhms']==[1000000,50] and values[1]['impedanceOhms']==[50,1000000]
        assert values[0]['requestedOffsetMV']==[-62.5,1.5625] and values[1]['requestedOffsetMV']==[0,-3125]
        assert values[0]['comparator']['requestedHysteresisMV']==2.5 and 'comparator' not in values[1]
        assert report['listenerFront']['rangesMV']==[5000,50000] and report['listenerFront']['bandsMHz']==[20,300]
    else:
        assert values[0]['impedanceOhms'] == [50, 1000000] and values[0]['coupling'] == ['AC', 'DC']
        assert values[0]['requestedOffsetMV']==[-62.5,93.75] and values[1]['requestedOffsetMV']==[6.25,-3.125]
        assert values[1]['coupling']==['DC','AC'] and values[1]['impedanceOhms']==[1000000,50]
        assert values[1]['bandwidthMHz']==[175,175] and report['listenerFront']['listenerKey']>>26==2
        assert values[0]['bandwidthMHz'] == [500, 300] and 'comparator' not in values[1]
    index = metadata(path, raw, report, keep, fixed_levels=values)
    assert index['paired'].get('holdoffTicks',0)==ticks
    assert index['sourceKind'] == 'jointInputFixture' and index['analogTrigger']['requestedBandwidthMHz'] == (175 if mixed else 500)
    assert index['analogTrigger']['requestedRangeMV']==(50 if mixed else 1000)
    assert not {'offsetStepScale', 'internalSteps'} & index.keys()
    reject(levels, report, details, keep[::-1])
    cases.append((doc['source'], doc['summaries']))
    for n, (src, summaries) in enumerate(cases):
        for label,word in [('a',0),('a',32),('b',0)]:
            for h in range(6):
                wrong=deepcopy(src)
                w=wrong[label]['words']
                if (w[word]>>48)&15==h:
                    continue
                w[word]=(w[word]&~(15<<48))|(h<<48)
                reject(validate,wrong,summaries,True)
        for other,groups in enumerate((1280000,659984,1319968,1979952)):
            if other*25==percent:
                continue
            wrong=deepcopy(src)
            for card in ('b','a'):
                w=wrong[card]['words']
                tag=0x5160f108+(n!=2)+(other<<8)
                w[0]=tag<<32 | (w[0]&0xffffffff)
                after=2639936-groups
                w[5:9]=[groups//8,after//8+9,groups,after]
                reject(validate,wrong,summaries,True)
            if n==2:
                w=wrong['a']['words']
                w[32]=(0x5160f103+(other<<8))<<32 | (w[32]&0xffffffff)
                reject(validate,wrong,summaries,True)
        x,y=src['a']['words'],src['b']['words']
        assert x[62]==0 and x[63]==0x0006000f00200148
        assert x[56]==(0x0006000f00000046 if percent==25 or n==1 else 0x46)
        for index,bit in [(56,1),(56,32),(62,0),(62,32),(63,0),(63,32),(64,0)]:
            wrong=deepcopy(src)
            w=wrong['a']['words']
            w[index]^=1<<bit
            if n==2 and index==56:
                w[46]=w[56]
            reject(validate,wrong,summaries,True)
        if n<2:
            assert x[52]<=y[66]<=y[67]<=y[62]<=y[63]<=y[77]<=x[60]<=x[20]<=x[21]<=y[78]
            assert 1<=x[61]<=80
            for card, index, value in [('a',60,y[77]-1),('a',60,x[20]+1),('a',61,0),('a',61,81),
                    ('b',62,y[67]-1),('b',62,y[63]+1),('b',63,y[77]+1),('b',63,0)]:
                wrong=deepcopy(src)
                wrong[card]['words'][index]=value
                reject(validate,wrong,summaries,True)
        else:
            assert not (x[60] or x[61] or y[62] or y[63])
        reject(validate, src, summaries, False)
        reject(validate, dict(src, a=src['b'], b=src['a']), summaries, True)
        reject(validate, dict(src, b=cases[(n+1) % 3][0]['b']), summaries, True)
        reject(validate, dict(src, bindings=['0x1', '0x2']), summaries, True)
        reject(validate, src, cases[(2 if n < 2 else 0)][1], True)
        for name in 'ab':
            bad = deepcopy(src)
            other = src['b' if name == 'a' else 'a']
            for field in ('table', 'trim', 'front'):
                bad[name][field] = other[field]
                reject(validate, bad, summaries, True)
                bad[name][field] = src[name][field]
            w = bad[name]['words']
            if name=='b' and w[12]>>26:
                load=w[12]>>26
                active=0xc03^load
                assert active==(w[44]&0xffffffff)==(w[69]&0xffffffff)==((w[87]>>16)&65535)
                assert w[87]>>48==0xc03
                for j,shift in ((44,0),(69,0),(87,16),(87,48),(143,0)):
                    w[j]^=load<<shift
                    reject(validate, bad, summaries, True)
                    w[j]^=load<<shift
            for j, old in enumerate(w):
                if old == (1 << 64)-1:
                    continue
                w[j] = (1 << 64)-1
                try:
                    reject(validate, bad, summaries, True)
                except AssertionError as err:
                    raise AssertionError((n, name, j, old)) from err
                w[j] = old
            for value in (-1, True, 1 << 64, 0.0):
                w[11] = value
                reject(validate, bad, summaries, True)
                w[11] = n
    for pos in (0, 9, 44, HEADER-1, HEADER+17, HEADER+PAGE-1):
        bad = bytearray(raw[:HEADER+PAGE])
        bad[pos] ^= 1
        reject(verify, BytesIO(bad), True)
    reject(verify, BytesIO(raw[:HEADER]+raw[HEADER+106*PAGE:HEADER+107*PAGE]), True)
    assert canonical(doc) == raw[48:48+int.from_bytes(raw[8:16], 'little')]
    print(f'Shared input: 2 no-DMA expiries, 4 slots, 8 independent ADC columns, {rejected} rejections')


if __name__ == '__main__':
    assert sys.argv[2:] in ([],['--mixed'],['--pre25'],['--pre50'],['--pre75'],['--hold'])
    if sys.argv[-1]=='--hold':
        run(Path(sys.argv[1]),True,50,3125000)
    else:
        run(Path(sys.argv[1]),len(sys.argv)>2,int(sys.argv[2][5:]) if sys.argv[-1].startswith('--pre') else 0)
