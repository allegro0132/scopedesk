"""Compare all 68 bounded full-rate requests with NI's virtual CPU.

The C++ test emits the words observed by its virtual serial port. Run
test.sh first. Uses synthetic calibration only. There is no hardware I/O.
"""
from pathlib import Path
import json
import re
import struct
import subprocess
import sys

from trace_edge_binding import Attached
from trace_frontend_commit import verify
from trace_offset_builder import Offset


def check(directory, span):
    root=Path(__file__).resolve().parents[1]
    api=int(re.search(r'PXIeStampAPI = (0x[0-9a-f]+)',(root/'Shared/Headers/TopazAPI.h').read_text())[1],16)
    width=.090 if span==2. and api>=0x51600066 else 0.
    flag={1:'--emit', 2:'--emit-2', 5:'--emit-5', 10:'--emit-wide'}[span]
    lines=subprocess.check_output([root/'build/tests/tomic_trigger',flag],text=True).splitlines()
    assert len(lines)==68
    rows=json.loads((root/'tests/tomic-frontend.json').read_bytes())['rows']
    row,=[r for r in rows if r[0]==1000000 and r[1]==span and r[3]==20 and not r[4]]
    gain,wire={1:(17,0x4431f56dc),2:(14,0x8491f56de),
               5:(10,0x4511f56de),10:(7,0x4431f56de)}[span]
    assert row[5:]==[gain,6,wire,2,6650]
    blob=(directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    q=Attached(blob)
    offset=Offset(blob)
    q.bind()
    total=0
    for i,line in enumerate(lines):
        key,channel,rising,mv,first,last,*bias=map(int,line.split())
        assert (key,channel,rising,mv)==(i+1,i%2,int(i%4<2),5*(i//4-8))
        # Independent of the driver and its calibration lookup code.
        # The fixture has zero offset and an exact preset span.
        levels={10469:(2051+channel+rising,2700.),10470:(2037+channel+rising,2780.)}
        low,high=q.evaluate(channel,bool(rising),span,0.,mv/1000.,True,span,0.,levels,width_v=width)
        assert first==0x180000+(high<<4) and last==0x190000+(low<<4)
        fields=bytes(q.u.mem_read(q.settings+0x3a8,12))
        assert fields==struct.pack('<III',low,high,2)
        total+=verify(directory,[row,row],channel,bool(rising),thresholds=fields,route=10)
        sign=1 if rising else -1
        def word(ch,internal):
            control={114:48000.-ch*80,11:32733+ch*45,13:0.}
            if span>1:
                control={114:5200.-ch*10,11:32693+ch*45,13:0.}
            code=offset.evaluate(ch,span,-sign*internal*span,band=20e6,values=control)
            return (0x18+ch)<<16 | code
        want=[word(0,0),word(1,0),word(0,-.125),word(1,-.125),word(1-channel,.125)]
        return_path={2:(.0275,-.025,-.075),5:(.05,-.0125,-.075)}.get(span,(.0625,-.025,-.0875))
        want += [word(channel,v) for v in (.125,*return_path,-.125,.125)]
        assert bias==want+[0x188000,0x198000],(i,'bias order')
    print(f'Full trigger {span:g} Vpp: 68 calibrated pairs, 136 comparator and 884 bias words,',total,'NI write or wait checks')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_full_choices.py NI_LINUX_DIRECTORY')
    for span in (1.,2.,5.,10.):
        check(Path(sys.argv[1]),span)

