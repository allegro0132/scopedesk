"""Check each board CSV independently against its signed 10-bit DMA words."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
from struct import iter_unpack
from zipfile import ZipFile,ZIP_DEFLATED

if __package__:
    from .verify_duo import verify,require,regular,encoded
    from .verify_ring import HEADER,FRAME,STEP,FLOW_PROFILES,logical_block
else:
    from verify_duo import verify,require,regular,encoded
    from verify_ring import HEADER,FRAME,STEP,FLOW_PROFILES,logical_block


TITLE=b'sample,L0_signed10,L1_signed10,L2_signed10,L3_signed10\n'
PART=8*32


def payload(data,info):
    # The CSV contains logical groups. Read every physical copy even
    # when that frame contributes no new samples to the output.
    entire=sha256(data.read(HEADER))
    retained=sha256()
    carry=b''
    circular=info['requestedSeconds'] in FLOW_PROFILES
    for i in range(info['frames']):
        raw=data.read(FRAME)
        require(len(raw)==FRAME,'missing frame')
        entire.update(raw)
        codes,carry=logical_block(i,circular,raw[320:-16],carry)
        if codes:
            require(len(codes)==STEP,'partial logical block')
            retained.update(codes)
            yield codes
    require(not carry and not data.read(1),'incomplete or extra frame')
    require(entire.hexdigest()==info['fileSHA256'] and retained.hexdigest()==info['retainedSHA256'],
            'member changed during CSV verification')


def check_part(data,rows,first,n):
    digest=sha256()
    require(rows.readline(128)==TITLE,'CSV header')
    digest.update(TITLE)
    group=first
    for _ in range(n):
        codes=next(data,None)
        require(codes is not None,'missing logical block')
        batch=bytearray()
        for a,b,c,d in iter_unpack('<hhhh',codes):
            batch+=b'%d,%d,%d,%d,%d\n'%(group,a>>6,b>>6,c>>6,d>>6)
            group+=1
        require(rows.read(len(batch))==batch,'CSV values or row numbering')
        digest.update(batch)
    require(not rows.read(1),'extra data after last group')
    return group,digest.hexdigest()


def unique(pairs):
    d=dict(pairs)
    require(len(d)==len(pairs),'repeated field')
    return d


def verify_export(file,folder,fixture=False):
    info=verify(file,fixture=fixture)
    index=info['index']
    version=index['probeVersion']
    n=index['groupsPerCard']//(STEP//8)
    parts=[]
    index_file=folder/'index.json'
    regular(index_file,128*1024)
    serialized=index_file.read_bytes()
    paths={file.name:file,'index.json':index_file}
    hashes={file.name:info['manifestSHA256'],'index.json':sha256(serialized).hexdigest()}
    for name in 'AB':
        source=file.parent/(name+'.pxstream')
        paths[source.name]=source
        hashes[source.name]=info['cards'][name]['fileSHA256']
        label=name+'S'
        start=0
        with source.open('rb') as data:
            blocks=payload(data,info['cards'][name])
            for i in range(0,n,PART):
                count=min(PART,n-i)
                csv=folder/f'v{version}-{label}-{i//PART+1:03}.csv'
                regular(csv,40*1024*1024)
                with csv.open('rb') as rows:
                    end,digest=check_part(blocks,rows,start,count)
                parts.append(dict(file=csv.name,label=label,firstGroup=start,groups=end-start,
                                  internalPattern=False,csvSHA256=digest))
                start=end
                paths[csv.name]=csv
                hashes[csv.name]=digest
            require(start==index['groupsPerCard'] and next(blocks,None) is None,'extra or missing sample')
    wanted=dict(version=version,source=file.name,sourceKind='duoFixture' if fixture else 'duo',
                sourceSHA256=hashes[file.name],encoding='signed10',calibrated=False,timebaseVerified=False,
                physicalChannelsVerified=False,parts=parts,duo=index)
    require(encoded(wanted)==encoded(json.loads(serialized,object_pairs_hook=unique)),'incorrect export index')
    require({p.name for p in folder.iterdir()}=={'index.json'}|{p['file'] for p in parts},'extra files')
    return info,paths,hashes


def front_evidence(manifest,index,fixture=False):
    """Include only a complete, independently verified pair of front-end plans."""
    if 'fronts' not in index:
        return {}
    paths=[manifest.with_name(k+'-front.json') for k in 'AB']
    if not any(p.exists() or p.is_symlink() for p in paths):
        return {}
    if __package__:
        from .verify_stream_levels import evidence
    else:
        from verify_stream_levels import evidence
    raw={}
    for p in paths:
        regular(p,262144)
        raw[p.name]=p.read_bytes()
    levels=evidence(manifest,fixture)
    require(len(levels)==2 and [row['card'] for row in levels]==['A','B'],'missing pair of verified plans')
    for i,(p,row) in enumerate(zip(paths,levels)):
        f=index['fronts'][i]
        require(row['planSHA256']==sha256(raw[p.name]).hexdigest() and row['binding']==f['binding']
                and row['registryID']==index['registryIDs'][i] and row['frameSHA256']==index['frameSHA256'][i]
                and row['tableSHA256']==f['tableSHA256'] and row['groups']==index['groupsPerCard']
                and row['version']==index['probeVersion'] and row['origin']==index['origin']
                and row['divisor']==index['divisor'],'changed stream or plan before export')
    if index['divisor'] in (1250,6250):
        raw['stream-levels.json']=json.dumps(levels,sort_keys=True,indent=2,allow_nan=False).encode()+b'\n'
    return raw


def package(output,info,paths,hashes):
    require(output.suffix=='.zip' and info['index']['origin']=='directDMA','real recordings only')
    divider=info['index']['divisor']
    extras=front_evidence(paths['AB.pxduo'],info['index'])
    notes=(
        'NI SD200 · PXIe-5160 Dual-board Streaming\n\n'
        'Open AB.pxduo in ScopeDesk. Keep A.pxstream and B.pxstream in the same directory.\n'
        'A and B reference PXI_Clk10 and count independently from their first group. There was no shared trigger. '
        f'The nominal time axis uses {divider/1250:g} µs per group at divisor {divider}. Timebase and inter-board phase are uncalibrated.\n'
        'AS is board A and BS is board B. Concatenate files for each board in numeric order. '
        'The sample column gives the group number within the board. '
        'L0 through L3 are signed 10-bit ADC words in raw order, without physical channel mapping or voltage calibration.\n'
        'verification.json records window counts, alternating transfer intervals, write overlap durations and hashes.\n')
    if info['index'].get('requestedSeconds') in FLOW_PROFILES:
        member=info['cards']['A']
        notes+=(f"Each board crossed the end of its slot {member['slotRollovers']} times and retained {member['logicalWindows']} logical windows. "
                "CSV contains the full waveform. Duplicate reads are used only for verification.\n")
    if 'fronts' in info['index']:
        notes+='Each board uses its own analog front-end settings. Actual gain, bandwidth and connector mapping are unverified.\n'
        for k in 'AB':
            front=info['cards'][k]['front']
            spans=front.get('rangesMV',[front['rangeMV']]*2)
            notes+=f"Board {k}\n"
            for i in (0,1):
                ohms=front.get('impedanceOhms',[1000000]*2)[i]
                ac=front.get('coupling',['DC']*2)[i]
                mhz=front.get('bandwidthMHz',[front['filterMHz']]*2)[i]
                mv=front.get('requestedOffsetMV',[0]*2)[i]
                notes+=f"Input {i} requested {spans[i]/1000:g} Vpp, {ohms} Ω, {ac}, {mhz} MHz and {mv:g} mV offset.\n"
        if 'stream-levels.json' in extras:
            notes+=('Keep A-front.json and B-front.json with the recording files. '
                    f'At divisor {divider}, estimated mV maps internal input 0 to L0 and L2 and input 1 to L1 and L3. '
                    'stream-levels.json contains per-lane statistics. CSV retains raw ADC codes.\n')
        elif extras:
            notes+='Both front-end settings and calibration tables were verified. At this divisor, all four lanes may come from one input, so the data retains raw ADC codes only.\n'
        else:
            notes+='The recording directory has no front-end calibration table copy. Raw codes only.\n'
    extras.update({'README.txt':notes.encode(),'verification.json':json.dumps(info,indent=2).encode()+b'\n'})
    sums=dict(hashes)
    sums.update({name:sha256(v).hexdigest() for name,v in extras.items()})
    digest=''.join(f'{sums[name]}  {name}\n' for name in sorted(sums)).encode()
    with output.open('xb') as handle:
        try:
            with ZipFile(handle,'w',compression=ZIP_DEFLATED,compresslevel=4) as z:
                for name,path in paths.items():
                    z.write(path,name)
                for name,content in extras.items():
                    z.writestr(name,content)
                z.writestr('SHA256SUMS',digest)
            handle.flush()
            with ZipFile(output) as z:
                require(len(z.infolist())==len(sums)+1 and z.read('SHA256SUMS')==digest,'archive contents')
                for name,sha in sums.items():
                    actual=sha256()
                    with z.open(name) as member:
                        for chunk in iter(lambda: member.read(1<<20), b''):
                            actual.update(chunk)
                    require(actual.hexdigest()==sha,'package mismatch '+name)
        except BaseException:
            output.unlink()
            raise


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('manifest',type=Path)
    ap.add_argument('export',type=Path)
    ap.add_argument('--fixture',action='store_true')
    ap.add_argument('--output',type=Path)
    args=ap.parse_args()
    try:
        info,paths,hashes=verify_export(args.manifest,args.export,args.fixture)
        if args.output:
            package(args.output,info,paths,hashes)
        print('Dual export checked',info['codeCount'],'signed codes and',len(paths)-4,'CSV parts')
    except (TypeError,KeyError,ValueError,OSError) as err:
        ap.error(str(err))
