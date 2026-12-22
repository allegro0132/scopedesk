"""Rebuild Swift fixtures, including corruptions with recomputed checksums."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
from struct import pack_into
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from types import SimpleNamespace
from uuid import uuid4
from tools.verify_duo import encoded,verify,inspect_folder,receipt_path
from tools.verify_ring import HEADER,FRAME,inspect,LIMITS,PERIOD_NS
from tools.probe_response import evaluate as square_check


def conditioned_folder(source,folder,reject):
    """Use the real numeric images only to compute expectations for a virtual pair."""
    from tools.verify_calibration import validate
    from tools.verify_manual import centers

    archive=Path('build/verified-v105')
    if not archive.is_dir():
        return
    manifest=folder/'AB.pxduo'
    m=json.loads((source/manifest.name).read_bytes())
    version=m['probeVersion']
    ids=m['registryIDs']
    words=[x['binding'] for x in m['fronts']]
    prepared=dict(zip('AB',words))
    probes=[dict(Recheck=2,AnalogRangeMV=10000,AnalogBandwidthMHz=mhz) for mhz in (175,300)]
    snapshots={'bindings':words,'before':dict(cards=[dict(probe=p) for p in probes])}
    cache={'host-front-b':snapshots['before']}
    p=SimpleNamespace(version=version,ids=ids,last=dict(zip('AB',probes)),read=cache.__getitem__,
                      log=lambda _:dict(bindings=prepared))
    members=[]
    for i,k in enumerate('AB'):
        path=folder/(k+'.pxstream')
        raw=(source/path.name).read_bytes()
        r=inspect(source/path.name,True,paired=True,turns=[])[0]
        assert r['origin']=='fixture'
        d=json.loads((archive/f'v105-{k}-calibration.json').read_bytes())
        cal=validate(d,k,d['registryID'],105)
        d.update(registryID=ids[i],version=version)
        cache[k+'-calibration']=d
        cache[k+'-adc-trim']=dict(board=k,fixture=True)
        cache[k+'-front']=dict(board=k,fixture=True,bandMHz=probes[i]['AnalogBandwidthMHz'])
        snapshots[k+'-front']=dict(binding=words[i],table=d,trim=cache[k+'-adc-trim'],front=cache[k+'-front'])
        offsets,caps,n,wait=centers(cal,10000,probes[i]['AnalogBandwidthMHz'])
        f=r['front']
        assert f['fields']['RingFrontWaitUS']==wait and f['fields']['RingFrontCommands']==n
        f.update(tableSHA256=d['sha256'])
        f['fields'].update(RingFrontOffset0=offsets[0],RingFrontOffset1=offsets[1],
                           RingFrontCap0=caps[0],RingFrontCap1=caps[1])
        members.append((path,r,raw))
    def write(i,r):
        path,_,raw=members[i]
        content=encoded(r)
        path.write_bytes((raw[:8]+len(content).to_bytes(8,'little')+
                          sha256(content).digest()+content).ljust(HEADER,b'\0')+raw[HEADER:])
        m['reportSHA256'][i]=sha256(content).hexdigest()
        m['fronts'][i]=r.get('front')
        manifest.write_bytes(encoded(m))
    for i,(_,r,_) in enumerate(members):
        write(i,r)
    ok=verify(manifest,fixture=True)
    fields=[ok['cards'][k]['fields'] for k in 'AB']
    for i,k in enumerate('AB'):
        snapshots[k+'-commit']=[0x51600000+version-5,int(ids[i],16),1,4,fields[i]['StreamStable']]
    for j,label in enumerate(['after','first-closed','closed']):
        snapshots[label]=dict(cards=[dict(probe=dict(probes[i],**dict(fields[i],RingClosed=int(i<j)))) for i in range(2)])
    for stem,value in snapshots.items():
        (folder/(stem+'.json')).write_bytes(encoded(value))
    token=str(uuid4()).upper()
    receipt=dict(applicationVersion=version,transport='inProcess',action='duo-front',card='AB',
                 file='/local/Library/Application Support/ScopeDesk/SD200/'+token+'/AB.pxduo',
                 sessionID=token,sections=['A','B'],pagesPerSection=1,index=m)
    receipt_path(receipt,version,False)
    reject(lambda:receipt_path(dict(receipt,action='duo'),version,False))
    reject(lambda:receipt_path(dict(receipt,applicationVersion=120),120,False))
    def audit():
        return inspect_folder(folder,p,receipt,fixture=True)
    assert audit()['index']==m
    for i,k in enumerate('AB'):
        _,original,_=members[i]
        for tag in ('Offset0','Offset1','Cap0','Cap1','Returned','Key','Commands','IdleChecks'):
            delta=deepcopy(original)
            delta['front']['fields']['RingFront'+tag]^=1
            write(i,delta)
            reject(audit)
        for changes in (dict(binding=words[1-i]),dict(binding=115+i),
                        dict(tableSHA256=members[1-i][1]['front']['tableSHA256'])):
            delta=deepcopy(original)
            delta['front'].update(changes)
            write(i,delta)
            reject(audit)
        write(i,original)
        file=folder/(k+'-front.json')
        expected=snapshots[k+'-front']
        for field in expected:
            file.write_bytes(encoded(dict(expected,**{field:None})))
            reject(audit)
        file.write_bytes(encoded(expected))
    assert audit()['index']==m


def main(root):
    n=0
    def reject(call):
        nonlocal n
        try:
            call()
        except ValueError:
            n+=1
            return
        raise AssertionError('accepted invalid input')

    with TemporaryDirectory() as d:
        conditioned_folder(root/'short',Path(d),reject)
    for t in [4,10,16,20,30,40,45,60,120,150,180,300,900]:
        name=f'time{t}'
        source=root/name
        info=verify(source/'AB.pxduo',fixture=True)
        assert info['index']['requestedSeconds']==t and info['index']['stoppedEarly']
        assert info['index']['divisor']==PERIOD_NS[t]*5//4
        pulse=square_check(source/'AB.pxduo',fixture=True)
        assert pulse['source']=='fixture' and not pulse['synchronized']
        assert not pulse['physicalChannelsVerified'] and not pulse['calibrated']
        for card in 'AB':
            raw=pulse['cards'][card]
            assert raw['groups']==4*3840 and len(raw['lanes'])==4
            assert raw['retainedSHA256']==info['cards'][card]['retainedSHA256']
            assert raw['nominalPeriodGroups']==1000000//PERIOD_NS[t]
            reject(lambda:square_check(source/f'{card}.pxstream',fixture=True))
        reject(lambda:square_check(source/'AB.pxduo'))
        for board in 'AB':
            fields=info['cards'][board]['fields']
            assert fields['StreamDivisor']==info['index']['divisor'] and fields['RingLimit']==LIMITS[t]
            assert fields['RingTickets']==5 and fields['StreamCompleted']==4
        with TemporaryDirectory() as d:
            folder=Path(d)
            dest=folder/'AB.pxduo'
            for member in ['A.pxstream','B.pxstream']:
                (folder/member).write_bytes((source/member).read_bytes())
            for value in [0,None,8,4,10,12,20,30,45,150,180,900,301,'300',True,300 if t!=300 else 120]:
                if value==t:
                    continue
                m=dict(info['index'],requestedSeconds=value)
                if value is None:
                    del m['requestedSeconds']
                dest.write_bytes(encoded(m))
                reject(lambda:verify(dest,fixture=True))
            dest.write_bytes(encoded(info['index']))
            # Same number of windows and a valid member, different duration.
            for other in ['time4','time10','time16','time30','time40','time60','time120','time20','time150','time300','time45','time180','time900']:
                if other==name:
                    continue
                (folder/'B.pxstream').write_bytes((root/other/'B.pxstream').read_bytes())
                reject(lambda:verify(dest,fixture=True))
    for trial,count in [('front',1042),('short',4),('loads',1042),('brief',4),('complete',1042),('stop',4)]:
        index=root/trial/'AB.pxduo'
        result=verify(index,fixture=True)
        t=result['index']['timing']
        assert result['codeCount']==count*3840*8
        assert result['cards']['A']['retainedSHA256']!=result['cards']['B']['retainedSHA256']
        assert t['windowsPerCard']==count and t['minIdleUS']>0
        assert result['cards']['A']['fields']['RingTickets']==count+1
        if trial in ('front','short','loads','brief'):
            assert len(result['index']['fronts'])==2
            for i,k in enumerate('AB'):
                assert result['cards'][k]['fields']['RingSource']==4
                assert result['cards'][k]['front']['filterMHz']==[175,300][i]
                assert result['index']['fronts'][i]['binding']==0x711+i
                if trial in ('loads','brief'):
                    path=result['cards'][k]['front']
                    assert path['rangeMV']==[1000,2000][i]
                    assert path['coupling']==[['AC','DC'],['DC','AC']][i]
                    assert path['impedanceOhms']==[[50,1000000],[1000000,50]][i]
                    assert path['bandwidthMHz']==[[175,175],[300,500]][i]
                    assert path['positionSteps']==[[-2,1],[3,-4]][i]
                    assert path['requestedOffsetMV']==[[-62.5,31.25],[187.5,-250.0]][i]
            reject(lambda:verify(index,fixture=True,tables=[bytes(16384)]*2))
        else:
            assert 'fronts' not in result['index']
        reject(lambda:verify(index))
        reject(lambda:inspect(index.parent/'A.pxstream',fixture=True))

    with TemporaryDirectory() as d:
        folder=Path(d)
        for p in ['A.pxstream','AB.pxduo']:
            (folder/p).write_bytes((index.parent/p).read_bytes())
        dest=folder/'AB.pxduo'
        b=folder/'B.pxstream'
        raw=(index.parent/b.name).read_bytes()
        b.write_bytes(raw)
        m=json.loads(dest.read_bytes())
        report=json.loads(raw[48:HEADER].rstrip(b'\0'))
        token=str(uuid4()).upper()
        path=Path('/offline/Library/Application Support/ScopeDesk/SD200')/token/'AB.pxduo'
        version=m['probeVersion']
        receipt=dict(applicationVersion=version,transport='inProcess',action='duo',card='AB',
                     sessionID=token,file=str(path),sections=['A','B'],pagesPerSection=1,index=m)
        assert receipt_path(receipt,version,False)==path
        for bad_key,v in [('file',str(path.parent/'A.pxstream')),('action','joint'),
                          ('sessionID',str(uuid4()).upper()),('applicationVersion',version+1),
                          ('pagesPerSection',33),('sections',['A','A'])]:
            reject(lambda:receipt_path(dict(receipt,**{bad_key:v}),version,False))
        before={'cards':[{'probe':{'Recheck':2}} for _ in 'AB']}
        p=SimpleNamespace(ids=m['registryIDs'],last={n:{'Recheck':2} for n in 'AB'},
                          read=lambda _:before,version=version,
                          log=lambda _:{'bindings':{'A':100,'B':101}})
        expected={'before':before,'bindings':[100,101]}
        fields=[result['cards'][k]['fields'] for k in 'AB']
        for i,c in enumerate('AB'):
            expected[c+'-commit']=[0x51600000+version-5,int(p.ids[i],16),1,4,fields[i]['StreamStable']]
        for i,name in enumerate(['after','first-closed','closed']):
            expected[name]={'cards':[{'probe':dict(f,Recheck=2,RingClosed=int(j<i))} for j,f in enumerate(fields)]}
        for name,document in expected.items():
            (folder/(name+'.json')).write_bytes(encoded(document))
        assert inspect_folder(folder,p,receipt,fixture=True)['pagesPerCard']==1
        for name,document in expected.items():
            file=folder/(name+'.json')
            changed=deepcopy(document)
            if isinstance(changed,list):changed[0]+=1
            else:changed['cards'][0]['probe']['RingClosed']=3
            file.write_bytes(encoded(changed))
            reject(lambda:inspect_folder(folder,p,receipt,fixture=True))
            file.write_bytes(encoded(document))
        def bad():
            reject(lambda:verify(dest,fixture=True))
        for key in m:
            sample=deepcopy(m)
            del sample[key]
            dest.write_bytes(encoded(sample))
            bad()
        for key in m['timing']:
            sample=deepcopy(m)
            sample['timing'][key]=True
            dest.write_bytes(encoded(sample))
            bad()
        dest.write_bytes(encoded(m)+b'\n')
        bad()
        dest.write_bytes(encoded(m))
        for data in [raw[:-1],raw+b'x',raw[0:HEADER]+raw[HEADER+FRAME:]]:
            b.write_bytes(data)
            bad()
        def replace(r,data):
            doc=deepcopy(m)
            r['sha256']=sha256(data).hexdigest()
            doc['frameSHA256'][1]=r['sha256']
            doc['reportSHA256'][1]=sha256(encoded(r)).hexdigest()
            content=encoded(r)
            b.write_bytes((raw[:8]+len(content).to_bytes(8,'little')+
                           sha256(content).digest()+content).ljust(HEADER,b'\0')+data)
            dest.write_bytes(encoded(doc))
            bad()
        for k,v in [('unexpected',1),('probeVersion',999),('card','A'),('physicalChannelsVerified',True),
                    ('referenceSource','PFI'),('timebaseVerified',True),('calibrated',True)]:
            replace(dict(report,**{k:v}),raw[HEADER:])
        for delta in [-2300,9000]:
            x=deepcopy(report)
            data=bytearray(raw[HEADER:])
            for k in x['pairedArm']:
                x['pairedArm'][k]+=delta
            for i in range(count):
                pack_into('<QQ',data,FRAME*i+48,x['pairedArm']['beginUS'],x['pairedArm']['endUS'])
            replace(x,data)
        for ofs in (0,4,8,12,24,40,44,48,56,72,96,168,232,320,FRAME-8):
            data=bytearray(raw[HEADER:])
            data[FRAME+ofs+(3 if ofs in (8,24) else 0)]^=128 if ofs in (8,24,96,168) else 1
            replace(deepcopy(report),data)
        # Members must be real local files, even when the target has identical bytes.
        b.unlink()
        b.symlink_to((index.parent/b.name).resolve())
        dest.write_bytes(encoded(m))
        bad()
    print(f'Independent dual-stream validation checked fourteen durations and rejected {n} invalid pairs')


if __name__=='__main__':
    main(Path(sys.argv[1]))
