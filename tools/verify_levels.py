"""Verify fixed-offset level estimates and optional raw CSV columns offline."""
import argparse
from array import array
from hashlib import sha256
from io import BytesIO
import json
import math
from pathlib import Path
import struct
import sys

if __package__:
    from .verify_buffer_pages import PAGES as BUFFER_PAGES
    from .verify_reference_time import virtual_bindings
    from .verify_manual import read_file as read_manual, held_row
    from .verify_input import read_file, HEADER, PAGE, PRE, require
    from .verify_sense import positions, settings, Key, HIGH_Z, DC
else:
    from verify_buffer_pages import PAGES as BUFFER_PAGES
    from verify_reference_time import virtual_bindings
    from verify_manual import read_file as read_manual, held_row
    from verify_input import read_file, HEADER, PAGE, PRE, require
    from verify_sense import positions, settings, Key, HIGH_Z, DC

GROUPS=2639936
RADIUS=4096
PART=960000
CSV=b'sample,L0_signed10,L1_signed10,L2_signed10,L3_signed10\n'


def same(actual,expected):
    if type(expected) is float:
        return (type(actual) in (int,float) and abs(actual)<1e14 and
                math.isclose(actual,expected,rel_tol=1e-13,abs_tol=1e-10))
    if type(actual) is not type(expected):
        return False
    if isinstance(expected,dict):
        return actual.keys()==expected.keys() and all(same(actual[k],v) for k,v in expected.items())
    if isinstance(expected,list):
        return len(actual)==len(expected) and all(map(lambda a,b:same(a,b),actual,expected))
    return actual==expected


def conversion(data,offsets,inputs,mask,term):
    rows,controls=positions()
    table=[]
    for i,(mv,band) in enumerate(inputs):
        ohms,coupling,bw=held_row(i,mv,band,mask,term)
        def get(k,code='f'):
            return struct.unpack_from('<'+code,data,rows[Key(k,i,4,ohms,coupling,bw,mv)])[0]
        key=(114,tuple(sorted({0xb0:2*i,0x40:float(ohms),0x58:mv/1000}.items())))
        slope=struct.unpack_from('<f',data,controls[key])[0]
        dac=offsets[i]
        scale=1000*get(12)/1024
        bias=1000*(get(13)+(get(11,'I')-dac)/slope)
        table.append(dict(input=i,columns=[2*i,2*i+1],offsetDAC=dac,mvPerCode=scale,zeroMV=bias))
    return table


def levels(info,config):
    data=info['data']
    front=info['front']
    mixed='rangesMV' in front
    local='key' not in config
    if mixed:
        require(info['version']>=(151 if local else 152),'unsupported split acquisition')
        spans,bands=front['rangesMV'],front['filtersMHz']
        require(len(spans)==len(bands)==2,'incomplete range selection')
        inputs=list(zip(spans,bands))
    else:
        inputs=[(front['rangeMV'],front['filterMHz'])]*2
    mv,band=inputs[0]
    if local:
        cal=config  # verified from the table and both fixed-center commands
    else:
        cal,volts,_,_=settings(data,mv,config['key'],band,version=info['version'],receive=True,
                               other=inputs[1] if mixed else None)
    control=cal.get('listenerKey',cal.get('fields',{}).get('InputKey',0)) if local else cal['key']
    term,mask=divmod(control>>24,4)
    table=conversion(data,cal['offsetDAC'],inputs,mask,term)
    result=dict(card=info['name'],registryID=info['rid'],origin=info['origin'],version=info['version'],
                tableSHA256=info['tableHash'],rangeMV=mv,bandMHz=band,groupsPerSlot=GROUPS,
                searchRadius=0 if local else RADIUS,physicalChannelsVerified=False,voltageVerified=False,
                timebaseVerified=False,scales=table,slots=[])
    if info.get("virtual"):
        result["simulated"]=True
    if mixed:
        result.update(rangesMV=spans,bandsMHz=bands)
    if term or mixed:
        paths=[held_row(i,*inputs[i],mask,term) for i in (0,1)]
        if term:
            result['impedanceOhms']=[p[0] for p in paths]
        result['bandwidthMHz']=[p[2] for p in paths]
    if mask:
        result['coupling']=['AC' if mask&(1<<i) else 'DC' for i in (0,1)]
    if not local or mixed or cal.get('listenerKey'):
        tag=(control>>16)&255
        if tag:
            result['requestedOffsetMV']=[(step-4)*inputs[i][0]/32. for i,step in enumerate(divmod(tag-128,9))]
    if not local:
        result['comparator']=dict(input=cal['input'],rising=cal['rising'],requestedMV=cal['levelMV'],
                                  lowDAC=cal['lowDAC'],highDAC=cal['highDAC'],
                                  lowMV=1000*volts[0],highMV=1000*volts[1])
        percent=(0,1,5,10)[(control>>10)&3]
        if percent:
            result['comparator']['requestedHysteresisMV']=inputs[cal['input']][0]*percent/100.
    return result


