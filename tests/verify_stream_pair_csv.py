"""Validate the offline ScopeDesk stream-pairs command against sealed DMA words.

No extension connection. The two standalone files must use different cards,
and the third file is an older stream with unproven input separation.
"""
from array import array
from hashlib import sha256
from pathlib import Path
import argparse
import csv
import json
import math
import subprocess
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_stream_levels import read
from tools.verify_ring import inspect, require


def verify(host, inputs, unavailable, out):
    results = []
    refused = 0
    written = 0
    window = 32 * 3840 * 2

    def fails(path,*args):
        nonlocal refused
        run = subprocess.run([host, 'desk-stream-pairs', path, *args], capture_output=True)
        require(run.returncode > 0 and not run.stdout, 'unexpected CSV or process termination')
        refused += 1

    for path,card in zip(inputs,'AB'):
        packed = array('h')
        r,state,details = inspect(path,retained_block=packed.frombytes)
        if sys.byteorder != 'little':
            packed.byteswap()
        level, = read(path)
        d = state['StreamDivisor']
        scales = level['scales']
        n = details['groups']*2
        require(r['card']==card and len(packed)==n*2 and d==level['divisor'], 'unexpected recording')
        last = (n+window-1)//window
        require(last>1 and len(scales)==2,'need multiple pages and both scales')
        for page in (1,last):
            for mode in ('codes','nominal','mv','nominal-mv'):
                file = out / f'{card}-p{page:03d}-{mode}.csv'
                voltage = mode.endswith('mv')
                nominal = mode.startswith('nominal')
                suffix = 'mV-est' if voltage else 'signed10'
                with file.open('xb') as stream:
                    subprocess.run([host,'desk-stream-pairs',path,card,str(page),mode],check=True,stdout=stream)
                digest = sha256(file.read_bytes()).hexdigest()
                first = (page-1)*window
                stop = min(n,page*window)
                with file.open(encoding='utf-8') as f:
                    values = csv.reader(f)
                    require(next(values)==['nominal_time_s' if nominal else 'sample',
                                            f'Pair02D{d}_{suffix}',f'Pair13D{d}_{suffix}'],'column names')
                    for j in range(first,stop):
                        x,a,b=next(values)
                        if nominal:
                            require(abs(float(x)-j*(d/2.5e9))<=max(1e-15,4*math.ulp(float(x))), 'nominal time')
                        else:
                            require(int(x)==j,'index or phase')
                        for k,value in enumerate((a,b)):
                            word=packed[j*2+k]
                            require(word%64==0,'invalid ADC encoding')
                            code=word>>6
                            if voltage:
                                s=scales[k]
                                expected=s['zeroMV']+s['mvPerCode']*code
                                require(abs(float(value)-expected)<=1e-9, 'estimated scale or phase')
                            else:
                                require(int(value)==code, 'column or phase')
                    require(next(values,None) is None, 'trailing samples')
                written += (stop-first)*2
                results.append(dict(name=file.name,source=path.name,card=card,page=page,divisor=d,
                                    first=first,samplesPerInput=stop-first,sha256=digest,
                                    sourceSHA256=details['fileSHA256']))
        for argv in [(card,'00','codes'),(card,'01','codes'),(card,'0','codes'),(card,str(last+1),'codes'),
                     (card,'1','codes','--fixture'),(card,'1','volts'),(card.lower(),'1','codes'),
                     ('B' if card=='A' else 'A','1','codes')]:
            fails(path,*argv)
    for mode in ('codes','nominal','mv','nominal-mv'):
        fails(unavailable,'A','1',mode)
    return dict(comparedValues=written,refusals=refused,physicalChannelsVerified=False,timebaseVerified=False,
                voltageVerified=False,files=results)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('host',type=Path)
    parser.add_argument('fileA',type=Path)
    parser.add_argument('fileB',type=Path)
    parser.add_argument('unavailable',type=Path)
    parser.add_argument('out',type=Path)
    args=parser.parse_args()
    args.out.mkdir(mode=0o700)
    report=verify(args.host,[args.fileA,args.fileB],args.unavailable,args.out)
    (args.out/'index.json').write_text(json.dumps(report,indent=2,sort_keys=True)+'\n')
    print(len(report['files']),'CSV exports,',report['comparedValues'],'values,',report['refusals'],'refusals')
