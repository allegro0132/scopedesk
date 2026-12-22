"""Replay a verified SD200B01 through the pinned NI-SCOPE 26.8 parser and fetcher.

Run locally with NI_LINUX_DIRECTORY, the compiled tests/segmented executable
and one or more recordings, in that order. No device is opened. Replaying
a simulated file cannot validate the FPGA, the external trigger or timebase.
"""
import argparse
import gc
import hashlib
import json
from io import BytesIO
from pathlib import Path
import struct

from trace_segmented import MEMORY, controller, positions, walk
from verify_burst import MAGIC, SIZES, centered_header, read_file


def replay(path, executable, complete):
    assert path.suffix == '.pxburst' and path.is_file() and not path.is_symlink()
    context = {}
    size = path.stat().st_size
    assert size in SIZES
    with path.open('rb') as f:
        raw = f.read(size+1)
    assert len(raw)==size
    report = read_file(BytesIO(raw), context=context)
    source = centered_header(BytesIO(raw), MAGIC)[0]
    digest = hashlib.sha256(raw).hexdigest()
    del raw
    fields = report['receipt']['fields']
    count = fields['InputRecords']
    assert count in (4, 8, 16)
    p = 20+12*count+32
    words = source['receipt'][p:p+5*count]
    by_tag = {t: [] for t in (2,3,4,5,7)}
    for w in words:
        tag, value = divmod(w,1<<61)
        by_tag[tag].append(value)
    assert all(len(v)==count for v in by_tag.values())
    assert by_tag[3] == by_tag[7] == report['referenceTicks']
    rows = [[0, ref, fine, start, sync, 8*stop]
            for start,ref,stop,fine,sync in zip(*(by_tag[tag] for tag in (2,3,4,5,7)))]
    limits = struct.unpack_from('<II', context['data'], 8040)
    q, operations = controller(count, True, tdc=limits)
    assert len(operations)==319
    actual = positions(q, count, True, words, rows, tdc=limits)
    assert actual == context['first']
    stats = walk(q, count, True, words, rows, actual, executable, complete,
                 tdc=limits, steps=context['version']>=240)
    summary = report['summary']
    assert stats['dmaCalls']==summary['physicalReads'] and stats['splitFrames']==summary['splitWindows']
    assert not complete or stats['dmaCalls']==stats['fetches']
    return dict(card=context['name'], version=context['version'], sourceSHA256=digest,
                tableSHA256=context['tableHash'], sourceBindings=report['bindings'],
                records=count, tags=[w>>61 for w in words], firstGroups=actual,
                ticksByRecord=[(w[2]>>12)-w[1] for w in rows],
                slotBytes=MEMORY//count, eventWords=len(words),
                input=report['comparatorInput'], rising=report['rising'], levelMV=report['levelMV'],
                **stats)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory',type=Path)
    parser.add_argument('executable',type=Path)
    parser.add_argument('recordings',nargs='+', type=Path)
    parser.add_argument('--all',action='store_true',help='run k717 for every physical read')
    opt = parser.parse_args()
    if not __debug__:
        parser.error('enable assertions')
    results = []
    for path in opt.recordings:
        results.append(replay(path,opt.executable.resolve(),opt.all))
        gc.collect()
    print(json.dumps(dict(ni='26.8', virtualReplay=True,allFrames=opt.all,
                          timebaseVerified=False,externalTriggerVerified=False,files=results),indent=2))
