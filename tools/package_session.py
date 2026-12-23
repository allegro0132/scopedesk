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
    note='AS and BS are independent captures from boards A and B. External cables were disconnected and the boards had no common timebase.'
    if version==66:
        stopped=report['cards']['B']['streamFailure']
        require(stopped['reason']=='finalPointerPollBudget' and stopped['retainedBytes']==0 and
                not stopped['verified'] and 'streamBlocks' not in report['cards']['B'],'invalid B failure')
        note='Only AS from board A is available for playback. Board B lacked the final write-pointer recheck and its data was withheld. External cables were disconnected.'
    if version>=68 and report.get('source') in ('driverCache','directDMA'):
        require(report['referenceSource']=='PXI_Clk10' and report['synchronized'] is False,
                'invalid direct timing')
        note='Both boards selected the PXI_Clk10 reference and captured in sequence without a shared trigger or calibrated time offset. External cables were disconnected.'
    elif version>=68:
        for role in 'AB':
            start=report['cards'][role]['startup']
            require(start['referenceSource']=='PXI_Clk10' and start['control']==0x10df and
                    start['PLL']=='0x00000008','backplane reference mismatch')
        note='Both boards selected the PXI_Clk10 reference and captured in sequence without a shared trigger or calibrated time offset. External cables were disconnected.'
    if version==68:
        stopped=report['cards']['B']['streamFailure']
        require(stopped['reason']=='activeSeekRejected' and stopped['retainedBytes']==0 and
                stopped['controller']==0x93 and stopped['waveBusMasterEnabled'] is False and
                not stopped['verified'] and 'streamBlocks' not in report['cards']['B'],'invalid seek failure')
        note+='Only AS from board A is available for playback. Board B stopped while locating the first window and transferred no waveform.'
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
    payload['README.txt']=f"""SD200 · PXIe-5160 · v{version} · {'Normal ADC' if normal else 'Internal Test Pattern'}

Extract the files and open v{version}-session.json in PXIeHost. Keep all raw files in the same directory.
{note}
Each board armed once for {n} adjacent windows. Each window contributes {step} bytes. The first 256 bytes of the next window match the end of the previous window word for word.
blocks.raw retains four little-endian 16-bit words per group in original order. tail.raw contains the last 256 bytes for final-window verification.
{'AS.csv' if devices=='A' else 'AS.csv and BS.csv'}. The word index starts at 0. code is the signed raw word shifted right arithmetically by 6 bits.
Separate the four lanes by word modulo 4. Voltage, timebase, connector mapping and sampling order within a group are uncalibrated.
windows.csv records host microseconds since the board sequence started and write pointer byte offsets within the slot. Capture uses this single slot.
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
    mode='Normal ADC' if version not in (51,53) else 'Internal Pattern'
    payload['README.txt']=f"""SD200 · PXIe-5160 · v{version} · {mode}

Extract the files and open v{version}-session.json in PXIeHost. Keep all raw files in the same directory.
AL and BL are windows read during capture from ports 2 and 3. AR and BR, when present, are independent captures after rearming. The boards are unsynchronized.
Each board has 16,640 bytes of little-endian signed 16-bit data. An arithmetic right shift of 6 bits yields the 10-bit codes.
Each CSV takes the first 2048 groups and separates positions by word modulo 4. Raw files retain 32 additional groups at the end.
record=1 is the first slot. No reference pulse was sent and segmentation did not complete. windows.csv lists three write positions in time order.
External cables were disconnected. Data is uncalibrated for voltage and cannot establish the external timebase, sustained throughput or relative board phase.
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

Extract all files and open {manifest.name} in PXIeHost. Keep all four raw files in the same directory.
A and B are ports 2 and 3. Records 1 and 2 use each board's own timestamps. The boards are unsynchronized.
For example, A1.csv is board A segment 1 and contains four word positions.
Each row's word is the absolute word index within the segment. Separate the four positions by word modulo 4.
code is a signed 10-bit code. Cables were disconnected, so this cannot calibrate external input timing or voltage.
Raw files contain the full returned window. Read as little-endian signed 16-bit words and shift right arithmetically by 6 bits.
windows.csv lists the first group, divisor, estimated reference index after trimming, fine timestamp word presence and file digest.
See record.source for each board's data source and record, recordEvents, wave and secondWave for capture and transfer status.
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
