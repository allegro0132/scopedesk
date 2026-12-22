"""Replay the four rounds per card from an already verified hardware archive."""
import argparse
import json
from pathlib import Path
import shutil
import sys
import subprocess
import tempfile

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_stream_codes import same, require


def run(host,root,docs,versions,unit):
    base=[host] if unit else [host,'stream-response']
    count=rejected=0
    for v in versions:
        rows=json.loads((docs/f'v{v}-positions.json').read_bytes())
        def paths(card):
            prefix=root/f'verified-v{v}'
            return [prefix/('v'+str(v)+'-stream-front'+suffix)/(card+'.pxstream')
                    for suffix in ('','-2','-3','-4')]
        def refuse(files):
            result=subprocess.run([*base,*files],capture_output=True,timeout=90)
            require(result.returncode>0 and not result.stdout,'unexpected map for invalid sequence')
        for card in 'AB':
            files=paths(card)
            result=json.loads(subprocess.check_output([*base,*files],timeout=90))
            require(same(result,rows[card]),f'unexpected mapping for {v}/{card}')
            cols=[x['internalInput'] for x in result['lanes']]
            print(v,card,result['divider'],cols,result['consistent'],flush=True)
            count+=1
        files=paths('A')
        refuse(files[::-1])
        refuse(files[:1]+paths('B')[1:])
        refuse(files[:2]+files[1:2]+files[3:])
        rejected+=3
        if v==versions[0]:
            with tempfile.TemporaryDirectory() as folder:
                p=Path(folder)
                member=p/'A.pxstream'
                shutil.copyfile(files[0],member)
                substituted=[member,*files[1:]]
                refuse(substituted)
                (p/'A-front.json').write_bytes(files[0].with_name('B-front.json').read_bytes())
                refuse(substituted)
                (p/'A-front.json').write_bytes(files[0].with_name('A-front.json').read_bytes())
                with member.open('r+b') as f:
                    f.seek(-1,2)
                    val=f.read(1)
                    f.seek(-1,2)
                    f.write(bytes([val[0]^1]))
                refuse(substituted)
                rejected+=3
    print(count,'hardware response maps and',rejected,'rejected inputs')


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('host',type=Path)
    cli.add_argument('build',type=Path)
    cli.add_argument('--docs',type=Path,default=Path('docs'))
    cli.add_argument('--test-runner',action='store_true')
    cli.add_argument('versions',nargs='+',type=int)
    args=cli.parse_args()
    run(args.host,args.build,args.docs,args.versions,args.test_runner)
