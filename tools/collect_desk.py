"""Archive a ScopeDesk in-process receipt without opening a user client.

Live import accepts only the exact private ScopeDesk directory. Offline checks
use the local archive, never the absolute path stored by the original host.
"""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import stat
import struct
import sys
from uuid import UUID

if __package__:
    from .verify_session import require
    from .verify_native import NativePair
else:
    from verify_session import require
    from verify_native import NativePair

HEADER = 65536
FAST_SIZE = HEADER + 106 * 500864
EDGE_LIMIT = 1 << 20


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True,
                      allow_nan=False, separators=(',', ':')).encode()


def unique(fields):
    obj = dict(fields)
    require(len(obj)==len(fields), 'repeated field')
    return obj


def decode(raw):
    return json.loads(raw, object_pairs_hook=unique)


def round_suffix(version, full, round_no):
    require(type(round_no) is int and 1<=round_no<=(4 if full and version>=101 else 1),
            'invalid round for this driver or acquisition mode')
    return '' if round_no==1 else f'-{round_no}'


def checked_path(receipt, name, version, full, digest, parent=None, round_no=1):
    suffix = round_suffix(version,full,round_no)
    require(name in ('A', 'B') and type(receipt) is dict, 'invalid card or receipt')
    session = receipt['sessionID']
    require(type(session) is str and str(UUID(session)).upper() == session
            and UUID(session).version == 4, 'session UUID')
    require(type(digest) is str and re.fullmatch('[a-f0-9]{64}', digest), 'calibration digest')
    filename = name + ('.pxfast' if full else '.pxedge')
    path = Path(receipt['file'])
    require(path.is_absolute() and '..' not in path.parts and len(path.parts) >= 7 and
            path.parts[-6:]==('Library', 'Application Support', 'ScopeDesk', 'SD200', session, filename),
            'unexpected ScopeDesk path')
    if parent is not None:
        require(path==parent/session/filename, 'file outside this account')
    expected = dict(applicationVersion=version, transport='inProcess',
                    action=('full-' if full else 'edge-')+name.lower()+suffix, card=name, sessionID=session,
                    file=str(path), sections=[name+'1',name+'2'], pagesPerSection=22 if full else 1,
                    referencePage=11 if full else 1, groupsPerSection=2639936 if full else 2048,
                    tableSHA256=digest)
    if (full and version>=99) or (not full and version>=249):
        key=receipt.get('triggerChoice')
        require(type(key) is int and 1<=key<=68, 'missing or invalid trigger choice')
        expected['triggerChoice']=key
    require(canonical(receipt)==canonical(expected), 'ScopeDesk receipt mismatch')
    return path


def checked_receipt(pair, name, full, local=False, round_no=1):
    suffix = round_suffix(pair.version,full,round_no)
    receipt = pair.read(name+'-desk'+suffix)
    digest = pair.read(name+'-front')['tableSHA256']
    parent = (Path.home()/'Library/Application Support/ScopeDesk/SD200').resolve(strict=True) if local else None
    path = checked_path(receipt, name, pair.version, full, digest, parent, round_no)
    if name=='B':
        same = pair.read('A-desk'+suffix)['sessionID']==receipt['sessionID']
        require(same==full, 'ScopeDesk session pairing')
    for earlier in range(1,round_no):
        prior = round_suffix(pair.version,full,earlier)
        previous = pair.read('A-desk'+prior)['sessionID']
        require(pair.read('B-desk'+prior)['sessionID']==previous!=receipt['sessionID'],
                'unpaired or reused ScopeDesk session')
    return path


def read_record(path, full, *, paired=False, burst=False, steps=4):
    # Never follow a symlink or block on a FIFO. Size and identity must
    # remain unchanged across the read, including the sub-page header.
    require(not paired or full, 'paired capture needs complete packet stream')
    require(type(steps) is int and (paired and steps in (4,8,16) if burst else steps==4), 'paired step count')
    limit = (2*HEADER + steps*106*500864 if burst else 2*FAST_SIZE if paired else FAST_SIZE if full else EDGE_LIMIT)
    require(path.resolve(strict=True)==path.absolute(), 'redirected file')
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), 'rb') as fd:
        s = os.fstat(fd.fileno())
        require(stat.S_ISREG(s.st_mode) and 0<s.st_size<=limit and
                (not full or s.st_size==limit), 'record size or type')
        payload = fd.read(limit+1)
        t = os.fstat(fd.fileno())
        require(len(payload)==s.st_size==t.st_size and s.st_mtime_ns==t.st_mtime_ns and
                os.path.samestat(s,path.lstat()), 'record changed while reading')
    return payload


def header(raw):
    require(len(raw)==FAST_SIZE and raw[:8]==b'SD200F01', 'full file')
    size, = struct.unpack_from('<Q',raw,8)
    require(0<size<=HEADER-48 and not any(raw[48+size:HEADER]), 'header length')
    body = raw[48:48+size]
    require(sha256(body).digest()==raw[16:48], 'header hash')
    doc = decode(body)
    require(canonical(doc)==body and set(doc)=={'source','summary'}, 'header encoding')
    return doc


