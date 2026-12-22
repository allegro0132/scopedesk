"""Check signed-host CLI output using only private, synthetic streams."""
from copy import deepcopy
from pathlib import Path
from subprocess import run, PIPE
from tempfile import TemporaryDirectory
import json
import shutil
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_stream_levels import read, evidence, encoded, same
from tools.package_duo import front_evidence


def main(host,root):
    if not __debug__:
        raise SystemExit('assertions required')
    points=bad=0
    def invoke(path):
        return run([host,'stream-levels',path],stdout=PIPE,stderr=PIPE)
    def reject(path,valid_raw=False):
        nonlocal bad
        if not valid_raw:
            try:
                evidence(path,True)
            except (OSError,ValueError,KeyError,TypeError):
                pass
            else:
                raise AssertionError('invalid evidence accepted')
        try:
            read(path,True)
        except (OSError,ValueError,KeyError,TypeError):
            pass
        else:
            raise AssertionError(f'Python accepted alteration {bad}')
        result=invoke(path)
        assert result.returncode and not result.stdout
        bad+=1
    names=['conditioned-4','conditioned-16','held-4','held-5','held-16','ac1-4','ac2-16','ac3-4','load1-16','load2-4','load3-16','short','front','brief','loads','time4','time16','time30','time120','time20','time150','time300','time45','time180','time900','split-4','split-16']
    for name in names+[f'changes-{i}' for i in range(1,13)]:
        if sys.argv[-1]=='--singles' and name in ('short','front','brief','loads','time4','time16','time30','time120','time20','time150','time300','time45','time180','time900'):
            continue
        directory=root/name
        source=directory/('AB.pxduo' if name in ('short','front','brief','loads','time4','time16','time30','time120','time20','time150','time300','time45','time180','time900') else 'A.pxstream')
        truth=evidence(source,True)
        supported=truth[0]['divisor'] in (750,1250,6250) or source.suffix=='.pxstream'
        if name.startswith('changes-'):
            i=int(name.split('-')[1])-1
            assert len(truth)==1 and truth[0]['round']==i+1
            assert truth[0]['divisor']==[500,1250,500,500,2500,2500,1250,5000,5000,12500,12500,1250][i]
            assert truth[0]['unit']=='mV-est' and truth[0]['impedanceOhms']==[50,1000000]
            assert truth[0]['coupling']==['AC','DC'] and truth[0]['bandwidthMHz']==[500,300]
        if name=='held-5':
            assert len(truth)==1 and truth[0]['divisor']==500 and truth[0]['unit']=='mV-est'
        if not supported:
            assert all(v['streamInputLayout']=='unknown' and 'scales' not in v and
                       'lanes' not in v and 'unit' not in v for v in truth)
            reject(source,valid_raw=True)
            assert not Path(str(source)+'.levels').exists()
        for v in (truth if supported else []):
            assert [x['columns'] for x in v['scales']]==[[0,2],[1,3]]
            assert [x['input'] for x in v['lanes']]==[0,1,0,1]
        if source.suffix=='.pxduo':
            index=json.loads(source.read_bytes())
            kept=front_evidence(source,index,fixture=True)
            assert set(kept)=={'A-front.json','B-front.json'} | ({'stream-levels.json'} if supported else set())
            if supported:
                assert same(json.loads(kept['stream-levels.json']),truth)
            assert all(kept[k+'-front.json']==(directory/(k+'-front.json')).read_bytes() for k in 'AB')
            if name=='short':
                with TemporaryDirectory(dir=root) as temp:
                    tmp=Path(temp)
                    pair=tmp/source.name
                    for f in ['A.pxstream','B.pxstream',source.name]:
                        shutil.copyfile(directory/f,tmp/f)
                    assert front_evidence(pair,index,fixture=True)=={}
                    def reject_archive():
                        try:
                            front_evidence(pair,index,fixture=True)
                        except (ValueError,OSError):
                            return
                        raise AssertionError('partial or substituted calibration exported')
                    shutil.copyfile(directory/'A-front.json',tmp/'A-front.json')
                    reject_archive()
                    (tmp/'B-front.json').symlink_to((directory/'B-front.json').resolve())
                    reject_archive()
                    (tmp/'B-front.json').unlink()
                    shutil.copyfile(directory/'A-front.json',tmp/'B-front.json')
                    reject_archive()
                    shutil.copyfile(directory/'B-front.json',tmp/'B-front.json')
                    index['frameSHA256'][1]='0'*64
                    reject_archive()
        if supported:
            result=invoke(source)
            assert not result.returncode,result.stderr
            assert same(read(source,True),truth)
            assert same(json.loads(result.stdout),truth)
            assert same(json.loads(Path(str(source)+'.levels').read_bytes()),truth)
        if name in ('brief','loads','time4','time16','time30','time120','time20','time150','time300','time45','time180','time900'):
            assert [r['card'] for r in truth]==['A','B']
            assert [r['rangeMV'] for r in truth]==[1000,2000]
            assert [r['impedanceOhms'] for r in truth]==[[50,1000000],[1000000,50]]
            if name in ('time30','time120'):
                assert [r['rangesMV'] for r in truth]==[[1000,50000],[2000,100]]
                assert [r['bandsMHz'] for r in truth]==[[175,20],[300,175]]
                assert [r['bandwidthMHz'] for r in truth]==[[175,20],[300,175]]
            else:
                assert [r['bandwidthMHz'] for r in truth]==[[175,175],[300,500]]
            assert [r['coupling'] for r in truth]==[['AC','DC'],['DC','AC']]
            assert truth[0]['tableSHA256']!=truth[1]['tableSHA256']
        elif name.startswith('split'):
            assert len(truth)==1
            item=truth[0]
            assert item['rangesMV']==([50000,2000] if name=='split-4' else [50,5000])
            assert item['bandsMHz']==([20,300] if name=='split-4' else [300,175])
            assert item['bandwidthMHz']==([20,500] if name=='split-4' else [500,175])
            if supported: assert item['scales'][0]['mvPerCode']!=item['scales'][1]['mvPerCode']
        elif name.startswith('load'):
            term=int(name[4])
            assert truth[0]['impedanceOhms']==([50,1000000],[1000000,50],[50,50])[term-1]
            assert truth[0]['bandwidthMHz']==([500,300],[20,20],[500,500])[term-1]
            assert truth[0].get('coupling')==(['AC','DC'],['AC','AC'],None)[term-1]
            for lane in truth[0].get('scales',[]):
                if term&(1<<lane['input']):
                    assert lane['mvPerCode']*1024>truth[0]['rangeMV']*1.19
        if name.startswith('ac'):
            mask=int(name[2])
            assert truth[0]['coupling']==['AC' if mask & (1<<k) else 'DC' for k in range(2)]
        if supported: points+=sum(4*r['groups'] for r in truth)
        try:
            evidence(source)
        except ValueError:
            pass
        else:
            raise AssertionError('model accepted as hardware')
        if name not in ('held-4','held-5','short','brief','ac3-4','load1-16','load2-4','load3-16'):
            continue
        with TemporaryDirectory(dir=root) as temporary:
            folder=Path(temporary)
            for f in directory.iterdir():
                if f.suffix in ('.json','.pxstream','.pxduo'):
                    shutil.copyfile(f,folder/f.name)
            example=folder/source.name
            if name in ('short','brief'):
                b=folder/'B-front.json'
                original=b.read_bytes()
                b.write_bytes((folder/'A-front.json').read_bytes())
                reject(example)
                b.write_bytes(original)
                reject(folder/'B.pxstream')
                b.unlink()
                reject(example)
                continue
            if name=='held-5':
                # Reseal corrupt metadata so each decoder has to inspect the
                # two commands, restore, completion flags and final readback.
                import hashlib
                with example.open('r+b') as f:
                    assert f.read(8)==b'SD200R01'
                    size=int.from_bytes(f.read(8),'little')
                    f.seek(48)
                    item=json.loads(f.read(size))
                    for word in (11,12,13):
                        for bit in (0,4,8,25,31,32,40,57,63):
                            x=deepcopy(item)
                            x['trace'][word]^=1<<bit
                            payload=encoded(x)
                            hdr=b'SD200R01'+len(payload).to_bytes(8,'little')+hashlib.sha256(payload).digest()+payload
                            assert len(hdr)<=16384
                            f.seek(0)
                            f.write(hdr.ljust(16384,b'\0'))
                            f.flush()
                            reject(example)
                continue
            if name=='ac3-4' or name.startswith('load'):
                import hashlib
                with example.open('r+b') as f:
                    assert f.read(8)==b'SD200R01'
                    size=int.from_bytes(f.read(8),'little')
                    f.seek(48)
                    item=json.loads(f.read(size))
                    flips=[('RingFrontKey',24),('RingFrontAtArm',16),('RingFrontAtArm',28)]
                    if name.startswith('load'):
                        flips+=[('RingFrontKey',26),('RingFrontKey',27),('RingFrontKey',28),
                                ('RingFrontAtArm',31),('RingFrontCap0',0),('RingFrontCap1',0),
                                ('RingFrontOffset0',1),('RingFrontOffset1',1)]
                    for key,bit in flips:
                        x=deepcopy(item)
                        x['front']['fields'][key]^=1<<bit
                        if key=='RingFrontKey':
                            x['summary'][10]^=1<<bit
                        payload=encoded(x)
                        header=b'SD200R01'+len(payload).to_bytes(8,'little')+hashlib.sha256(payload).digest()+payload
                        f.seek(0)
                        f.write(header.ljust(16384,b'\0'))
                        f.flush()
                        reject(example)
                continue
            path=folder/'A-front.json'
            raw=path.read_bytes()
            plan=json.loads(raw)
            def test(x):
                path.write_bytes(encoded(x).replace(b'/',b'\\/'))
                reject(example)
            path.unlink()
            reject(example)
            path.symlink_to((directory/'A-front.json').resolve())
            reject(example)
            path.unlink()
            for content in [raw+b'\n',b'{}',raw[:-1],bytes(262145)]:
                path.write_bytes(content)
                reject(example)
            for field in ['binding','trim','table','front']:
                x=deepcopy(plan)
                del x[field]
                test(x)
            other=json.loads((root/'conditioned-16'/'A-front.json').read_bytes())
            for action in range(10):
                x=deepcopy(plan)
                if action==0:x['binding']+=1
                if action==1:x['table']['actual'][5]^=1
                if action==2:x['front']['meta'][9]^=1
                if action==3:x['front']=other['front']
                if action==4:x['trim']['meta'][2]^=1
                if action==5:x['trim']['card']='B'
                if action==6:x['trim']['registryID']='0x1c9'
                if action==7:x['table']['version']-=1
                if action==8:x['table']['sha256']='0'*64
                if action==9:x['front']['meta'][13]^=1<<48
                test(x)
            path.write_bytes(raw)
            with example.open('r+b') as f:
                f.seek(20000)
                word=f.read(1)
                f.seek(20000)
                f.write(bytes([word[0]^64]))
            reject(example)
    print(f'Stream units: {points} values and {bad} rejected substitutions in Python and Swift')


if __name__=='__main__':
    main(Path(sys.argv[1]),Path(sys.argv[2]))
