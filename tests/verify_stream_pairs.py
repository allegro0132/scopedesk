"""Match ScopeDesk's two all-sample stream traces against NI normal-reader results.

Run on previously verified local recordings. Only the native replay test is
started. The NI array digests cover signed little-endian words aligned left.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys


def require(condition, what):
    if not condition:
        raise ValueError(what)


def check(reader, archive, references):
    records = []
    seen = set()
    for ref in references:
        expected = json.loads(ref.read_bytes())
        require(expected['kernelSettings'] == [4, 2, 2] and expected['niSettings'] == [1, 1, 10, 2, 2, 2],
                'unexpected NI layout')
        require(all(expected[field] is False for field in ('sampleOrderVerified', 'timebaseVerified',
                                                             'physicalChannelsVerified', 'voltageVerified')),
                'unexpected verification flags')
        groups = 0
        for row in expected['observations']:
            v, card, d = row['version'], row['card'], row['divisor']
            require(card in ('A', 'B') and type(v) is int and 100 <= v < 10000, 'card or version')
            inputs = row['inputByArrayAndParity']
            paired = inputs == [[0, 0], [1, 1]]
            require((paired and len(row['consistentPermutations']) == 4) or
                    (inputs == [[0, 0], [0, 0]] and not row['consistentPermutations']), 'ambiguous assignment')
            n = row['groupsPerRun']
            require(n > 0 and n % 3840 == 0, 'incomplete groups')
            group = dict(version=v, card=card, divisor=d, paired=paired, groupsPerFile=n)
            digest = sha256()
            pages = scaled = 0
            for run in row['runs']:
                k = run['round']
                require(type(k) is int and 1 <= k <= 16 and (v, card, k) not in seen, 'invalid or duplicate round')
                seen.add((v, card, k))
                suffix = '' if k == 1 else '-' + str(k)
                path = archive / f'verified-v{v}/v{v}-stream-front{suffix}/{card}.pxstream'
                log = subprocess.run([reader, '--stream-pairs', path], stdout=subprocess.PIPE,
                                        check=True, text=True, timeout=300).stdout.splitlines()
                (result,) = [line.split() for line in log if line.startswith(('StreamPairs ', 'Unpaired recording '))]
                if not paired:
                    require(result == ['Unpaired', 'recording', path.name], str(path))
                else:
                    require(len(result) == 9 and result[:4] == ['StreamPairs', card, str(d), run['frameSHA256']],
                            ('identity', path, result[:4]))
                    require(int(result[4]) == 2*n and int(result[5]) == (n+122879)//122880, ('samples', path))
                    require(result[6] in ('false', 'true') and result[7:] == run['niArraySHA256'], ('words', path))
                    pages += int(result[5])
                    scaled += int(result[6] == 'true')
                digest.update((' '.join([str(k), *result]) + '\n').encode('ascii'))
                groups += n
            group.update(pages=pages, scaleFiles=scaled, files=len(row['runs']), proofSHA256=digest.hexdigest())
            records.append(group)
            print(v, card, d, group['files'], 'paired' if paired else 'unavailable', file=sys.stderr, flush=True)
        require(groups == expected['groups'] and 4*groups == expected['codes'], 'NI counts')
    return dict(observations=records, reports=len(references), recordings=len(seen),
                unmatchedInputFiles=sum(r['files'] for r in records if not r['paired']),
                pages=sum(r['pages'] for r in records),
                verifiedArrays=sum(r['files']*2 for r in records if r['paired']),
                comparedCodes=sum(r['files']*4*r['groupsPerFile'] for r in records if r['paired']),
                estimateFiles=sum(r['scaleFiles'] for r in records),
                physicalChannelsVerified=False, sampleOrderVerified=False, timebaseVerified=False,
                voltageVerified=False)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reader', type=Path)
    parser.add_argument('archive', type=Path)
    parser.add_argument('references', type=Path, nargs='+')
    args = parser.parse_args()
    print(json.dumps(check(args.reader, args.archive, args.references), sort_keys=True, indent=2))
