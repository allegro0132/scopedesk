"""Differential offline replay across one or five 256 MiB slot boundaries."""
from hashlib import sha256
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import HEADER,FRAME,inspect,check_stream_order
from tools.verify_levels import same
from tools.verify_stream_clock import compare
from tools.verify_stream_codes import measurement


def reference(n):
    # The bus fixture varies every single code with its absolute position.
    chunk=struct.pack('<73h',*(i<<6 for i in range(73)))*8192
    whole,part=divmod(n*8,len(chunk))
    digest=sha256()
    for _ in range(whole):
        digest.update(chunk)
    digest.update(chunk[:part])
    return digest.hexdigest()


def main():
    path=Path(sys.argv[1])
    cli=Path(sys.argv[2]) if len(sys.argv)>2 else None

    def decode(command,p=path,expected=0):
        proc=subprocess.run([cli,command,p],capture_output=True,timeout=180)
        assert proc.returncode==expected,(command,proc.returncode,proc.stderr[-200:])
        if not expected:
            return json.loads(proc.stdout)

    levels,row,state,stats=measurement(path,True)
    n=stats['frames']
    seconds=row['seconds']
    divisor,limit,stop,turns={45:(1250,11722,8742,1),180:(1250,46890,43706,5),
                              900:(6250,46890,43706,5)}[seconds]
    assert state['StreamDivisor']==divisor and state['RingLimit']==limit
    assert n in (stop,limit) and state['StreamMatches']==n-1-turns
    assert stats['logicalWindows']==n-3*turns and stats['groups']==(n-3*turns)*3840
    assert stats['duplicateReads']==2*turns and stats['slotRollovers']==turns
    assert stats['stoppedEarly']==(n==stop) and state['RingEarly']==int(n==stop)
    check_stream_order({},None,seconds)
    check_stream_order({},state,seconds)
    for other in (4,45,180,900):
        for before,first in [({},state),(state,None)]:
            if first and other==seconds:
                continue
            try:
                check_stream_order(before,first,other)
            except ValueError:
                continue
            raise AssertionError(('bad handoff',other))
    assert reference(stats['groups'])==stats['retainedSHA256']
    assert all(x['minCode']==0 and x['maxCode']==72 for x in levels['lanes'])
    if cli:
        assert decode('stream-info')==row
        assert same(decode('stream-codes'),levels)
        compare(path,decode('stream-clock'),n,row['sha256'],divisor)

    count=0
    # Preserve the source file and recompute both SHA-256 values after
    # every edit. An outer checksum failure cannot satisfy these tests.
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        changed=Path(tmp)/path.name
        # Most bytes are identical. Keep large tests cheap on APFS.
        if sys.platform=='darwin':
            subprocess.run(['/bin/cp','-c',path,changed],check=True)
        else:
            shutil.copyfile(path,changed)
        def invalid(tag,edits=(),**changes):
            nonlocal count
            undo=[]
            with changed.open('r+b') as f:
                for frame,offset,mask in edits:
                    pos=HEADER+FRAME*frame+offset
                    f.seek(pos)
                    raw=f.read(1)
                    undo.append((pos,raw))
                    f.seek(pos)
                    f.write(bytes([raw[0]^mask]))
                current=dict(row,**changes)
                if edits:
                    digest=sha256()
                    f.seek(HEADER)
                    while True:
                        data=f.read(4<<20)
                        if not data:
                            break
                        digest.update(data)
                    current['sha256']=digest.hexdigest()
                header=json.dumps(current,sort_keys=True,separators=(',',':'),allow_nan=False).encode()
                prefix=b'SD200R01'+struct.pack('<Q',len(header))+sha256(header).digest()+header
                assert len(prefix)<HEADER
                f.seek(0)
                f.write(prefix.ljust(HEADER,b'\0'))
            try:
                inspect(changed,True)
            except ValueError as exc:
                assert 'checksum' not in str(exc) and 'frame digest' not in str(exc),str(exc)
            else:
                raise AssertionError(tag)
            if cli:
                decode('stream-info',changed,expected=1)
            with changed.open('r+b') as f:
                for pos,raw in reversed(undo):
                    f.seek(pos)
                    f.write(raw)
            count+=1
        invalid('early version',probeVersion=183 if seconds==45 else 185)
        invalid('not a circular count',seconds=30)
        if seconds!=45:
            invalid('valid size, different pacing',seconds=900 if seconds==180 else 180)
        edges=[8738,17479,26220,34961,43702][:turns]
        for start in edges:
            for i in range(start+1,start+4):
                invalid('partial transaction',stats=dict(row['stats'],frames=i))
            # Exercise each changing residue. Use a valid left-aligned code.
            invalid('changed duplicate tail',[(start+1,320+30000,64)])
            invalid('changed duplicate head',[(start+2,320+1024,64)])
        edge=edges[-1]
        invalid('first tail',[(edge,320+30000,64)])
        invalid('second head',[(edge+3,320+1024,64)])
        invalid('outer seam tail',[(edge,320+1024,64),(edge+1,320+1024,64)])
        if n>edge+4:
            invalid('outer seam head',[(edge+2,320+30000,64),(edge+3,320+30000,64)])
        invalid('wrong slot offset',[(edge+2,4,128)])
        invalid('wrapped cursor',[(edge+3,27,16)])
        invalid('unverified status',[(edge+2,37,1)])
        invalid('extra match',stats=dict(row['stats'],matches=n-1))
        invalid('duplicate stored twice',stats=dict(row['stats'],retainedBytes=n*30720))
    print(f'Circular audit: {n} windows, {stats["groups"]*4} signed codes, {count} rehashed mutations rejected')


if __name__=='__main__':
    main()
