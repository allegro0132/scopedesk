#!/usr/bin/env python3
"""Package the original session and verify every exported CSV row offline."""
import argparse
from hashlib import sha256
import json
import struct
from pathlib import Path
from zipfile import ZipFile, ZIP_DEFLATED

if __package__:
    from .verify_session import require, timing_divisor, waited, window_position, check_live
    from .wave_codes import decode
    from .verify_stream import VERSIONS, reconstruct
else:
    from verify_session import require, timing_divisor, waited, window_position, check_live
    from wave_codes import decode
    from verify_stream import VERSIONS, reconstruct


def stream_files(root, version, csv, payload, report):
    headers = 'card,block,offset_bytes,writer_before,writer_after,begin_us,end_us,master_us,sha256'
    rows=[headers]
    n,normal,_,_,step=VERSIONS[version]
    devices='A' if version in (66,68) else 'AB'
    note='AS 和 BS 对应 A 卡及 B 卡的独立采集。外部线缆断开，双卡没有共用时基。'
    if version==66:
        stopped=report['cards']['B']['streamFailure']
        require(stopped['reason']=='finalPointerPollBudget' and stopped['retainedBytes']==0 and
                not stopped['verified'] and 'streamBlocks' not in report['cards']['B'],'invalid B failure')
        note='只有 A 卡的 AS 可回放。B 卡缺少最后的写指针复核，未放行数据。外部线缆断开。'
    if version>=68 and report.get('source') in ('driverCache','directDMA'):
        require(report['referenceSource']=='PXI_Clk10' and report['synchronized'] is False,
                'invalid direct timing')
        note='两卡都选择 PXI_Clk10 参考，采集先后进行，没有共用触发或标定时差。外部线缆断开。'
    elif version>=68:
        for role in 'AB':
            start=report['cards'][role]['startup']
            require(start['referenceSource']=='PXI_Clk10' and start['control']==0x10df and
                    start['PLL']=='0x00000008','backplane reference mismatch')
        note='两卡都选择 PXI_Clk10 参考，采集先后进行，没有共用触发或标定时差。外部线缆断开。'
    if version==68:
        stopped=report['cards']['B']['streamFailure']
        require(stopped['reason']=='activeSeekRejected' and stopped['retainedBytes']==0 and
                stopped['controller']==0x93 and stopped['waveBusMasterEnabled'] is False and
                not stopped['verified'] and 'streamBlocks' not in report['cards']['B'],'invalid seek failure')
        note+='只有 A 卡的 AS 可回放。B 卡在第一窗定位时停止，没有传输波形。'
    for name in devices:
        channel=report['cards'][name]['streamBlocks']
        raw,tail=reconstruct(root,version,name,channel)
        for kind,data in [('blocks',raw),('tail',tail)]:
            payload[f'v{version}-{name}-{kind}.raw']=data
        for index,b in enumerate(channel['windows']):
            w=b['wave']
            rows.append(','.join(map(str,(name,index,index*step,b['before']['rawBytes'],
                b['after']['rawBytes'],b['beginUS'],b['endUS'],w['dma']['busMasterWindowUS'],w['sha256']))))
        file=csv/f'{name}S.csv'
        data=file.read_bytes()
        import io
        fields=io.BytesIO(data)
        require(fields.readline()==b'card,record,word,code\n','stream CSV format')
        for i,(word,) in enumerate(struct.iter_unpack('<h',raw)):
            require(fields.readline()==f'{name},1,{i},{word>>6}\n'.encode('ascii'),f'{name} CSV index {i}')
        require(not fields.read(1),'stream CSV suffix')
        payload[file.name]=data
    payload['windows.csv']=('\n'.join(rows)+'\n').encode('ascii')
    payload['README.txt']=f"""SD200 · PXIe-5160 · v{version} · {'正常 ADC' if normal else '内部测试图样'}

解压后用 PXIeHost 打开 v{version}-session.json。保留同目录下的所有 raw。
{note}
每卡一次武装，{n} 个相邻窗口。每窗保留 {step} 字节，后一窗口的首 256 字节和前窗末尾逐字相同。
blocks.raw 按原始次序保存每组四个小端 16 位字。tail.raw 为最后 256 字节，供验证末窗。
{'AS.csv' if devices=='A' else 'AS.csv 和 BS.csv'} 的 word 从 0 起，code 等于有符号原始字算术右移 6 位。
按 word 除以 4 的余数分开四列。电压、时基、连接器映射和同组内的采样顺序均未标定。
windows.csv 的时间为本卡时序启动后的主机微秒数，写指针为槽内字节位置。采集限于本次单槽。
""".encode('utf-8')
    return payload


