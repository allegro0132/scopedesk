"""Check the 4, 8 and 16 step bus traces, metadata, and NI preset payloads."""
import argparse
import json
import sys
from hashlib import sha256
from pathlib import Path
from verify_short_grid import MODES, rows, selectors
from tools.verify_analog import SUPPORTED_PRESET_VERSION, unpack_preset
from tools.verify_burst import validate_metadata, decode
from tools.verify_calibration import validate


def board(opt,name,image,traces):
    expected,numeric,digests=selectors(opt,name,image,traces)
    assert len(digests)==30 and len(expected)==1392
    seen=set()
    serial=sha256()
    capture=sha256()
    version=SUPPORTED_PRESET_VERSION
    descriptor=dict(card=name,registryID='0x1c8',version=version)
    total=0
    rejected=0
    pairs={}
    for (mv,b,k),control in expected.items():
        i,up,level,low,high=control[:5]
        pairs.setdefault((mv,b,i,up,low,high),[]).append(k)
    synonyms=0

    def dac(j,code):
        return ((24+j)<<16)|code

    for packet in rows(opt.grid,'normal',image):
        bus,raw=packet.split(b' |',1)
        depth,mv,band,key,i,rising,level,hi,lo,*bias=map(int,bus.split())
        words=[int(x,16) for x in raw.split()]
        tag=(mv,band,key)
        channel,up,reference,low,high,*reverse=expected[tag]
        assert (i,rising,level)==(channel,up,reference) and (hi,lo)==(dac(0,high<<4),dac(1,low<<4))
        assert (depth,tag) not in seen and depth in (4,8,16)
        seen.add((depth,tag))
        zero,plus,minus=zip(*(numeric[((mv,band),j)] for j in range(2)))
        start,finish=(minus,plus) if up else (plus,minus)
        codes=[dac(j,x) for j,x in enumerate(zero) if x!=32768]
        codes.extend(dac(j,x) for j,x in enumerate(start))
        codes.extend(dac(j,finish[j]) for j in (1-i,i))
        codes.extend([dac(i,x) for x in (*reverse,start[i],finish[i])]*(depth-1))
        codes.extend(dac(j,32768) for j,x in enumerate(finish) if x!=32768)
        assert codes==bias,(name,depth,tag,codes,bias)
        assert unpack_preset(words[2]>>32,version)==(mv,band)
        assert words[15]>>56 == (level & 255) and ((words[15]>>48)&255)==1
        aliases=pairs[mv,band,i,up,low,high]
        for alternative in aliases:
            if alternative==key:
                continue
            altered=words[:16]
            altered[2]=(words[2] & (0xffffffff<<32)) | alternative
            try:
                decode(altered,image,name,'0x1c8',version,691*depth)
            except ValueError:
                synonyms+=1
            else:
                raise AssertionError(('other request with identical DAC codes',depth,tag,alternative))
        front=dict(rangeMV=mv,filterMHz=band)
        src=dict(table=descriptor,receipt=words)
        audit=dict(physicalReads=691*depth)
        proof,events,starts=validate_metadata(src,audit,image,front,single=True)
        fields=proof['fields']
        assert len(starts)==len(events[3])==fields['InputRecords']==depth
        assert fields['InputRangeMV']==mv and fields['InputKey']==key
        assert fields['InputPolls']==6*depth-2 and fields['InputEventBytes']==40*depth
        total+=depth
        serial.update(bus+b'\n')
        capture.update(raw+b'\n')

        # Each distinct profile and supported train length must be pinned
        # to its front end. Keep historical 1 Vpp recordings readable.
        if key==33:
            wrong=dict(front,filterMHz=20 if band!=20 else 175)
            old=words[:16]
            old[0]=(words[0] & (0xffffffff<<32)) | (0x51600000+253-5)
            cases=[lambda:validate_metadata(src,audit,image,wrong,single=True)]
            if (mv,band)!=(1000,20):
                cases.append(lambda:decode(old,image,name,'0x1c8',253,691*depth))
                cases.append(lambda:validate_metadata(src,audit,image,front,paired_steps=True))
            else:
                decode(old,image,name,'0x1c8',253,691*depth)
            for col in (2,3,4,5,14,15,16):
                bad=words[:]
                bad[col]^=1<<32 if col==2 else 1
                cases.append(lambda bad=bad:validate_metadata(dict(src,receipt=bad),audit,image,front,single=True))
            for invalid in cases:
                try:
                    invalid()
                except ValueError:
                    rejected+=1
                else:
                    raise AssertionError((name,depth,tag))
    assert total==38976 and seen=={(d,t) for t in expected for d in (4,8,16)}
    assert synonyms>0
    return dict(card=name,numericSHA256=sha256(image).hexdigest(),trains=len(seen),references=total,
                distinctDACPairs=len(pairs),ambiguousGroups=sum(len(ids)>1 for ids in pairs.values()),
                equivalentRequestChangesRejected=synonyms,
                serialSHA256=serial.hexdigest(),receiptsSHA256=capture.hexdigest(),
                malformedRejected=rejected,blockedBeforeIO=3*708)


def main(opt):
    reports=[]
    traces={}
    if opt.traces:
        for mode in MODES:
            doc=json.loads((opt.traces/f'trace-{mode}.json').read_bytes())
            assert doc['selector']==10 and len(doc['boards'])==2
            traces[mode]=doc
    for name in 'AB':
        table=json.loads((opt.archive/f'v{opt.session}-{name}-calibration.json').read_bytes())
        image=validate(table,name,table['registryID'],opt.session)
        reports.append(board(opt,name,image,traces))
    assert reports[0]['numericSHA256']!=reports[1]['numericSHA256']
    out=dict(session=opt.session,source='virtual',boards=reports,physicalInputsVerified=False,
             trainCounts=[4,8,16],niPresetReplay=bool(traces),trains=8352,references=77952)
    if traces:
        out['traceSHA256']={m:sha256((opt.traces/f'trace-{m}.json').read_bytes()).hexdigest() for m in MODES}
    return out


if __name__=='__main__':
    if not __debug__:
        sys.exit('assertions required')
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--session',type=int,required=True)
    for name in ['archive','planner','grid','traces']:
        parser.add_argument('--'+name,type=Path,required=name!='traces')
    print(json.dumps(main(parser.parse_args()),sort_keys=True,indent=2))