def measure(samples,lane,plan,pre=PRE):
    scale=plan['scales'][lane//2]
    codes=array('h',(w>>6 for w in samples[lane::4]))
    require(len(codes)==GROUPS and -512<=min(codes)<=max(codes)<=511,'raw column shape')
    total=sum(codes)
    energy=sum(q*q for q in codes)
    gain,zero=scale['mvPerCode'],scale['zeroMV']
    mean=zero+gain*total/GROUPS
    ac=gain*math.sqrt(GROUPS*energy-total**2)/GROUPS
    low,high=min(codes),max(codes)
    row=dict(column=lane,input=lane//2,minCode=low,maxCode=high,
             atMinRail=codes.count(-512),atMaxRail=codes.count(511),sum=total,
             sumOfSquares=energy,meanMV=mean,acRMSMV=ac,rmsMV=math.hypot(ac,mean),
             peakToPeakMV=gain*(high-low))
    edge=plan.get('comparator')
    if edge and lane//2==edge['input']:
        hits=[]
        armed=False
        for j in range(-RADIUS,RADIUS+1):
            x=codes[pre+j]*gain+zero
            if edge['rising']:
                arm,cross=x<=edge['lowMV'],x>=edge['highMV']
            else:
                arm,cross=x>=edge['highMV'],x<=edge['lowMV']
            if arm:
                armed=True
            if cross and armed:
                hits.append(j)
                armed=False
        row['crossings']=len(hits)
        if hits:
            row['closestCrossingGroups']=min(hits,key=abs)
    return row


def read(source,*,extra=None):
    suffix=source.suffix.lower()
    depths=(1,2,4,8,16) if suffix=='.pxinput' else (2,4,8,16) if suffix=='.pxmanual' else (2,)
    pages={53*n for n in depths}
    if suffix=='.pxmanual':
        pages.add(BUFFER_PAGES)
    require(suffix in ('.pxinput','.pxpassive','.pxmanual') and source.is_file() and not source.is_symlink()
            and source.stat().st_size in (HEADER+n*PAGE for n in pages),'fixed input file required')
    info={}
    retained=[]
    with source.open('rb') as f:
        if suffix=='.pxmanual':
            meta=read_manual(f,context=info,retain=retained)
            if extra is not None and info['version']>=133 and len(meta['referenceTicks'])==2:
                number=meta['round']
                group=dict(number=number,previousReference=meta['previousReference'],
                           initialRecords=meta['initialRecords'])
                if number>1:
                    group.update(previousReceiver=0x3c076)
                extra['captureRound']=group
        else:
            meta=read_file(f,fixture=suffix=='.pxpassive',context=info,retain=retained)
    info['virtual']=virtual_bindings(dict(source=info['origin'],bindings=meta.get('bindings'),
                                          table=dict(card=info['name'],registryID=info['rid'])))
    return slot_levels(info,meta['receipt'],meta['referenceTicks'],retained)


def listener(source,fixture=False):
    """Rebuild B only from a checked A+B recording with a held listener front."""
    if __package__:
        from . import verify_paired as joint
    else:
        import verify_paired as joint
    require(source.suffix.lower()=='.pxjoint' and source.is_file() and not source.is_symlink()
            and source.stat().st_size in joint.PAIRED_SIZES,'paired recording required')
    retained=[]
    data=source.read_bytes()
    fixed=data[:8] in joint.FIXED_FILES
    burst=data[:8] in joint.STEP_FILES
    slots=joint.STEP_FILES.get(data[:8],joint.FIXED_FILES.get(data[:8],2))
    if fixed:
        if __package__:
            from .verify_joint_input import verify as verify_inputs
        else:
            from verify_joint_input import verify as verify_inputs
        report=verify_inputs(BytesIO(data),fixture,retain=retained)
    else:
        report=joint.verify(BytesIO(data),fixture,retain=retained)
    version=report['version']
    require(version>=127 and 'listenerFront' in report and len(retained)==slots*2,
            'no measured listener front in this version')
    witness=report['listenerFront']
    src=joint.header(data[:joint.HEADER],fixed=fixed,burst=burst,input_slots=slots if fixed else None)['source']
    card=src['b']
    rid=report['registryIDs'][1]
    raw=joint.validate(card['table'],'B',rid,version)
    info=dict(name='B',rid=rid,virtual=virtual_bindings(src),origin='fixture' if fixture else 'directDMA',
              version=version,data=raw,tableHash=report['tableSHA256'][1],
              first=report['firstGroups'][1],
              front=dict(rangeMV=witness['rangeMV'],filterMHz=witness['bandMHz']))
    require(sha256(raw).hexdigest()==info['tableHash'] and
            [sha256(s).hexdigest() for s in retained[slots:]]==report['summaries'][1]['dataSHA256'],
            'listener table or retained digests')
    return slot_levels(info,dict(offsetDAC=witness['offsetDAC'],listenerKey=witness.get('listenerKey',0)),
                       report['referenceTicks'][1],retained[slots:],listener_count=slots)


def slot_levels(info,config,references,retained,*,listener_count=None):
    if listener_count is not None:
        require(info['name']=='B' and 'listenerKey' in config and listener_count in (2,4,8,16)
                and (listener_count==2 or info['version']>=(200 if listener_count==4 else 264)),'listener context')
    n=listener_count if listener_count is not None else config.get('fields',{}).get('InputTarget',2)
    require(n in (1,2,4,8,16) and len(retained)==len(references)==len(info['first'])==n,'record count')
    result=levels(info,config)
    pre=info.get('pre',PRE)
    for i,data in enumerate(retained):
        raw=array('h')
        raw.frombytes(data)
        if sys.byteorder!='little':
            raw.byteswap()
        require(len(raw)==4*GROUPS and all(not w&63 for w in raw),'unaligned sample')
        first=info['first'][i]
        result['slots'].append(dict(record=i+1,firstGroup=first,referenceGroup=first+pre,
                                     referenceTicks=str(references[i]),
                                     dataSHA256=sha256(data).hexdigest(),
                                     lanes=[measure(raw,j,result,pre) for j in range(4)]))
    return result,retained


def audit_parts(path,expected,data):
    require(path.is_dir() and not path.is_symlink(),'CSV directory')
    index=path/'index.json'
    require(index.is_file() and not index.is_symlink() and index.stat().st_size<100000,'CSV index')
    report=json.loads(index.read_bytes())
    files={index.name}
    parts=[]
    card=expected['card']
    for slot,raw in zip(expected['slots'],data):
        label=card+str(slot['record'])
        for part,offset in enumerate(range(0,GROUPS,PART),1):
            n=min(PART,GROUPS-offset)
            name=f"v{expected['version']}-{label}-{part:03d}.csv"
            file=path/name
            require(file.is_file() and not file.is_symlink() and file.stat().st_size<=n*40+len(CSV),name)
            checksum=sha256()
            with file.open('rb') as f:
                require(f.read(len(CSV))==CSV,name+' column order')
                checksum.update(CSV)
                for start in range(offset,offset+n,8192):
                    stop=min(offset+n,start+8192)
                    block=raw[8*start:8*stop]
                    rows=struct.iter_unpack('<hhhh',block)
                    payload=b''.join(b'%d,%d,%d,%d,%d\n'%(j,a>>6,b>>6,c>>6,d>>6)
                                     for j,(a,b,c,d) in enumerate(rows,slot['firstGroup']+start))
                    require(f.read(len(payload))==payload,f'{name} group block {start}')
                    checksum.update(payload)
                require(not f.read(1),name+' trailing bytes')
            files.add(name)
            parts.append(dict(file=name,label=label,firstGroup=slot['firstGroup']+offset,groups=n,
                              referenceGroup=slot['referenceGroup'],internalPattern=False,csvSHA256=checksum.hexdigest()))
    require({p.name for p in path.iterdir()}==files,'unexpected export files')
    return report,parts


def audit_export(path,source,expected,data,*,extra=None):
    report,parts=audit_parts(path,expected,data)
    e=expected.get('comparator')
    kind='passiveFixture' if expected['origin']=='fixture' else 'input' if e else 'manual'
    want=dict(version=expected['version'],source=source.name,sourceKind=kind,encoding='signed10',
              sourceSHA256=sha256(source.read_bytes()).hexdigest(),calibrated=False,
              timebaseVerified=False,physicalChannelsVerified=False,parts=parts,
              centered=expected,**(extra or {}))
    if e:
        want['analogTrigger']=dict(input=e['input'],rising=e['rising'],levelMV=e['requestedMV'],divisor=1,
                                   requestedBandwidthMHz=expected.get('bandwidthMHz',[expected['bandMHz']]*2)[e['input']],
                                   requestedRangeMV=expected.get('rangesMV',[expected['rangeMV']]*2)[e['input']])
    require(same(report,want),'index, frequency, raw code or recomputed scale mismatch')


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('file',type=Path)
    ap.add_argument('--levels',type=Path,help='compare with PXIeHost lanes-levels or listener-levels')
    ap.add_argument('--fixture',action='store_true',help='use only for a paired simulation')
    ap.add_argument('--csv',type=Path,help='compare every signed code and absolute group')
    args=ap.parse_args()
    extra={}
    if args.file.suffix.lower()=='.pxjoint':
        require(not args.csv,'use package_paired.py for eight-column CSV')
        expected,raw=listener(args.file,args.fixture)
    else:
        require(not args.fixture,'--fixture requires a paired simulation')
        expected,raw=read(args.file,extra=extra)
    if args.levels:
        require(args.levels.stat().st_size<100000 and same(json.loads(args.levels.read_bytes()),expected),
                'independent level report mismatch')
    if args.csv:
        audit_export(args.csv,args.file,expected,raw,extra=extra)
    print(json.dumps(expected,sort_keys=True,indent=2,allow_nan=False))


if __name__=='__main__':
    try:
        main()
    except (ValueError,OverflowError,KeyError,TypeError,OSError,IndexError,struct.error) as exc:
        sys.exit('Invalid fixed-offset data: '+str(exc))
