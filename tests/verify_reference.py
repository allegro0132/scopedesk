"""Independent positive and mutation checks for the lanes-timing JSON."""
from copy import deepcopy
import json
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/'tools'))
from verify_reference_time import expected, compare, unique


def audits(cli, recording, fixture):
    want=expected(recording, fixture)
    run=subprocess.run([str(cli), 'lanes-timing',str(recording)], stdout=subprocess.PIPE,
                       check=True, timeout=120)
    actual=json.loads(run.stdout,object_pairs_hook=unique)
    compare(actual,want)
    failures=0

    def reject(obj):
        nonlocal failures
        try:
            compare(obj,want)
        except ValueError:
            failures+=1
        else:
            raise AssertionError('changed timing accepted')

    for k in actual:
        bad=deepcopy(actual)
        del bad[k]
        reject(bad)
    for key in ('timebaseVerified','delayCorrected','simulated'):
        reject(dict(actual, **{key:not actual[key]}))
    if len(actual['readings'])>1:
        reject(dict(actual,readings=list(reversed(actual['readings']))))
    else:
        only=actual['readings'][0]
        reject(dict(actual,readings=[only,only]))
        reject(dict(actual,readings=[dict(only,nominalIntervalNS=0)]))
    reject(dict(actual,readings=actual['readings'][:-1]))
    for i, row in enumerate(actual['readings']):
        for key in row:
            bad=deepcopy(actual)
            del bad['readings'][i][key]
            reject(bad)
        bad=deepcopy(actual)
        if 'pairEstimate' in row:
            del bad['readings'][i]['pairEstimate']
        else:
            bad['readings'][i]['pairEstimate']={}
        reject(bad)
        for key in ('point','sincePrevious','pairEstimate'):
            for member in row.get(key,{}):
                bad=deepcopy(actual)
                bad['readings'][i][key][member]+=1
                reject(bad)
        for k in ('nominalIntervalNS','nominalOffsetPS'):
            if k in row:
                bad=deepcopy(actual)
                bad['readings'][i][k]+=0.0001
                reject(bad)
    print(recording.name, len(actual['readings']), 'reference times,', failures, 'bad reports rejected')
    return actual


if __name__=='__main__':
    if not __debug__ or len(sys.argv)<3:
        sys.exit("usage: python tests/verify_reference.py CLI [--fixture|--capture|--reject] FILE...")
    cli=Path(sys.argv[1]).resolve()
    fixture=False
    unsupported=False
    for name in sys.argv[2:]:
        if name in ('--fixture','--capture','--reject'):
            fixture=name=='--fixture'
            unsupported=name=='--reject'
        elif unsupported:
            p=Path(name)
            assert p.is_file()
            result=subprocess.run([str(cli),'lanes-timing',str(p)],capture_output=True,timeout=120)
            assert result.returncode>0 and not result.stdout.strip() and result.stderr
        else:
            audits(cli, Path(name), fixture)
