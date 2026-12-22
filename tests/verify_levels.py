"""Run on private C++/Swift models only. Never use a hardware session prefix."""
from copy import deepcopy
import json
from pathlib import Path
import shutil
from subprocess import run,PIPE
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_levels import read, same, audit_export
from tools.verify_input import read_file


def main(cli,inputs,passive,levels):
    assert __debug__
    checked=negative=0
    local=('local-50','local-5000') if inputs.name in ('load','mixed') else ('local-1000','local-10000')
    files=local if passive is None else ('A','B','model-9','model-12','model-360','model-363','model-512','model-515','model-520','model-671','model-16777728','model-33554444','model-50332319','model-83886592','model-184549923','model-201327263','model-67109379','model-1536','model-2563','model-93916672')+local
    exported=0
    for name in files:
        with TemporaryDirectory(dir=levels) as tmp:
            base=Path(tmp)
            generated=name.startswith('model') or name in local
            extension='.pxmanual' if name in local else '.pxinput' if generated else '.pxpassive'
            source=base/(name+extension)
            origin=inputs/(name+'.fixture') if generated else passive/source.name
            shutil.copyfile(origin,source)
            extra={}
            expected,data=read(source,extra=extra)
            expected_file=inputs/(name+'.fixture.json') if name in local else levels/(name+'.json')
            actual=json.loads(expected_file.read_bytes())
            if name in local:
                assert expected['searchRadius']==0 and 'comparator' not in expected
            if name.startswith('model-'):
                explicit={'model-1536':100.,'model-2563':500.,'model-93916672':100.}
                comp=actual['comparator']
                assert comp.get('requestedHysteresisMV')==explicit.get(name)
                if name in explicit:
                    assert comp['highMV']-comp['lowMV']>explicit[name]
            if name.startswith('model-') and int(name[6:])>>24:
                term,mask=divmod(int(name[6:])>>24,4)
                assert actual.get('coupling',['DC','DC'])==['AC' if mask&(1<<i) else 'DC' for i in range(2)]
                if term:
                    assert actual['impedanceOhms']==[50 if term&(1<<i) else 1000000 for i in range(2)]
                    assert actual['bandwidthMHz']==[500 if ohm==50 and actual['bandMHz']==300 else actual['bandMHz']
                                                     for ohm in actual['impedanceOhms']]
                    for key in ('impedanceOhms','bandwidthMHz'):
                        changed=deepcopy(actual)
                        changed[key].reverse()
                        changed[key][0]+=1
                        assert not same(changed,expected)
                        negative+=1
            if inputs.name=='mixed':
                first=name=='local-50'
                assert actual['rangesMV']==([50,50000] if first else [5000,100])
                assert actual['bandsMHz']==([20,300] if first else [300,175])
                assert actual['bandwidthMHz']==([20,300] if first else [500,175])
                assert actual['requestedOffsetMV']==([-6.25,4687.5] if first else [0,-9.375])
                for key in ('rangesMV','bandsMHz','impedanceOhms','bandwidthMHz','requestedOffsetMV'):
                    changed=deepcopy(actual)
                    del changed[key]
                    assert not same(changed,expected)
                    negative+=1
            if inputs.name=='load':
                assert actual['impedanceOhms']==([50,50] if name=='local-5000' else [50,1000000])
                assert actual['bandwidthMHz']==([500,500] if name=='local-5000' else [20,20])
                for key in ('coupling','impedanceOhms','bandwidthMHz'):
                    changed=deepcopy(actual)
                    del changed[key]
                    assert not same(changed,expected)
                    negative+=1
            assert same(actual,expected)
            for key in ('tableSHA256','version','bandMHz','slots','scales','origin','timebaseVerified','voltageVerified'):
                changed=deepcopy(actual)
                del changed[key]
                assert not same(changed,expected)
                negative+=1
            for slot in range(2):
                for column in range(4):
                    for field in expected['slots'][slot]['lanes'][column]:
                        changed=deepcopy(actual)
                        changed['slots'][slot]['lanes'][column][field]+=1
                        assert not same(changed,expected)
                        negative+=1
            with source.open('rb') as f:
                try:
                    read_file(f,fixture=generated)
                except ValueError:
                    negative+=1
                else:
                    raise AssertionError('a recording crossed the model boundary')
            checked+=2
            # Exercise opposite edges and both local-reference presets.
            if name in ('B','model-9'):
                continue
            def invoke(*args):
                return run([cli,*args],stdout=PIPE,stderr=PIPE)
            def success(*args):
                result=invoke(*args)
                assert not result.returncode,result.stderr
                return json.loads(result.stdout)
            assert same(success('lanes-levels',source),expected)
            if name in local:
                bad=invoke('lanes-timing',source)
                assert bad.returncode>0 and bad.stderr and not bad.stdout
            elif name in ('A','model-12'):
                from verify_reference import audits
                audits(cli,source,not generated)
            checks=success('lanes-audit',source)
            assert len(checks)==2
            for s,r in zip(checks,expected['slots']):
                assert s['record']==r['record'] and s['digest']==r['dataSHA256']
                assert s['groups']==2639936 and not s['orderVerified'] and not s['timebaseVerified']
            folder=base/'csv'
            report=success('lanes-export',source,folder)
            assert same(report,json.loads((folder/'index.json').read_bytes()))
            assert invoke('lanes-export',source,folder).returncode!=0
            audit_export(folder,source,expected,data,extra=extra)
            exported+=2*4*expected['groupsPerSlot']
            if name in local:
                assert report['sourceKind']=='manual' and 'analogTrigger' not in report
                for suffix in ('.pxinput','.pxpassive','.pxedge'):
                    alias=source.with_suffix(suffix)
                    shutil.copyfile(source,alias)
                    assert invoke('lanes-levels',alias).returncode!=0
                    assert invoke('lanes-audit',alias).returncode!=0
                    negative+=2
            for file in [source,folder/report['parts'][0]['file']]:
                with file.open('r+b') as f:
                    pos=66090 if file==source else 57
                    f.seek(pos)
                    byte=f.read(1)
                    f.seek(pos)
                    f.write(bytes([byte[0]^1]))
                if file==source:
                    assert invoke('lanes-levels',source).returncode!=0
                    with file.open('r+b') as f:
                        f.seek(pos)
                        f.write(byte)
                    negative+=1
                else:
                    try:
                        audit_export(folder,source,expected,data,extra=extra)
                    except ValueError:
                        negative+=1
                    else:
                        raise AssertionError('damaged CSV')
    print('Level replay:',checked,'whole slots,',negative,'invalid reports and files,',exported,'CSV codes checked')


if __name__=='__main__':
    if not __debug__:
        sys.exit('verification requires assertions')
    cli,inputs,passive,levels=map(Path,sys.argv[1:])
    main(cli,inputs,passive,levels)
    if (inputs/'coupled').is_dir():
        main(cli,inputs/'coupled',None,levels)
    if (inputs/'mixed').is_dir():
        main(cli,inputs/'mixed',None,levels)
    if (inputs/'load').is_dir():
        main(cli,inputs/'load',None,levels)