def check_trigger(pair, name, doc, round_no=1):
    suffix=round_suffix(pair.version,True,round_no)
    source=doc['source']
    if pair.version>=101:
        actual=source['round']['number']
        require(type(actual) is int and actual==round_no,'round mismatch')
    else:
        require('round' not in source,'unexpected round')
    if pair.version>=100:
        configured=source['front']['meta'][5]
        recorded=source['edge']['meta'][6]
        require(type(configured) is int and type(recorded) is int and
                configured>>48==recorded>>48 and configured>>48 in ((1000,2000,5000,10000) if pair.version>=103 else (1000,10000)), 'changed input range')
    if pair.version>=99:
        key=pair.read(name+'-desk'+suffix)['triggerChoice']
        selected=doc['summary'].get('triggerChoice')
        packed=doc['source']['edge']['meta'][4]
        require(type(selected) is int and type(packed) is int and key==selected==((packed>>16)&0xffff)
                and packed&0xffff==(key-1)&1 and packed>>32==int((key-1)&2==0), 'trigger mismatch')


def check_short_trigger(pair, name, doc):
    if pair.version<249:
        return
    key=pair.read(name+'-desk')['triggerChoice']
    require(type(key) is int and 1<=key<=68, 'missing short record choice')
    meta=doc['edge']['meta']
    member=(key-1)%4
    expected=(member%2)|(key<<16)|(int(member<2)<<32)
    require(type(meta) is list and len(meta)==16 and type(meta[4]) is int and meta[4]==expected and
            type(meta[15]) is int and meta[15]==1250<<32, 'short record trigger choice')


def evidence(pair, name, full, round_no=1):
    suffix = round_suffix(pair.version,full,round_no)
    # The waveform itself is independently validated in verify_{edge_record,full_analog}.
    checked_receipt(pair,name,full,round_no=round_no)
    path = pair.path('fast'+suffix,'')/(name+'.pxfast') if full else pair.path(name,'.pxedge')
    raw = read_record(path,full)
    if full:
        doc=header(raw)
        check_trigger(pair,name,doc,round_no)
        require(canonical(doc['summary'])==canonical(pair.read(name+'-full'+suffix)), 'full summary')
    else:
        parsed=decode(raw)
        check_short_trigger(pair,name,parsed)
        require(canonical(parsed)==canonical(pair.read(name+'-capture-cache'))
                ==canonical(pair.read(name+'-capture')), 'saved record differs from cache')
    return dict(transport='inProcess', fileSHA256=sha256(raw).hexdigest(), bytes=len(raw),
                sections=2, pagesPerSection=22 if full else 1, referencePage=11 if full else 1)


def collect(pair, name, full, round_no=1):
    suffix = round_suffix(pair.version,full,round_no)
    original = checked_receipt(pair,name,full,local=True,round_no=round_no)
    require(original.parent.stat().st_mode & 0o077 == 0 and
            original.parent.stat().st_uid == os.getuid(), 'session permissions')
    raw = read_record(original,full)
    if full:
        doc = header(raw)
        check_trigger(pair,name,doc,round_no)
        require(doc['source']['source']=='directDMA' and doc['source']['table']['card']==name and
                doc['source']['table']['version']==pair.version, 'wrong full record')
        folder = pair.path('fast'+suffix,'')
        if name=='A':
            folder.mkdir(mode=0o700)
        require(folder.resolve(strict=True)==folder.absolute() and folder.is_dir(), 'fast directory')
        destination = folder/(name+'.pxfast')
        report = pair.path(name+'-full'+suffix)
        payload = canonical(doc['summary'])+b'\n'
    else:
        parsed = decode(raw)
        check_short_trigger(pair,name,parsed)
        payload = pair.path(name+'-capture-cache').read_bytes()
        require(canonical(parsed)==canonical(decode(payload)) and parsed['source']=='driverCache' and
                parsed['table']['card']==name and parsed['table']['version']==pair.version, 'wrong cached record')
        destination = pair.path(name,'.pxedge')
        report = pair.path(name+'-capture')
    require(not report.exists() and not destination.exists(), 'existing output')
    with destination.open('xb') as f:
        f.write(raw)
    with report.open('xb') as f:
        f.write(payload)
    return evidence(pair,name,full,round_no)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path)
    parser.add_argument('version',type=int)
    parser.add_argument('mode',choices=('edge','full'))
    parser.add_argument('card',choices=('A','B'))
    parser.add_argument('--round',dest='round_no',type=int,choices=range(1,5),default=1)
    args=parser.parse_args()
    try:
        os.umask(0o077)
        require(args.version>=95, 'unsupported host')
        pair=NativePair(args.version,args.root)
        print(json.dumps(collect(pair,args.card,args.mode=='full',args.round_no),indent=2))
    except (ValueError,OSError,KeyError,TypeError,OverflowError,struct.error) as exc:
        sys.exit(f'ScopeDesk archive failed: {exc}')
