"""Check each board's CSV independently against its signed 10-bit DMA words."""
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
        'NI SD200 · PXIe-5160 双卡连续采集\n\n'
        '在 ScopeDesk 中打开 AB.pxduo。A.pxstream 和 B.pxstream 须保存在同一目录。\n'
        'A 和 B 使用 PXI_Clk10 参考，各自从第一组开始计数。没有共用触发。'
        f'时间轴使用 {divider} 分频下标称的每组 {divider/1250:g} 微秒，时基和卡间相位未校准。\n'
        'AS 是 A 卡，BS 是 B 卡。各卡按文件号递增拼接，sample 是该卡的组号。'
        'L0 至 L3 是有符号 10 位 ADC 原始字序，未对应物理通道或标定电压。\n'
        'verification.json 保存窗口数、交替传输间隔、写入重叠时长和散列值。\n')
    if info['index'].get('requestedSeconds') in FLOW_PROFILES:
        member=info['cards']['A']
        notes+=(f"每卡跨越槽尾 {member['slotRollovers']} 次，保留 {member['logicalWindows']} 个逻辑窗口。"
                "CSV 保留完整波形，重复读取的部分只用于校验。\n")
    if 'fronts' in info['index']:
        notes+='两卡分别使用各自的模拟前端设置。实际增益、带宽和端子对应关系未检定。\n'
        for k in 'AB':
            front=info['cards'][k]['front']
            spans=front.get('rangesMV',[front['rangeMV']]*2)
            notes+=f"{k} 卡\n"
            for i in (0,1):
                ohms=front.get('impedanceOhms',[1000000]*2)[i]
                ac=front.get('coupling',['DC']*2)[i]
                mhz=front.get('bandwidthMHz',[front['filterMHz']]*2)[i]
                mv=front.get('requestedOffsetMV',[0]*2)[i]
                notes+=f"输入 {i} 请求 {spans[i]/1000:g} Vpp，{ohms} Ω，{ac}，{mhz} MHz，偏置 {mv:g} mV。\n"
        if 'stream-levels.json' in extras:
            notes+=('请将 A-front.json 和 B-front.json 与录制文件放在同一目录。'
                    f'分频 {divider} 下按内部输入 0 对应 L0、L2，输入 1 对应 L1、L3 估算毫伏。'
                    'stream-levels.json 保存各列统计，CSV 保留 ADC 原码。\n')
        elif extras:
            notes+='已核对两卡的前端设置与校准表。此分频的四列可能只来自一路，保留 ADC 原码，不估算毫伏。\n'
        else:
            notes+='录制目录没有前端校准表副本，仅提供原始码。\n'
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
