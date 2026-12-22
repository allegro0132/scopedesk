"""Compare complete Mac host outputs after checking regular local archive bytes."""
import csv
from hashlib import sha256
import io
import json
from pathlib import Path
import statistics
import subprocess
import time

import argparse
import filecmp
import plistlib
import sys

if not __debug__:
    sys.exit("replay measurements require assertions")
ap = argparse.ArgumentParser(description=__doc__)
ap.add_argument("archives", type=Path, help="parent of verified-v190, verified-v197, verified-v198")
ap.add_argument("hosts", nargs=2, type=Path, help="paths to trusted v220 then v221 PXIeHost executables")
args = ap.parse_args()
build = args.archives.resolve()
commands = [p.absolute() for p in args.hosts]
for command, version in zip(commands, (220, 221)):
    assert command.name == 'PXIeHost' and command.is_file() and not command.is_symlink()
    bundle = command.parent / 'PXIeHost.app/Contents'
    configuration = plistlib.loads((bundle / 'Info.plist').read_bytes())
    assert configuration['CFBundleVersion'] == str(version)
    assert filecmp.cmp(command, bundle / 'MacOS/PXIeHost', shallow=False)
entries = [(197,"v197-A.pxmanual","trigger-list",16),(190,"v190-A.pxburst","trigger-list",4),
           (198,"v198-stream-front/A.pxstream","stream-info",782)]
out=[]
for version,name,task,count in entries:
    f=build/f"verified-v{version}"/name
    assert not f.is_symlink() and f.is_file()
    hash=sha256()
    with f.open("rb") as source:
        for chunk in iter(lambda:source.read(2**20),b""):
            hash.update(chunk)
    digest=hash.hexdigest()
    times=[[],[]]
    first=None
    for j in range(7):
        for k in ((0,1) if j%2 else (1,0)):
            start=time.monotonic_ns()
            raw=subprocess.run([commands[k],task,f],check=True,stdout=subprocess.PIPE,timeout=120).stdout
            elapsed=time.monotonic_ns()-start
            if j:times[k].append(round(elapsed/1e6,3))
            if task=="trigger-list":
                rows=list(csv.DictReader(io.StringIO(raw.decode())))
                assert len(rows)==count and all(r["file_sha256"]==digest for r in rows)
            else:
                h=json.loads(raw)
                assert h["stats"]["frames"]==count and not h.get("calibrated",True)
                raw=json.dumps(h,sort_keys=True,allow_nan=False).encode()
            if first is None:
                first=raw
            assert raw==first
    ms=list(map(statistics.median,times))
    print(name,ms,file=sys.stderr,flush=True)
    out.append(dict(recording=name,command=task,bytes=f.stat().st_size,fileSHA256=digest,
                    responseSHA256=sha256(first).hexdigest(),versions=[220,221],runsMS=times,medianMS=ms,
                    ratio=round(ms[0]/ms[1],3)))
print(json.dumps(dict(runsPerHost=6,skippedWarmupPerHost=1,order='alternating',observations=out,
                      includesProcessLaunch=True,includesFileIO=True,hardware=False),indent=2))
