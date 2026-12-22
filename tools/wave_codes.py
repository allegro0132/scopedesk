"""Report raw DMA lanes, without assigning voltages, times or BNC channels."""
import argparse
import hashlib
import json
from pathlib import Path
import statistics
import struct
import sys

if __package__:
    from .verify_session import adc_normal, check_wave, require, timing_divisor, waited, wave_seek, wave_size, window_position
else:
    from verify_session import adc_normal, check_wave, require, timing_divisor, waited, wave_seek, wave_size, window_position


def stats(samples):
    return dict(low=min(samples),high=max(samples),mean=round(statistics.fmean(samples),5),
                sd=round(statistics.pstdev(samples),5),unique=len(set(samples)))


def decode(root, version, name, record):
    require(name in ('A','B') and record in (1,2) and version>=31,'unsupported DMA window')
    prefix=f'v{version}-'
    report=json.loads((root/(prefix+'session.json')).read_bytes())
    require(report['probeVersion']==version,'session version')
    card=report['cards'][name]
    wave=card['wave' if record==1 else 'secondWave'].copy()
    key=prefix+name+('-wave' if record==1 else '-wave2')
    data=(root/(key+'.raw')).read_bytes()
    size=wave_size(version)
    require(len(data)==size and hashlib.sha256(data).hexdigest()==wave['sha256'],key+' digest')
    wave['rawWords16']=list(struct.unpack(f'<{size//2}H',data))
    normal=card['record']['source']=='ADC normal'
    require(normal==adc_normal(version),key+' source mismatch')
    segment=None
    if version>=43:
        require(card['record']['divisor']==timing_divisor(version),key+' divisor mismatch')
        segment=card['recordEvents']['segments'][record-1]
        plan=window_position(segment,timing_divisor(version),waited(version))
        require(plan['seekBytes']==wave_seek(version,segment),key+' position mismatch')
    check_wave(wave,key,name,card['record']['registryID'],seek_pair=version>=57,size=size,seek=wave_seek(version,segment),
               record=record if version>=32 else None,stride=card['record']['recordStrideBytes'],normal=normal)
    require(normal or wave['testEncoding']=='signed10Left',key+' unsupported data format')
    return [x>>6 for x in struct.unpack(f'<{size//2}h',data)]


def analyze(root,version,name,step):
    require(step in (1,2,4,8,16,32,64),'unsupported lane step')
    meta=json.loads((root/f'v{version}-session.json').read_bytes())['cards'][name]
    rows=[]
    words=[]
    for record in (1,2):
        if not meta.get('wave' if record==1 else 'secondWave',{}).get('verified'):
            break
        samples=decode(root,version,name,record)
        words.append(samples)
        rows.append(dict(record=record,words=len(samples),total=stats(samples),
                         byRemainder=[stats(samples[i::step]) for i in range(step)]))
    require(bool(words),'no verified waveform')
    report=dict(card=name,probeVersion=version,source=meta['record']['source'],step=step,
                timebaseVerified=False,channelMappingVerified=False,calibrated=False,segments=rows)
    if version>=43:
        for row in rows:
            segment=meta['recordEvents']['segments'][row['record']-1]
            row['window']=window_position(segment,timing_divisor(version),waited(version))
    if len(words)==2:
        report['differences']=[round(b['mean']-a['mean'],4) for a,b in
                               zip(rows[0]['byRemainder'],rows[1]['byRemainder'])]
        if meta['wave'].get('internalPatternVerified'):
            period=meta['wave']['shortestPeriodWords']
            spacing=int(meta['recordEvents']['segments'][1]['referenceSpacing'])
            shifts=[s for s in range(period) if all(v==words[0][(i-s)%period] for i,v in enumerate(words[1]))]
            # The DMA rotation is in decimated words. Convert to the original
            # pattern before comparing it with the independent event counter.
            divisor=meta['record'].get('divisor',1)
            require(type(divisor) is int and 1<=divisor<=65535,'invalid decimation')
            # Delay to the software reference can differ by segment. A raw
            # DMA block starts at the slot origin plus its own aligned seek.
            first, second=meta['recordEvents']['segments']
            starts=int(second['start'])-int(first['start'])
            require(starts>0,'invalid segment start order')
            seek_delta=(wave_seek(version,second)-wave_seek(version,first))//2
            advances={((s+seek_delta)*divisor)%period for s in shifts}
            report.update(period=period,referenceSpacing=spacing,rotations=shifts,divisor=divisor,
                          startSpacing=starts,seekDeltaWords=seek_delta,
                          candidateWordsPerTick=[n for n in range(1,65) if (-starts*n)%period in advances])
    return report


