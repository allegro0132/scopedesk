"""Compare ScopeDesk's post-ACK display with each retained archived DMA block.

For every available 02/13 pair hash eight little-endian 64-bit integers:
logical window, input, minimum code, maximum code, sum of codes, sum of
squared codes, negative rail count and positive rail count. The first two
fields also distinguish reorderings. An old switched-clock archive never
supplies a matching current preview ticket. Its display remains unpaired.
"""
import argparse
from array import array
from hashlib import sha256
import json
import operator
from pathlib import Path
import struct
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import inspect, require
from tools.verify_duo import verify as verify_pair

GROUPS=3840
ORDINARY=(750,1250,6250)
RECORD=struct.Struct('<8q')


class Preview:
    def __init__(self):
        self.windows=0
        self.digest=sha256()

    def append(self,block):
        require(len(block)==GROUPS*8,'wrong retained window length')
        data=array('h',block)
        if sys.byteorder!='little':
            data.byteswap()
        for k in (0,1):
            raw=data[k::2]
            # Compute moments on left-aligned words. The independent ring
            # decoder rejects low-bit corruption before returning a report.
            self.digest.update(RECORD.pack(self.windows,k,min(raw)>>6,max(raw)>>6,
                sum(raw)>>6,sum(map(operator.mul,raw,raw))>>12,
                raw.count(-32768),raw.count(511<<6)))
        self.windows+=1

    def result(self,version,card,divisor,groups,frames):
        require(self.windows*GROUPS==groups and len(frames)==64,'preview length or digest')
        ordinary=divisor in ORDINARY
        return dict(probeVersion=version,card=card,divisor=divisor,frameSHA256=frames,
                    windows=self.windows,expectedPreviewSHA256=self.digest.hexdigest() if ordinary else None)


def read(paths):
    results=[]
    for p in paths:
        if p.suffix=='.pxduo':
            pair=[Preview(),Preview()]
            meta=verify_pair(p,retained_block=lambda i,buf:pair[i].append(buf))['index']
            for k,card in enumerate('AB'):
                results.append(pair[k].result(meta['probeVersion'],card,meta['divisor'],
                        meta['groupsPerCard'],meta['frameSHA256'][k]))
        else:
            require(p.suffix=='.pxstream','expected a stream or dual recording')
            x=Preview()
            r,state,s=inspect(p,retained_block=x.append)
            results.append(x.result(r['probeVersion'],r['card'],state['StreamDivisor'],
                                    s['groups'],r['sha256']))
    return results


def compare(rows,log):
    claims={}
    for line in log.read_text().splitlines():
        if not line.startswith('InputPreview '):
            continue
        _,card,source,windows,digest=line.split()
        key=(card,source)
        require(key not in claims and len(source)==64 and windows.isdecimal(),'duplicate or invalid digest')
        claims[key]=(int(windows),digest)
    require(len(rows)==len(claims)>0,'missing results')
    total=skipped=0
    for r in rows:
        key=(r['card'],r['frameSHA256'])
        expected=r['expectedPreviewSHA256']
        require(key in claims and claims.pop(key)==(r['windows'],expected or 'unavailable'),'window mismatch')
        if expected:
            total+=r['windows']
        else:
            skipped+=r['windows']
    require(not claims,'unused display')
    return dict(files=rows,pairedWindows=total,rawOnlyWindows=skipped,
                adcCodes=total*GROUPS*4,inputsPerWindow=2,groupsPerWindow=GROUPS,
                physicalChannelsVerified=False,timebaseVerified=False,voltageVerified=False)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source',type=Path,nargs='+')
    parser.add_argument('--compare',type=Path,help='captured SD200HardwarePlot --stream output')
    args=parser.parse_args()
    rows=read(args.source)
    proof=compare(rows,args.compare) if args.compare else rows
    json.dump(proof,sys.stdout,indent=2,sort_keys=True)
    print()