def active_files(root, version, csv, payload, report):
    rows=['window,divisor,before_position,pre_dma_position,post_dma_position,raw_bytes,sha256']
    selections=['AL','BL']+(['AR','BR'] if version>=55 else [])
    for selection in selections:
        name=selection[0]
        acq=2 if selection[1]=='R' else 1
        label='stream' if acq==1 else 'repeat'
        active=report['cards'][name]['activeWindow' if acq==1 else 'repeatWindow']
        require(active['revalidatedOffline'] is True, 'missing independent verification')
        path=root/f'v{version}-{name}-{label}.raw'
        raw=path.read_bytes()
        digest=sha256(raw).hexdigest()
        require(len(raw)==16640 and digest==active['wave']['sha256'],'raw window mismatch')
        words=list(struct.unpack('<8320H',raw))
        event=dict(active,wave=dict(active['wave'],rawWords16=words))
        previous=report['cards'][name]['activeWindow']['stablePosition'] if acq==2 else 0
        data=check_live(event,path.name,name,active['registryID'],version=version,acquisition=acq,previous=previous)
        require(data==raw,'unexpected active window')
        file=csv/f'{selection}.csv'
        fields=file.read_bytes()
        lines=fields.decode('ascii').splitlines()
        require(len(lines)==8193 and lines[0]=='card,record,word,code','active CSV')
        for i,word in enumerate(struct.unpack('<8192h',raw[:16384])):
            require(lines[i+1]==f'{name},1,{i},{word>>6}', 'active code or index')
        payload[path.name]=raw
        payload[file.name]=fields
        progress=[p['rawBytes'] for p in active['writeProgress']]
        rows.append(','.join(map(str,(selection,250,*progress,len(raw),digest))))
    payload['windows.csv']=('\\n'.join(rows)+'\\n').encode('ascii')
    mode='正常 ADC' if version not in (51,53) else '内部图样'
    payload['README.txt']=f"""SD200 · PXIe-5160 · v{version} · {mode}

解压后用 PXIeHost 打开 v{version}-session.json，保留同目录下的全部 raw。
AL 和 BL 对应端口 2 和 3 的采集中窗口。若有 AR 和 BR，它们是重新武装后的独立采集。两卡未同步。
每卡一份 16640 字节的小端有符号 16 位原始数据。算术右移 6 位即为 10 位码。
每份 CSV 取前 2048 组，按 word 除以 4 的余数区分位置。末尾 32 组余量保留在 raw 中。
record=1 表示首槽。未发参考脉冲，未完成分段。windows.csv 按时间顺序列出三次写入位置。
外部线缆断开。数据未做电压标定，不用于判定外部时基、连续吞吐量或两卡相位。
""".encode()
    return payload


def files(root, version, csv):
    require(version>=44,'requires complete record windows')
    prefix=f'v{version}'
    manifest=root/f'{prefix}-session.json'
    payload={manifest.name:manifest.read_bytes()}
    report=json.loads(payload[manifest.name])
    require(report['probeVersion']==version,'version mismatch')
    if version in VERSIONS and report.get('mode','continuous')=='continuous':
        return stream_files(root,version,csv,payload,report)
    if 51<=version<=55:
        return active_files(root,version,csv,payload,report)
    rows=['card,record,first_group,divisor,reference_group,tdc_present,raw_bytes,sha256']
    for name in 'AB':
        card=report['cards'][name]
        require(card['record']['verified'] and card['recordEvents']['verified'],'incomplete capture')
        for index,key in enumerate(('wave','secondWave')):
            record=index+1
            raw=root/f'{prefix}-{name}-wave{2 if index else ""}.raw'
            payload[raw.name]=raw.read_bytes()
            digest=sha256(payload[raw.name]).hexdigest()
            require(digest==card[key]['sha256'],'raw digest')
            decoded=decode(root,version,name,record)
            e=card['recordEvents']['segments'][index]
            d=timing_divisor(version)
            plan=window_position(e,d,waited(version))
            start=4*plan['firstGroup']
            k=4*plan['discardBefore']
            count=4*plan['groups']
            file=csv/f'{name}{record}.csv'
            data=file.read_bytes()
            fields=data.decode('ascii').splitlines()
            require(len(fields)==count+1 and fields[0]=='card,record,word,code','CSV header or row count')
            for i,line in enumerate(fields[1:]):
                require(line==f'{name},{record},{start+i},{decoded[k+i]}','CSV code or index')
            payload[file.name]=data
            rows.append(','.join(map(str,(name,record,plan['firstGroup'],d,plan['referenceGroup'],
                                           int('tdc' in e),len(payload[raw.name]),digest))))
    payload['windows.csv']=('\n'.join(rows)+'\n').encode('ascii')
    payload['README.txt']=f"""SD200 · PXIe-5160 · v{version}

解压全部文件后用 PXIeHost 打开 {manifest.name}。保留同目录下的四份 raw。
A 和 B 分别对应端口 2 和 3。记录 1 和 2 使用本卡独立时间戳，两卡未同步。
例如 A1.csv 表示 A 卡的第 1 段，文件内含四个字位置。
每行的 word 是本段中的绝对字序号。按 word 除以 4 的余数分开四个位置。
code 是 10 位有符号码。线缆断开，不能据此标定外部输入的时基或电压。
raw 为完整回传窗口，按小端有符号 16 位读取后算术右移 6 位。
windows.csv 列出首组、分频、裁切后参考点索引估计、精细计时字是否存在和文件指纹。
数据来源见会话内各卡 record.source，采集与回传状态见 record、recordEvents、wave、secondWave。
""".encode('utf-8')
    return payload


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('version',type=int)
    p.add_argument('output',type=Path)
    p.add_argument('--root',type=Path,default=Path('docs'))
    p.add_argument('--csv',type=Path)
    a=p.parse_args()
    payload=files(a.root,a.version,a.csv or Path(f'build/v{a.version}-csv'))
    with ZipFile(a.output,'x',compression=ZIP_DEFLATED) as bundle:
        for name,data in payload.items():
            bundle.writestr(name,data)
    with ZipFile(a.output,'r') as bundle:
        require({n:bundle.read(n) for n in bundle.namelist()}==payload,'archive mismatch')
    print(a.output,len(payload),'files',sha256(a.output.read_bytes()).hexdigest())


if __name__=='__main__':
    main()
