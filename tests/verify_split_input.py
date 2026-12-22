"""Offline audit of each hardware source on a deliberately asymmetric front."""
import json
from pathlib import Path
from shutil import copyfile
from subprocess import run, PIPE
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_input import centered_header, decode
from tools.verify_levels import read, same, audit_export


def main(root,cli=None):
    rejected=0
    for i in (0,1):
        with TemporaryDirectory(dir=root) as tmp:
            source=Path(tmp)/'A.pxinput'
            copyfile(root/f'mixed-{i}.fixture',source)
            with source.open('rb') as f:
                _,_,_,name,rid,version,data,_,front,v=centered_header(f,b'SD200I01')
            spans=[50000,2000] if i else [50,20000]
            bands=[300,175] if i else [300,20]
            loaded=[300,175] if i else [500,20]
            assert front['rangesMV']==spans and front['filtersMHz']==bands
            a,b=zip(spans,bands)
            def check(words,other=b,ver=version):
                return decode(words,data,name,rid,ver,a[0],0,band=a[1],other=other)
            for n in (0,1):
                report=json.loads((root/f'expire-{i}-{n}.json').read_bytes())
                words=report['words']
                assert check(words)==report and report['records']==n
                assert report['fields']['InputRangeMV']==spans[i] and report['fields']['InputMaster']==0
                trials=[(words,a,version),(words,None,version),(words,b,151)]
                for index,flip in ((2,1),(2,1<<10),(2,1<<16),(2,1<<24),(2,1<<26),(2,1<<32),
                                   (3,1),(3,1<<16),(3,1<<32),(3,1<<48),(8,1<<16)):
                    bad=words.copy()
                    bad[index]^=flip
                    trials.append((bad,b,version))
                for candidate in trials:
                    try:
                        check(*candidate)
                    except ValueError:
                        rejected+=1
                    else:
                        raise AssertionError((i,n,candidate[0][2]))
            expected,records=read(source)
            assert same(json.loads((root/f'levels-{i}.json').read_bytes()),expected)
            c=expected['comparator']
            assert (c['input'],c['rising'],c['requestedMV'])==(i,not i,30 if i else 1)
            assert c['requestedHysteresisMV']==(100 if i else .5)
            assert expected['rangesMV']==spans and expected['bandsMHz']==bands
            assert expected['bandwidthMHz']==loaded
            if cli:
                replay=run([cli,'lanes-levels',source],check=True,stdout=PIPE)
                assert same(json.loads(replay.stdout),expected)
                path=Path(tmp)/'out'
                run([cli,'lanes-export',source,path],stdout=PIPE,check=True)
                audit_export(path,source,expected,records)
            print('Hardware source fixture',i,c['requestedMV'],'mV',spans,loaded,'MHz')
    assert rejected==56
    print('Separate front ends: four no-DMA expiries, four full records and',rejected,'rejections')


if __name__=='__main__':
    main(Path(sys.argv[1]),*sys.argv[2:])