def responsive_positions(changes, phases, count):
    """Accept only two independent records with the same active positions.

    Rows use 4 words and 32 words respectively. A response must survive
    every subphase, and must exceed leakage by at least a factor of four.
    A positive DAC step was measured independently on both inputs.
    """
    if count not in (1,2) or len(changes)!=2 or len(phases)!=2:
        return []
    if any(len(r)!=4 for r in changes) or any(len(r)!=32 for r in phases):
        return []
    active=[k for k in range(4) if all(r[k]>=4 for r in changes)]
    if len(active)!=count:
        return []
    for row in (*changes,*phases):
        low=min(x for k,x in enumerate(row) if k%4 in active)
        high=max(x for k,x in enumerate(row) if k%4 in active)
        if low<4 or high>low*1.5 or not all(
            x>=4 if k%4 in active else abs(x)*4<=low for k,x in enumerate(row)
        ):
            return []
    return active


def offset_response(root,version,name):
    """Compare against the baseline. Keep local DAC identity separate from connectors."""
    require(version in (38,39,59,60),'no isolated input step in this version')
    baseline_version=37 if version in (38,39) else 58
    paired=baseline_version==58
    root=Path(root)
    card=json.loads((root/f'v{version}-session.json').read_bytes())['cards'][name]
    control=card['record']
    require(control['biasChannel']==version-baseline_version-1 and control['biasApplied'] is True and
            control['biasMidpointCommanded'] is True and control['source']=='ADC normal',
            'no verified offset step')
    previous=json.loads((root/f'v{baseline_version}-session.json').read_bytes())['cards'][name]
    require(previous['record']['registryID']==control['registryID'] and previous['record'].get('biasApplied',paired) is False and
            control['verified'] and previous['record']['verified'], 'board or baseline mismatch')
    reference=analyze(root,baseline_version,name,4)
    observation=analyze(root,version,name,4)
    require(len(observation['segments'])==len(reference['segments'])==2,'need both records')
    differences=[]
    positions=[]
    for i,(baseline,current) in enumerate(zip(reference['segments'],observation['segments']),1):
        original=decode(root,baseline_version,name,i)
        response=decode(root,version,name,i)
        require(min(original+response)>-512 and max(original+response)<511,'ADC clipping')
        differences.append([round(b['mean']-a['mean'],3) for a,b in
                            zip(baseline['byRemainder'],current['byRemainder'])])
        positions.append([round(statistics.fmean(response[j::32])-statistics.fmean(original[j::32]),3)
                          for j in range(32)])
    if paired:
        return dict(card=name,baseline=baseline_version,probeVersion=version,biasChannel=control['biasChannel'],
                    baselineCode=32768,stepCode=33280,changesBy4=differences,changesBy32=positions,
                    consistentModulo4Paths=responsive_positions(differences,positions,2),
                    chronologicalOrderVerified=False,channelMappingVerified=False,calibrated=False)
    selected=[i for i in range(4) if all(abs(row[i])>=4 for row in differences)]
    candidates=[]
    for i in selected:
        sign=1 if differences[0][i]>0 else -1
        if all(sign*row[i]>=4 and all(abs(row[j])*4<=abs(row[i]) for j in range(4) if j!=i)
               for row in differences) and all(all(sign*x>=4 for x in row[i::4]) for row in positions):
            candidates.append(i)
    return dict(card=name,baseline=37,probeVersion=version,biasChannel=control['biasChannel'],
                baselineCode=32768,stepCode=33280,changesBy4=differences,changesBy32=positions,
                consistentModulo4Path=candidates[0] if len(candidates)==1 else None,
                channelMappingVerified=False,calibrated=False)


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('version',type=int)
    cli.add_argument('board',choices=('A','B'))
    cli.add_argument('--root',type=Path,default=Path(__file__).resolve().parents[1]/'docs')
    cli.add_argument('--step',type=int,choices=(1,2,4,8,16,32,64),default=4)
    cli.add_argument('--compare-offset',action='store_true',help='Compare one isolated offset step with the matching ADC baseline')
    cli.add_argument('--csv',type=Path,help='New file for uncalibrated, ordered code words')
    args=cli.parse_args()
    try:
        result=analyze(args.root,args.version,args.board,args.step)
        if args.compare_offset:
            result['response']=offset_response(args.root,args.version,args.board)
        if args.csv:
            windows=[decode(args.root,args.version,args.board,s['record']) for s in result['segments']]
            with args.csv.open('x',encoding='ascii') as out:
                out.write("card,record,word,code\n")
                for n,samples in enumerate(windows,1):
                    for i,x in enumerate(samples):
                        out.write(f"{args.board},{n},{i},{x}\n")
        print(json.dumps(result,indent=2))
    except (OSError,KeyError,IndexError,TypeError,ValueError,struct.error) as e:
        sys.exit(f"Cannot verify waveform: {e}")
