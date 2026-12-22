"""Compare four full-rate local-reference rounds without assuming input-to-lane order."""
import argparse
from array import array
from collections import Counter
import json
from pathlib import Path
import sys

if __package__:
    from .verify_manual import offset_steps, read_file, verify_binding, require
    from .verify_stream_codes import channel, predicted, response
else:
    from verify_manual import offset_steps, read_file, verify_binding, require
    from verify_stream_codes import channel, predicted, response


def capture(root, version, card, number, history):
    suffix='' if number==1 else f'-{number}'
    proof=history[f'manual{suffix}-{card.lower()}']
    retained=[]
    context={}
    with (root/f'v{version}-{card}{suffix}.pxmanual').open('rb') as file:
        item=read_file(file,context=context,retain=retained)
    report=item['receipt']
    require(report==proof['report'] and item['summary']==proof['recording'] and
            context['version']==version and context['name']==card and item['round']==number and
            item['previousReference']==proof['previousReference'] and
            item['referenceTicks'][-1]==proof['lastReference'],'different source')
    key=report['fields']['InputKey']
    require(key<1<<24 and 'rangesMV' not in context['front'],'single range high impedance DC required')
    steps=offset_steps(key,version)
    if number in (1,4):
        require(steps==(0,0),'missing baseline')
    else:
        require(2<=abs(steps[number-2])<=4 and steps[3-number]==0,'independent DAC step required')
    groups=item['summary']['retainedBytes']//16
    require(len(retained)==2 and groups==2639936,'slot size')
    per_slot=[]
    hist=[Counter() for _ in range(4)]
    for section in retained:
        block=array('h',section)
        if sys.byteorder!='little':
            block.byteswap()
        lanes=[]
        for i in range(4):
            counts=Counter(block[i::4])
            lanes.append(channel(i,counts,groups))
            hist[i].update(counts)
        per_slot.append(dict(lanes=lanes))
    return context['data'],dict(round=number,rangeMV=report['rangeMV'],filterMHz=report['bandMHz'],
        offsets=report['offsetDAC'],steps=list(steps),tableSHA256=context['tableHash'],
        dataSHA256=item['summary']['dataSHA256'],groups=2*groups,slots=per_slot,
        lanes=[channel(i,c,2*groups) for i,c in enumerate(hist)])


def compare(samples,data):
    require(len(samples)==4 and [s['round'] for s in samples]==[1,2,3,4] and
            len({(s['rangeMV'],s['filterMHz'],s['tableSHA256']) for s in samples})==1 and
            samples[0]['offsets']==samples[3]['offsets'] and
            all(samples[i+1]['offsets'][1-i]==samples[0]['offsets'][1-i] for i in range(2)),
            'front-end settings changed')
    deltas=[predicted(data,samples[i+1],i,samples[0]) for i in range(2)]
    result=response(samples,deltas)
    parts=[response([s['slots'][i] for s in samples],deltas) for i in range(2)]
    ids=[lane['internalInput'] for lane in result['lanes']]
    result['consistent'] &= all(p['consistent'] and
        [lane['internalInput'] for lane in p['lanes']]==ids for p in parts)
    result.update(slotChecks=parts,runs=samples)
    return result


def audit(root,version):
    binding=verify_binding(root,version)
    history=binding.get('localHistory',{})
    require(len(history)==8,'need all four rounds on both cards')
    out={}
    for card in 'AB':
        pairs=[capture(root,version,card,j,history) for j in range(1,5)]
        require(all(table==pairs[0][0] for table,_ in pairs),'different calibration')
        out[card]=compare([r for _,r in pairs],pairs[0][0])
    return out


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('archive',type=Path)
    ap.add_argument('--version',required=True,type=int)
    args=ap.parse_args()
    checks=audit(args.archive,args.version)
    print(json.dumps(checks,indent=2,sort_keys=True,allow_nan=False))
    sys.exit(0 if all(c['consistent'] for c in checks.values()) else 1)
