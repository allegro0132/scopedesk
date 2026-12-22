"""Validate SD200 ADC readback and the retained numeric image offline."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import sys

if __package__:
    from .verify_calibration import NativePair, validate, inspect_pair, require
else:
    from verify_calibration import NativePair, validate, inspect_pair, require


def verify(report,data,name,rid,version):
    require(type(version) is int and version>=92 and name in ('A','B') and
            type(rid) is str and 0<int(rid,16)<1<<64 and hex(int(rid,16))==rid,'ADC identity')
    require(set(report)=={'tableSHA256','card','registryID','meta'} and
            report['card']==name and report['registryID']==rid and
            report['tableSHA256']==hashlib.sha256(data).hexdigest(),'ADC association')
    words=report['meta']
    require(type(words) is list and len(words)==16 and
            all(type(v) is int and 0<=v<1<<64 for v in words),'ADC reply')
    low=[i&0xffffffff for i in words]
    high=[i>>32 for i in words]
    polls=high[6]
    require(words[:3]==[0x51600000+version-5,int(rid,16),6<<32] and
            low[5]==0x6003 and high[5] in range(0x3fff00,0x3fff05) and
            low[6]==28 and 8<=polls<=516 and high[7]==1024,'ADC state')
    responses=46+polls
    require(low[7]==responses and low[3]==2*37+3*responses and
            2*37+4*responses<=high[4]<=2600 and high[3]==92+responses+high[4]<=3072
            and 500<=low[4]<100000,'ADC bus counters')
    rows=[]
    for i in range(4):
        current=high[8+i]
        old=low[8+i]
        values=[struct.unpack_from('<I',data,off+4*i)[0] for off in (18048,18144,18240)]
        mask=high[12+i]
        require(max(values)<1024 and old<1<<30 and
                current==low[12+i]==sum(x<<(10*k) for k,x in enumerate(values)) and
                mask>>8==0xa8 and (mask>>4)&15==7,'ADC core '+str(i))
        rows.append(dict(adc=i,previous=[(old>>i)&1023 for i in (0,10,20)],
                         readback=values,previousTrimmer=mask&15,trimmer=7))
    require(not any(all(r['readback']==[v]*3 for r in rows) for v in (0,1023)),'ADC blank')
    return (dict(cores=rows,writes=low[3],reads=high[3],elapsedUS=low[4],mailboxReads=polls,
                 tableSHA256=report['tableSHA256'],selector=high[5]&255,pciRestored=True),
            dict(TrimStage=6,TrimFailure=0,TrimReady=1,TrimFlags=0x6003,TrimBefore=15,
                 TrimAfter=15,TrimApplied=15,TrimRestored=1,TrimStatus=polls,TrimWrites=low[3]))


def inspect_trims(pair,result,through='B'):
    result['adcTrims']={}
    for name,rid in zip('AB',pair.ids):
        data=validate(pair.read(name+'-calibration'),name,rid,pair.version)
        report=pair.read(name+'-adc-trim')
        require(pair.read(name+'-adc-trim-cache')==report,'ADC cache mismatch')
        info,fields=verify(report,data,name,rid,pair.version)
        require(not pair.last[name].keys() & fields.keys(),name+' ADC reuse')
        pair.last[name].update(fields)
        pair.snapshot('trim-'+name.lower(),aligned=True)
        result['independentSnapshots']+=1
        result['adcTrims'][name]=info
        if name==through:
            return
    raise ValueError('ADC order')


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path,nargs='?',default=Path('build'))
    parser.add_argument('--version',type=int,default=92)
    parser.add_argument('--through',choices=('A','B'),default='B')
    parser.add_argument('--table',type=Path)
    parser.add_argument('--report',type=Path)
    args=parser.parse_args()
    try:
        if args.table or args.report:
            require(args.table and args.report,'supply both table and report')
            table=json.loads(args.table.read_bytes())
            report=json.loads(args.report.read_bytes())
            ids=table['card'],table['registryID'],table['version']
            result,_=verify(report,validate(table,*ids),*ids)
        else:
            pair=NativePair(args.version,args.root)
            result=pair.run()
            inspect_pair(pair,result)
            inspect_trims(pair,result,args.through)
        print(json.dumps(result,indent=2))
    except (OSError,KeyError,TypeError,ValueError,IndexError,struct.error) as error:
        sys.exit(f'ADC validation failed: {error}')
