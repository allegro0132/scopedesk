"""Compare the eight columns in one manifest using two independent decoders."""
from copy import deepcopy
import json
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_stream_codes import duo_measurement,same


def denied(cli,action,p):
    c=subprocess.run([cli,action,p],capture_output=True,timeout=180)
    assert c.returncode>0 and not c.stdout,(action,p,c.returncode,c.stdout[:50])


def broken_both(cli,p):
    denied(cli,'duo-codes',p)
    try:
        duo_measurement(p,True)
    except ValueError:
        return
    raise AssertionError('damaged pair accepted')


def main(cli,folder):
    total=0
    labels=('time4','time10','time30','time16','time40','time60','time120','time20','time150','time300','time45','time180','time900','complete','front','short','stop','loads','brief')
    for label in labels:
        m=folder/label/'AB.pxduo'
        stats=duo_measurement(m,True)
        native=json.loads(subprocess.check_output([cli,'duo-codes',m],timeout=180))
        assert same(native,stats)
        index=stats['index']
        assert index['origin']=='fixture' and index['stoppedEarly']==(label.startswith('time') or label in ('short','stop','brief'))
        assert ('fronts' in index)==(label in ('front','short','loads','brief','time4','time16','time30','time120','time20','time150','time300','time45','time180','time900'))
        assert not index['timing']['phaseVerified'] and not index['timing']['triggerShared']
        assert stats['codeCount']==8*index['groupsPerCard']
        total+=stats['codeCount']
        for i,name in enumerate('AB'):
            card=stats['cards'][i]
            assert card['card']==name and card['registryID']==index['registryIDs'][i]
            assert card['frameSHA256']==index['frameSHA256'][i]
            assert card['groups']==index['groupsPerCard'] and card['encoding']=='signed10'
            assert [d['column'] for d in card['lanes']]==list(range(4))
            assert not (card['voltageVerified'] or card['timebaseVerified'] or card['physicalChannelsVerified'])
            for key in card['lanes'][0]:
                bad=deepcopy(stats)
                bad['cards'][i]['lanes'][0][key]+=1
                assert not same(native,bad)
        swapped=deepcopy(stats)
        swapped['cards'].reverse()
        assert not same(native,swapped)
        try:
            duo_measurement(m)
        except ValueError:
            pass
        else:
            raise AssertionError('fixture reported as a real measurement')

    # Work only on disposable copies. A malformed member or invalid order must
    # invalidate the whole report even if one card still has a valid checksum.
    with TemporaryDirectory(dir=folder) as work:
        root=Path(work)
        m=root/'AB.pxduo'
        partial=folder/'short'
        shutil.copyfile(partial/m.name,m)
        a,b=[root/(name+'.pxstream') for name in 'AB']
        shutil.copyfile(partial/a.name,a)
        broken_both(cli,m)
        shutil.copyfile(a,b)
        broken_both(cli,m)
        shutil.copyfile(partial/b.name,b)
        for member in (a,b):
            denied(cli,'stream-codes',member)
            denied(cli,'duo-codes',member)
            with member.open('r+b') as f:
                f.seek(-12,2)
                value=f.read(1)[0]
                f.seek(-12,2)
                f.write(bytes([value^1]))
            broken_both(cli,m)
            shutil.copyfile(partial/member.name,member)
        m.write_bytes(m.read_bytes()+b' ')
        broken_both(cli,m)
    print('Duo statistics:',total,'ADC codes,',len(labels),'complete and stopped pairs, both decoders passed')


if __name__=='__main__':
    if not __debug__:
        raise SystemExit('need assertions')
    main(Path(sys.argv[1]),Path(sys.argv[2]))
