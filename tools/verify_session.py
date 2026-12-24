"""Validate saved dual-card evidence offline. Does not open any device."""
import argparse
from collections import Counter
import csv
import json
import struct
import hashlib
from pathlib import Path
import sys

if __package__:
    from .verify_response import verify_response
else:
    from verify_response import verify_response


# Number of independent rechecks of each card in each captured pair.
PHASES = {'before': (None, None), 'after-a': (0, None), 'checked-a': (1, None),
          'after-b': (1, 0), 'both': (2, 1), 'retained': (3, 2), '14min': (4, 3)}
RECHECKS = {'A': ('first', 'after-b', '120s', '14min'), 'B': ('first', '120s', '14min')}
V9_PHASES = {'before': (None, None), 'checked-a': (1, None), 'inventory-a': (2, None),
             'checked-b': (2, 1), 'inventory-b': (2, 1), 'both': (3, 2), 'live': (3, 2)}
V9_RECHECKS = {'A': ('first', 'inventory', 'both'), 'B': ('first', 'both')}
V11_PHASES = {'before': (None, None), 'checked-a': (1, None), 'inventory-a': (1, None),
              'startup-a': (1, None), 'aligned-a': (2, None), 'checked-b': (2, 1),
              'inventory-b': (2, 1), 'startup-b': (2, 1), 'aligned-b': (2, 2),
              'both': (3, 3), 'live': (3, 3)}
V11_RECHECKS = {name: ('first', 'aligned', 'both') for name in 'AB'}
OHIO = 0x4F68696F
WORDS = 5926664 // 4
DRAINS = 1 + (WORDS - 1) // 8


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def check(actual, label, **fields):
    for name, value in fields.items():
        if name not in actual or type(actual[name]) is not type(value) or actual[name] != value:
            raise ValueError(f'{label}.{name} expected {value!r}')


def check_startup(read, card, probe, rid, aligned):
    """Compare the scalar result from the action with the subsequent IORegistry snapshot."""
    paired = probe['ProbeVersion'] >= 56
    op = 'align' if aligned else 'startup'
    prefix = 'Align' if aligned else 'Start'
    key = card + '-' + op
    event = read(key)
    check(event, key, card=card, registryID=rid, operation=op, verified=True,
          stage='aligned' if aligned else 'complete', pciRestored=True,
          acquisitionSupported=False, frames=(9 if paired else 7) if aligned else 27)
    require('failure' not in event and type(event['elapsedUS']) is int and event['elapsedUS'] > 0
            and 0 < event['polls'] <= 200000, f'{key} time or failure')
    regs = {a: int(v, 16) for a, v in event['registers'].items()}
    require(all(0 <= v < 0xffffffff for v in regs.values()) and regs['0x20e58'] & 1,
            f'{key} missing or invalid register')
    first, second = (regs['lock1'], regs['lock2']) if aligned else (regs['assert'], regs['release'])
    observed = dict(Stage=22 if aligned else 14, Failure=0, Restored=1, Frames=event['frames'],
                    Writes=event['writes'], Memory=regs['0x21030'], ADC=regs['0x20100'],
                    PLL=regs['0x20e14'], Clock=regs['0x20e08'], First=first, Second=second)
    check(probe, key, **{prefix + k: v for k, v in observed.items()})
    require(observed['Memory'] & 3 == 3 and not observed['PLL'] & 4, f'{key} memory/reset')
    details = dict(elapsedUS=event['elapsedUS'], writes=event['writes'],
                   **{n: f'0x{observed[n]:08X}' for n in ('Memory', 'ADC', 'PLL', 'Clock')})
    if aligned:
        adc_id, n = regs['adcID'], event['cycles']
        require((adc_id, n) in ((0x418, 1000), (0x41c, 100))
                and event['writes'] - 2 * n in ((26, 27) if paired else (22, 23)), f'{key} cycle count')
        require(not (first | second | observed['PLL']) & 12 and observed['Clock'] & 0x80000000
                and not observed['ADC'] & 0x10018, f'{key} lock or ADC')
        check(probe, key, ADCIdentifier=adc_id, AlignCycles=n)
        details.update(adcID=f'0x{adc_id:04X}', cycles=n, deskew=event['registers']['0x20108'])
    else:
        shared=probe['ProbeVersion']>=68
        control=0x10df if shared else 255
        check(event, key, writes=76 if shared else 75, cycles=0)
        check(regs, key, **{'0x20e00': control, '0x20e04': 0x10211})
        check(probe, key, StartControl=control, StartRouting=0x10211)
        if shared:
            details.update(referenceSource='PXI_Clk10',control=control)
        require(first & 4 and not second & 4, f'{key} reset transition')
    return details


def check_fifo(root, stem, event, name, rid, pattern, sequence=None):
    """Require the exported CSV in addition to a fully validated packet."""
    info = check_fifo_packet(stem, event, name, rid, pattern, sequence)
    source, words, codes = info['source'], event['rawWords'], event['codes']
    if sequence is None and pattern and 'sequence' in event:
        sequence = 0
    with (root / (stem + '.csv')).open(encoding='utf-8', newline='') as f:
        rows = list(csv.reader(f))
    header = ['card', 'source'] + (['sequence'] if sequence is not None else [])
    left = [name, source] + ([str(sequence)] if sequence is not None else [])
    require(rows == [header + ['index', 'word', 'code10']] +
            [left + [str(i), str(w), str(codes[i])] for i, w in enumerate(words)],
            f'{stem} exported data differ')
    return info


def check_fifo_packet(stem, event, name, rid, pattern, sequence=None):
    """Reconstruct every code from the native alignment packet."""
    source = 'internalFlash11' if pattern else 'normal'
    if sequence is None and pattern and 'sequence' in event:
        sequence = 0
    pulsed = event.get('completionPulse', False)
    if sequence is not None:
        check(event, stem, sequence=sequence, completionPulse=bool(pulsed))
        require(sequence == 0 and not pulsed if pattern else 1 <= sequence <= 64, f'{stem} sequence')
    require('error' not in event and 2 <= event['polls'] <= 8192 and 0 < event['elapsedUS'],
            f'{stem} time or failure')
    check(event, stem, card=name, registryID=rid, source=source, acquisitionSupported=False,
          released=True, pciRestored=True, comparatorRestored=True, verified=True,
          writes=5 if pulsed else 4, wordsRead=96)
    regs = {a: int(v, 16) for a, v in event['registers'].items()}
    require(regs['config'] == regs['observed'] == 0x02000301 and
            regs['lastOffset'] == 0x2016c and regs['lastValue'] == regs['previous'] and
            (not pulsed or regs['armed'] & 3 == 1) and regs['armed'] & 3 and regs['done'] & 2 and (regs['before'] | regs['final']) & 3 == 0
            and regs['0x20e14'] & 12 == 0 and regs['0x20100'] & 0x1007d == 0x60,
            f'{stem} FIFO sequence')
    words = event['rawWords']
    require(len(words) == 96 and all(type(w) is int and 0 <= w < 0xffffffff for w in words),
            f'{stem} invalid words')
    codes = [(w & 0x3ff) ^ 0x200 for w in words]
    check(event, stem, codes=codes)
    info = dict(source=source, samples=96, minCode=min(codes), maxCode=max(codes))
    if pattern:
        check(event, stem, patternMatched=True)
        levels = Counter(codes).most_common()
        require(len(levels) == 2 and codes[44:] == codes[:-44], f'{stem} pattern period')
        pulse = levels[1][0]
        require(all(codes[i:44:4].count(pulse) == 1 for i in range(4)), f'{stem} ADC lanes')
        info.update(periodPerLane=11, pulseCode=pulse)
        require(levels[0][0] == 1023 and pulse == 341, f'{stem} unexpected diagnostic pattern')
    elif sequence is not None:
        require('patternMatched' not in event and not (set(codes) == {341,1023} and
                codes[44:] == codes[:-44]), f'{stem} stuck in ADC test mode')
        info.update(sequence=sequence, completionPulse=pulsed, elapsedUS=event['elapsedUS'],
                    writes=event['writes'], uniqueCodes=len(set(codes)),
                    state=[event['registers'][k] for k in ('before', 'armed', 'done', 'final')])
    return info


def check_dma(event, key, name, rid, engine=1, writes=57, count=0, rearmed=False):
    check(event, key, card=name, registryID=rid, verified=True, stage='finish',
          driverStatus='0x00000000', faultOffset='0x00000000', faultValue='0x00000000',
          prepared=3, completed=3, buffersIntact=True, buffersRetained=False, pciRestored=True,
          addressMode64=True, addressModeRestored=True, nextLinkBytes=48,
          engine=engine, linkBytes=32, mappedPageBytes=16384, busMasterRequested=True,
          busMasterEnabled=True, engineStarted=True, linkFetched=True, engineStopped=True,
          busMasterDisabled=True, linkCleared=True, beforeStopMask=65535, afterStopMask=65535,
          registerWrites=writes, transferredBytes=count, dmaTransferVerified=count > 0)
    allowed = ('0x00000402','0x00040402')
    wave, stamp = event['streamStates']
    require(stamp in allowed and (wave=='0x00040402' or ((engine==1 or rearmed and engine==2) and count>0 and wave in allowed)),
            key+' streams')
    status = [int(v,16) for v in event['engineStates']]
    evidence = event['evidence']
    check(event,key,inputAddressMatched=bool(evidence & 2),successorMatched=(evidence&48)==48)
    require('error' not in event and 0 < event['busMasterWindowUS'] <= event['elapsedUS'] and
            1 <= evidence <= 1023 and event['registerReads'] >= 149 and
            evidence & 0x202 != 2 and evidence & 0x41 != 1 and
            bin(evidence & 0x94).count('1') <= 1 and bin(evidence & 0x128).count('1') <= 1 and
            (evidence & 2 or evidence & 48 == 48 or evidence & 0x4d == 0x4d) and
            all(1 <= event[k] <= 2048 for k in ('fetchPolls','stopPolls')) and
            [int(v,16) & 3 for v in event['operations']] == [2,1,2] and
            len(status) == 3 and all(v & 4095 == engine for v in status) and
            status[0] & 0xc008000 == 0 and status[1] & 0xc008000 == 0 and
            (not (evidence & 64) or status[1] & 0x4000) and
            status[2] & 0x8008000 == 0x8000 and not (event['evidence'] & 1 and status[0] & 0x4000),
            f'{key} DMA link status')


def check_stamp(event,key,name,rid):
    count = event['observedBytes']
    forced = event['forcedFIFO']
    require(type(forced) is bool and count in (8,16,24,32,40), f'{key} timestamp count')
    timing = int(event['originalTiming'],16)
    check(event,key,card=name,registryID=rid,verified=True,waveformDMAVerified=False,
          synchronizationVerified=False,fineTimingVerified=False,limitBytes=40,
          flags=30687+32*forced+2048*event["tdcWordPresent"],
          fifoReads=96,fifoWrites=4+forced,changedWords=count//8,remainingBytes=40-count,
          sourceRead='0x00000002',descriptorBytes=64)
    old, selected, live, restored = [int(v,16) for v in event['routeStatus']]
    require(old in (0,0x2000) and selected==live==0x2000 and old==restored, f'{key} DMA route')
    check_dma(event['dma'],key,name,rid,2,79+2*(old==0)+forced+2*(timing==4),count)
    require(timing in (0,4) and int(event['originalEvent'],16) in (0,2) and
            (int(event['originalPacket'],16),int(event['packetReadback'],16)) in ((0,0),(0,16),(16,16)) and
            event['dma']['registerReads'] >= 300 and
            event['dma']['busMasterWindowUS']<50000 and 0<event['transferPolls']<=1024 and
            0<event['resetPolls']<=512, f'{key} timestamp limits')
    x,y,z = [int(v,16) for v in event['streamStatus']]
    a,b,c,d = [int(v,16) for v in event['fifoStatus']]
    require(x&0x470f == y&0x470f == 0x101 and z&~0x40000==0x402 and
            z==int(event['dma']['streamStates'][1],16) and a==d==0x60202004 and
            b==a+1 and c in (a+2,a+3), f'{key} timestamp streams')
    kinds = ('DataPathTrig','DataPathTrig','StartOrAdvTrig','RefTrig',
             'StopCount','TDC','DataPathTrig','SyncTrig')
    prefix=event['prefixBytes']
    check(event, key, beforeGrant=0, lastAfterPulse=40-count, gateStatus=['0x9999C010']*2)
    require(1<=event['primePolls']<=512 and int(event['primedStatus'],16)&~0x40000==0x401
            and event['afterGrant'] in (32,40) and event['afterGrant']>=40-prefix
            and 40-count<=event['firstAfterPulse']<=40-prefix and event['firstAfterPulse']%8==0
            and int(event['pulseEngine'],16)&0x0c008fff==2 and 0<=event['pulseEvidence']<=1023,
            f'{key} clocked transfer counters')
    require((prefix,event['committedBeforeTrigger']) in ((0,0),(8,0),(8,8)) and prefix<count,
            f'{key} initial counters')
    fresh=event['events'][prefix//8:]
    path=[x for x in fresh if x['tag']==1]
    tdc=[x for x in fresh if x['tag']==5]
    require(len(event['events'])==count//8 and len(path)==1 and len(tdc)<=1 and
            len(fresh)==len(path)+len(tdc) and event['tdcWordPresent'] is bool(tdc) and
            event['dataPathTick']==path[0]['value61'], f'{key} data path trigger')
    prior = int(event['events'][0]['value61']) if prefix else 0
    require((not prefix or (prior and event['events'][0]['tag']==1)) and
            int(path[0]['value61']) > prior, f'{key} old event')
    for item in event['events']:
        raw=int(item['raw'],16)
        require(0<=raw<(1<<64)-1,f'{key} raw timestamp')
        tag=raw>>61
        check(item,key,raw=f'0x{raw:016X}',tag=tag,kind=kinds[tag],value61=str(raw&((1<<61)-1)))


def progress_rates(items, key='progress', slots=2, limit=12000):
    """Bound average slot growth between latched observations, in bytes/s."""
    require(len(items)==slots*3,key+' observation count')
    rates=[]
    for i,p in enumerate(items):
        record=i//3+1
        a,b,raw=(p[x] for x in ('beforeUS','afterUS','rawBytes'))
        check(p,key,record=record,completedRecords=record-1)
        require(all(type(v) is int for v in (a,b,raw)) and 0<=a<=b<limit and
                64<=raw<=262144 and (not i or items[i-1]['afterUS']<=a),key+' latch')
        if i%3:
            prev=items[i-1]
            require(a-prev['afterUS']>=(200 if record==1 else 400) and raw>prev['rawBytes'],
                    key+' slot progress')
        if i%3==2:
            first=items[i-2]
            change=raw-first['rawBytes']
            shortest=a-first['afterUS']-1
            longest=b-first['beforeUS']+1
            rates.append(dict(record=record,deltaBytes=change,lowerBytesPerSecond=change*1000000//longest,
                              upperBytesPerSecond=(change*1000000+shortest-1)//shortest))
    return rates


def check_record(event, key, name, rid, *, points=1024, segments=1, stride=16384, resets=0, normal=False, bias=0, divisor=1, wait=False, progress=False, rearmed=False):
    if segments>1:
        check(event,key,requestedRecords=segments)
    if bias:
        check(event,key,biasChannel=bias-1,biasApplied=True,biasMidpointCommanded=True)
    if progress:
        check(event,key,progressVerified=True)
        progress_rates(event['writeProgress'],key,segments)
    extra=3*segments if progress else 0
    if 'rearmed' in event or rearmed:
        check(event,key,rearmed=rearmed)
    initial=event['counterBaseline']
    require(initial==[0,0] or rearmed and initial==[0,segments],key+' unexpected prior progress')
    n = event['statePolls']
    pulses = event['triggerMask']
    changes = event['transitions']
    idle = event['idlePolls']
    check(event, key, softwareSources=4, triggerPulses=bin(pulses).count('1'), card=name, registryID=rid, verified=True, waveformDMAVerified=False,
          calibrated=False, source='ADC normal' if normal else 'ADC internal test pattern', requestedSamples=points,
          pretrigger=points//2, recordStrideBytes=stride, divisor=divisor, stage='final', error='none',
          flags=32767, pciRestored=True, registerWrites=47+resets+extra+(3 if wait else 0)+(14 if bias else 0)+2*(n+event['triggerPulses']+idle-3), ioStatus='0x00000000',
          fault=['0x00000000']*2, counterBaseline=initial, recordCounts=[segments]*2,
          recordLengthVerified=False,triggerMetadataVerified=False,
          stoppedMasks=[65535,65535], adc='0x000008E0', clock='0x80000440')
    a, b, c, d = event['states']
    states = int(event['stateMask'],16)
    require(event['byteCounts']==[64+points*2]*2 or
            (event['byteCounts']==[0,0] and c==10 and int(event['status'],16)==0xc03),key+' current progress')
    require(1<=n<=128 and a==d==1 and 1<=b<=16 and c in (1,10) and
            states & ~0x1fffe == 0 and states & (1<<b) and states & (1<<c) and
            bin(states).count('1')<=n and (b==c if n==1 else b not in (1,10)), key+' latched state')
    if wait:
        check(event,key,softwareReference=True,referencePulseCount=2,referenceRouteCommands=15)
        require(pulses&12==12 and sum(state==5 for _,state in changes)==2,key+' distinct reference visits')
    require(0<=pulses<=(15 if wait else 7) and not int(event['status'],16)&256 and 1<=len(changes)<=8 and
            changes[0]==[1,b] and changes[-1]==[n,c] and
            all(v[0]<w[0] and v[1]!=w[1] for v,w in zip(changes,changes[1:])),key+' state sequence')
    visited={state for _,state in changes}
    require(sum(1<<s for s in visited)==states and
            all(not pulses&(1<<i) or s in visited for i,s in enumerate([2,4,5])),key+' pulse sequence')
    ready, config = (event[k] for k in ('serialPolls','configPolls'))
    require(3<=idle<=384 and (16 if bias else 4)<=ready<=(2048 if bias else 512) and 4<=config<=512 and event['elapsedUS']>=(61000 if bias else 1000) and
            event['registerReads']==88+4*extra+n+idle+ready+config and event['registerReads']<=2304, key+' record I/O')
    m, command, after = [int(v,16) for v in event['memoryState']]
    control, final = [int(v,16) for v in event['control']]
    old, test, restored = [int(v,16) for v in event['route']]
    wave, stamp = [int(v,16) for v in event['streams']]
    require(m==after==0xd3 and not command&1 and not int(event['ratio'],16)&0x8000000 and
            control==final and control in (0,4) and old==restored and old in (0,2) and test==16 and
            (wave==0x40402 or rearmed and wave==0x402) and stamp&~0x40000==0x402, key+' post record state')


def check_events(event, key, name, rid, *, saturated=False, segments=1, coarse=False, historical=False, previous_reference=0, deferred=False, completion_latch=False):
    raw = event['events']
    n = len(raw)
    count = n*8
    limit=40 if saturated else 40*segments+8
    require(n==(4 if coarse else 5)*segments,key+' event count')
    if coarse:
        require([int(x['raw'],16)>>61 for x in raw]==[2,3,7,4]*segments,key+' router event order')
    kinds = {1:'DataPathTrig',2:'StartOrAdvTrig',3:'RefTrig',4:'StopCount',5:'TDC',7:'SyncTrig'}
    words = {}
    for i,item in enumerate(raw):
        value=int(item['raw'],16)
        tag=value>>61
        require(tag in kinds and len(words.get(tag,[]))<segments and value<(1<<64)-1,key+' event tag')
        guard=bytes((0x79^j) for j in range(i*8,i*8+8))
        require(value.to_bytes(8,'little')!=guard,key+' event guard')
        check(item,key,raw=f'0x{value:016X}',kind=kinds[tag],tag=tag,value61=str(value&((1<<61)-1)))
        words.setdefault(tag,[]).append(item['raw'])
    if saturated:
        require([v['raw'] for v in raw]==['0x4000000156BF1A2C','0x6000000156BF1C4B',
                '0xE000000156BF1C4B','0xA000156BF1C4E572','0x8000000000000462'],key+' exact v30 events')
        check(event['dma'],key,elapsedUS=6876,busMasterWindowUS=2419,registerReads=222,
              registerWrites=74,evidence=562)
    require(set(words)==({2,3,4,7} if coarse else {2,3,4,5,7}),key+' missing event slots')
    expected=[]
    previous=0
    for index in range(segments):
        slots={tag:int(values[index],16)&((1<<61)-1) for tag,values in words.items()}
        require(previous<slots[2]<slots[3]==slots[7] and slots[4] and (coarse or slots[5]),key+' inconsistent record events')
        part=dict(record=index+1,start=str(slots[2]),reference=str(slots[3]),sync=str(slots[7]),
                  stopCount=str(slots[4]),referenceMinusStart=str(slots[3]-slots[2]))
        if not coarse:
            part['tdc']=str(slots[5])
        if previous:
            part['referenceSpacing']=str(slots[3]-previous)
        expected.append(part)
        previous=slots[3]
    if previous_reference:
        check(event,key,previousReference=str(previous_reference))
        require(0<previous_reference<int(expected[0]['start']),key+' stale event set')
    else:
        require('previousReference' not in event,key+' unexpected prior reference')
    if segments>1:
        require(event['segments']==([] if historical else expected),key+' event grouping')
    if deferred:
        check(event,key,deferred=True)
        require(previous_reference==0 and type(event['preArmCount']) is int and event['preArmCount'] in range(0,41,8)
                and event['dma']['registerReads']>=232,key+' invalid deferred baseline')
    else:
        require('deferred' not in event,key+' unexpected deferred transfer')
    check(event,key,card=name,registryID=rid,verified=not saturated and not historical,transferVerified=True,pairObserved=True,
          timebaseVerified=False,synchronizationVerified=False,grantExhausted=saturated,
          flags=13959,tagMask=sum(1<<tag for tag in words),memoryState=[0xd3,0xd3],
          gate=[0x9999c010]*2,observedBytes=count,changedWords=n,limitBytes=limit,descriptorBytes=256 if segments>1 else 64,
          stableObservations=2,baselineChecks=2,preArmCredit=0 if deferred else limit,preArmCount=event['preArmCount'] if deferred else 0,
          startRaw=words[2][0],referenceRaw=words[3][0],stopRaw=words[4][0])
    old,selected,live,restored = event['route']
    require(old in (0,8192) and selected==live==8192 and old==restored and
            event['originalTiming'] in (0,4) and event['originalEvent'] in (0,2) and
            event['packet'] in ([0,0],[0,16],[16,16]),key+' event config')
    d = event['dma']
    if completion_latch:
        require(deferred and type(event['statusAtCompletion']) is int and
                0<=event['statusAtCompletion']<=0xffffffff and not event['statusAtCompletion']&256,
                key+' invalid status at completion')
    else:
        require('statusAtCompletion' not in event,key+' unexpected status at completion')
    check_dma(d,key,name,rid,engine=2,writes=(74 if old==0 else 72)+int(completion_latch),
              count=count,rearmed=bool(previous_reference))
    require(d['registerReads']>=222 and d['busMasterWindowUS']<50000 and
            1<=event['primePolls']<=512 and 1<=event['resetPolls']<=512 and
            2<=event['transferPolls']<=1024,key+' event timing')
    before,granted,first,last = event['credits']
    require(before==0 and (deferred or limit==granted) and limit>=granted>=first>=last==limit-count and
            all(type(x) is int and x%8==0 for x in event['credits']),key+' event credits')
    prime,start,live,end=event['streamState']
    require(prime&~0x40000==0x401 and start&0x470f==live&0x470f==0x101 and end&~0x40000==0x402 and
            end==int(d['streamStates'][1],16),key+' event status')


def estimate_tick(stamp, fifo):
    """Bound the counter frequency from two disjoint monotonic brackets."""
    p=stamp['hostWindowUS']
    r=fifo['hostWindowUS']
    require(all(type(x) is int and 0<x<2**64 for x in [*p,*r]) and
            len(p)==len(r)==2 and p[0]<=p[1]<r[0]<=r[1] and
            p[1]-p[0]<=50000 and r[1]-r[0]<=50000, 'timing bracket')
    earlier=int(stamp['dataPathTick'])
    later=int(fifo['segments'][0]['start'])
    delta=later-earlier
    shortest=r[0]-p[1]-1
    longest=r[1]-p[0]+1
    require(0<earlier<later<2**61 and shortest>0,'invalid time separation')
    return dict(deltaTicks=delta,minElapsedUS=shortest,maxElapsedUS=longest,
                lowerHz=delta*1000000//longest,upperHz=(delta*1000000+shortest-1)//shortest,
                method='mach_continuous_time',externalCalibration=False)


def timing_divisor(version):
    return 125 if version in (42,43,44,47,48,49,50) else 1


def adc_normal(version):
    return version in (37,38,39,46,50,58,59,60,61,70,75,76,77)


def wave_size(version):
    return 16640 if version>=43 else (4096 if version>=31 else 1024)


def waited(version):
    return version in (47,48,49,50)


def wave_seek(version, segment=None):
    if waited(version):
        require(segment is not None,'missing trigger for delayed fetch')
        return window_position(segment,timing_divisor(version),wait=True)['seekBytes']
    return 1920 if version>=43 and timing_divisor(version)==1 else 0


def window_position(segment, divisor, wait=False):
    """NI k1212/k1221/k552 with the fixed 4-word test layout and timing factor 8."""
    require(type(divisor) is int and divisor in (1,125),'window divisor')
    start,ref,sync,stop=(int(segment[k]) for k in ('start','reference','sync','stopCount'))
    tdc=None if wait and 'tdc' not in segment else int(segment['tdc'])
    require(0<start<ref==sync<1<<61 and
            (tdc is None or 0<tdc<1<<61 and 0<=(tdc>>12)-ref<128*divisor),'window events')
    if wait:
        require(128*divisor<=ref-start<=4096*divisor,'reference outside slot')
    else:
        require(ref-start==128*divisor+31 and stop==(265 if divisor==125 else 298),'window timing')
    coarse=(ref-start)*8//divisor-1024
    first=coarse if tdc is None else ((ref-start)*16+((tdc>>8)&15))//(2*divisor)-1024
    seek=first*8//128*128
    prefix=first-seek//8
    require(coarse*8//128*128==seek and 0<=prefix<16 and
            seek+16640<=stop*64<=262144 and prefix+2048<=2080,'window range')
    return dict(seekBytes=seek,coarseGroup=coarse,firstGroup=first,discardBefore=prefix,
                discardAfter=2080-2048-prefix,groups=2048,referenceGroup=1024,
                timingCalibrated=False,lanesVerified=False)


def check_timed(report, key, name, rid, *, version, previous_reference=0):
    saturated=version==30
    segments=2 if version>=32 else 1
    controller=report['record']
    fifo=report['events']
    if version>=61:
        check(controller,key,rearmed=bool(previous_reference))
    if version>=56 and not waited(version):
        check(controller,key,progressVerified=False,writeProgress=[],softwareReference=False,referencePulseCount=0,referenceRouteCommands=0)
    if version>=40:
        check(controller,key,timingFactor=8,ratio='0x0000007D' if timing_divisor(version)==125 else '0x00000001')
    check_record(controller,key,name,rid,points=1024 if saturated else 2048,segments=segments,
                 stride=262144 if version>=33 else 16384,resets=2 if version>=34 else 0,normal=adc_normal(version),
                 bias={38:1,39:2,59:1,60:2}.get(version,0),divisor=timing_divisor(version),wait=waited(version),progress=version==50,rearmed=bool(previous_reference))
    check_events(fifo,key,name,rid,saturated=saturated,segments=segments,coarse=waited(version),historical=version==48,previous_reference=previous_reference,deferred=version in (75,76,77),completion_latch=version==77)
    if version in (76,77):
        check(fifo,key,zeroCreditChecks=4)
    else:
        require('zeroCreditChecks' not in fifo,key+' unexpected zero credit check')
    if version==50:
        progress_rates(controller['writeProgress'],key,segments,fifo['dma']['busMasterWindowUS']+1)
    if version==43:
        delays=[(int(s['tdc'])>>12)-int(s['reference']) for s in fifo['segments']]
        require(name=='A' and delays==[3,4],key+' v43 original TDC rejection')
    elif version>=44:
        for segment in fifo['segments']:
            position=window_position(segment,controller['divisor'],wait=waited(version))
            require(position['seekBytes']==wave_seek(version,segment),key+' unexpected fetch address')
    check(report,key,card=name,registryID=rid,verified=not saturated and version!=48,
          registerReads=controller['registerReads']+fifo['dma']['registerReads'],
          registerWrites=controller['registerWrites']+fifo['dma']['registerWrites'])
    require(controller['streams'][1]==fifo['dma']['streamStates'][1] and
            int(controller['control'][0],16)==fifo['originalTiming'] and
            int(controller['route'][0],16)==fifo['originalEvent'], key+' inconsistent controller and event state')


def check_wave(event, key, name, rid, *, size=1024, record=None, stride=16384, normal=False, seek=0, extra_grants=0, seek_pair=False, routed=False):
    if record is not None:
        require(record in (1,2),key+' unsupported slot')
        check(event,key,record=record,slotStartBytes=(record-1)*stride)
        if not normal:
            check(event,key,testEncoding='signed10Left')
    require(size in (1024,4096,16640,30976),key+' unsupported transfer length')
    if size in (16640,30976):
        geometry=(size==16640 and normal and seek_pair and not extra_grants and type(seek) is int and
                  (stride==268435456 or (stride==16777216 and seek//128<=65535))) if routed else (
                  stride==262144 or size==30976 and stride in (1048576,16777216))
        require(type(seek) is int and 0<=seek<=stride-size and seek%128==0 and geometry
                and record in (1,2),key+' unsupported slot')
        check(event,key,slotOffsetBytes=seek,inputBufferBytes=65536)
    check(event,key,card=name,registryID=rid,verified=True,transferVerified=True,
          internalPatternVerified=not normal,calibrated=False,timebaseVerified=False,channelMappingVerified=False,
          transferLimit=size,descriptorBytes=65536 if size in (16640,30976) else 4*size,flags=4095,changedWords64=size//8,observedBytes=size,
          gate=['0x9999C010']*2)
    memory=event['memoryState']
    terminal = ('0x00000013','0x000000D3')
    at_seek = (*terminal,'0x00000093') if seek_pair else terminal
    if seek_pair:
        require(event.get('firstSeekState') in at_seek, key+' missing or invalid first seek status')
    require(len(memory)==2 and memory[0] in at_seek and memory[1] in terminal, key+' memory state')
    old, active, live, restored = [int(a,16) for a in event['route']]
    check_dma(event['dma'], key, name, rid, engine=1, writes=(81 if old==0 else 79)+extra_grants, count=size)
    require(old in (0,4096) and active==live==4096 and restored==old and
            event['packet'] in ([0,0,0],[0,512,0],[512,512,512]) and
            event['dma']['registerReads']>=200 and event['dma']['busMasterWindowUS']<50000, key+' wave route')
    before, grant, left, final, reset = event['credits']
    require(before==final==reset==0 and grant==size and 0<=left<=size and
            0<=event['firstCount']<=size-left and all(1<=event[k]<=n for k,n in
                (('primePolls',512),('seekPolls',256),('transferPolls',1024),('resetPolls',512))),
            key+' waveform credits')
    prime, start, run, end = [int(a,16) for a in event['streamState']]
    require(prime&~0x40000==0x401 and start&0x470f==run&0x470f==0x101 and end&~0x40000==0x402 and
            int(event['engineState'],16)&0xc008fff==1, key+' waveform stream')
    raw = event['rawWords16']
    require(len(raw)==size//2 and all(type(v) is int and 0<=v<65536 for v in raw), key+' waveform length')
    data = struct.pack(f'<{size//2}H',*raw)
    guard = bytes((0x79^i^(i>>8))&255 for i in range(size))
    require(all(guard[i:i+8]!=data[i:i+8] for i in range(0,size,8)), key+' waveform guard')
    period = next((n for n in range(1,129) if raw[n:]==raw[:-n]),None)
    check(event,key,distinctWords=len(set(raw)))
    if normal:
        check(event,key,normalADC=True,signed10Aligned=True)
        require(event.get('testEncoding') is None and period==event.get('shortestPeriodWords') and
                len(set(raw))>=2 and all(x&63==0 for x in raw) and
                set(raw) not in ({0x7fc0,0xd540},{341<<6,1023<<6}), key+' ADC normal codes')
        return data
    require(period in (11,22,44) and period==event['shortestPeriodWords'] and raw[44:]==raw[:-44],key+' waveform period')
    encoding = event['testEncoding']
    shift,xor = {'offset10':(0,0),'offset10Left':(6,0),'signed10':(0,512),'signed10Left':(6,512)}[encoding]
    pulse,idle = ((x^xor)<<shift for x in (341,1023))
    require(set(raw)=={pulse,idle} and all(raw[i:44:4].count(pulse)==1 for i in range(4)),key+' wave lanes')
    return data


def stopped_after_first_record(root,version):
    forbidden=('record-b','B-timed','both','live','A-record-cached','A-events')
    require(not any((root/f'v{version}-{key}.json').exists() for key in forbidden)
            and not any(root.glob(f'v{version}-*wave*')), 'later action after first record failure')


def failed_reference_47(root,report,key,name,rid):
    require(name=='A' and hashlib.sha256((root/'v47-A-timed.json').read_bytes()).hexdigest()==
            'c2b01fc81bf04c51d1d5d2a401b2b3e98449c7cbc359fcb7197996504b927b38',
            key+' original v47 timeout')
    check(report,key,card=name,registryID=rid,verified=False,registerReads=518,registerWrites=383)
    check(report['record'],key,verified=False,states=[1,2,2,1],transitions=[[1,2]],statePolls=128,
          triggerMask=1,triggerPulses=1,referencePulseCount=0,softwareReference=True,
          error='timeout',stage='observe',recordCounts=[0,2**64-1],byteCounts=[0,2**64-1],
          pciRestored=True,stoppedMasks=[65535,65535],control=['0x00000000']*2,
          route=['0x00000002','0x00000010','0x00000002'],flags=31871)
    e=report['events']
    check(e,key,verified=False,events=[],observedBytes=0,changedWords=0,limitBytes=88,
          credits=[0,88,2**32-1,88],route=[0,8192,8192,0])
    check(e['dma'],key,verified=False,error='transfer',engine=2,transferredBytes=0,prepared=3,completed=3,
          addressModeRestored=True,buffersIntact=True,buffersRetained=False,linkCleared=True,engineStopped=True,
          busMasterDisabled=True,pciRestored=True,afterStopMask=65535,streamStates=['0x00040402']*2)


def failed_pair_32(root, report, key, name, rid):
    require(name=='A' and hashlib.sha256((root/'v32-A-timed.json').read_bytes()).hexdigest()==
            '606c8abf3e3a309fa213a379b09f1065fd4718a9652c12ccdeb4d9ee229085d1',
            key+' v32 original failed report')
    check(report,key,card=name,registryID=rid,verified=False,registerReads=398,registerWrites=129)
    check(report['record'],key,verified=False,requestedRecords=2,requestedSamples=2048,stage='stop',error='count',
          states=[1,3,10,1],transitions=[[1,3],[3,10]],counterBaseline=[0,0],recordCounts=[1,1],
          byteCounts=[64,64],status='0x00000C03',pciRestored=True,stoppedMasks=[65535,65535],
          flags=32255,registerReads=196,registerWrites=55)
    e=report['events']
    check(e,key,verified=False,transferVerified=False,events=[],segments=[],baselineChecks=2,
          preArmCredit=88,preArmCount=0,limitBytes=88,descriptorBytes=256,changedWords=0,observedBytes=0)
    check(e['dma'],key,verified=False,error='transfer',stage='transfer',transferredBytes=72,
          pciRestored=True,busMasterDisabled=True,engineStopped=True,linkCleared=True,
          buffersIntact=True,buffersRetained=False,prepared=3,completed=3,afterStopMask=65535,
          registerReads=202,registerWrites=74,busMasterWindowUS=1826)


def failed_partial_pair(root, report, key, name, rid, version):
    digest, reads, writes, master_us, transitions = {
        33: ('fe1d319646b06ce10ee0413f61420d44444b8333cc6a9bb85228c5a99537a1cc',
             194, 55, 3062, [[1,3],[2,6],[3,10]]),
        34: ('75ec1339af3989578699ade5478b21d3f345df97989102d179589f968649019b',
             194, 57, 3083, [[1,3],[2,6],[3,10]]),
    }[version]
    require(name=='A' and hashlib.sha256((root/f'v{version}-A-timed.json').read_bytes()).hexdigest()==digest,
            key+f' v{version} original failed report')
    check(report,key,card=name,registryID=rid,verified=False,registerReads=reads+222,registerWrites=writes+74)
    check(report['record'],key,verified=False,requestedRecords=2,requestedSamples=2048,stage='stop',error='count',
          recordStrideBytes=262144,states=[1,3,10,1],transitions=transitions,counterBaseline=[0,0],
          recordCounts=[1,1],byteCounts=[64,64],status='0x00000C03',pciRestored=True,stoppedMasks=[65535,65535],
          flags=32255,registerReads=reads,registerWrites=writes)
    e=report['events']
    check(e,key,verified=False,transferVerified=True,segments=[],baselineChecks=2,tagMask=188,
          preArmCredit=88,preArmCount=0,limitBytes=88,descriptorBytes=256,changedWords=9,observedBytes=72,
          credits=[0,88,16,16],stableObservations=2)
    require([x['tag'] for x in e['events']]==[2,3,7,5,2,4,3,7,5],key+f' v{version} event order')
    check_dma(e['dma'],key,name,rid,engine=2,writes=74,count=72)
    check(e['dma'],key,registerReads=222,busMasterWindowUS=master_us)


def read_live(root, version, name, acquisition=1):
    step='stream' if acquisition==1 else 'repeat'
    contents=(root/f'v{version}-{name}-{step}.json').read_bytes()
    event=json.loads(contents)
    if version==51 and name=='A':
        # Original host required the *shortest* period to be 44. Preserve
        # its negative verdict and independently revalidate the whole input.
        require(hashlib.sha256(contents).hexdigest()=='d6ebc594cdb64d847da4125a3dc55f44912f6ca38ef200fe2b57db1d14c7ccc6',
                'original v51 A report changed')
        check(event,name,verified=False,driverVerified=True,progressVerified=True)
        check(event['wave'],name,verified=True,shortestPeriodWords=22)
    return event


def check_live(event, key, name, rid, *, version, acquisition=1, previous=0):
    """Reconstruct all three ARM-relative checks before trusting the payload."""
    normal=version not in (51,53)
    early_host=version==51 and name=='A'
    require(acquisition==1 or (version>=54 and acquisition==2),key+' invalid arm sequence')
    if 54<=version<=55:
        require(event.get('pass')==acquisition,key+' arm number')
    check(event, key, card=name, registryID=rid, verified=not early_host, driverVerified=True,
          continuousVerified=False, synchronized=False, calibrated=False,
          error=0, stage=10, flags=0x7c7f, fault=[0,0], adc=0x8e0, clock=0x80000440,
          referenceRouteCommands=15, triggerMask=0, masks=[65535,65535],
          ratio=250, progressVerified=True)
    require(event['states'] in ([1,3,5,1], [1,5,5,1]) and
            event['stateMask']==(40 if event['states'][1]==3 else 32) and
            0<=event['status']<2**32 and not event['status']&256, key+' active acquisition state')
    require(event['controls'] in ([0,0],[4,4]) and event['eventRoute'] in ([2,16,2],[0,16,0]) and
            event['memory'] in ([211,0,19],[211,0,211]) and len(event['streamStates'])==2 and
            all(v in (0x402,0x40402) for v in event['streamStates']),key+' live cleanup')
    n, idle, serial, config=(event[k] for k in ('statePolls','idlePolls','serialPolls','configPolls'))
    require(4<=n<=128 and 3<=idle<=384 and serial>=4 and config>=4 and
            event['registerReads']==(104 if version>=55 else 92)+n+idle+serial+config<=2304 and
            event['registerWrites']==(51 if version>=55 else 48)+2*(n+idle)<=1120, key+' controller budget')
    p=event['writeProgress']
    require(len(p)==3, key+' active samples')
    for i,s in enumerate(p):
        check(s,key,completedRecords=0,state=5)
        require(0<=s['beforeUS']<=s['afterUS']<5000 and 20800<=s['rawBytes']<258048 and
                (not i or (p[i-1]['rawBytes']<s['rawBytes'] and p[i-1]['afterUS']<=s['beforeUS'])),
                key+' open-slot position')
    require(p[1]['afterUS']<=event['beforeTransferUS']<=event['afterTransferUS']<=p[2]['beforeUS']
            and p[2]['afterUS']<=event['elapsedUS'] and
            event['counters']==[p[1]['rawBytes'],0,p[2]['rawBytes'],0],key+' TTC bracket')
    check(event['wave'],key,normalADC=normal,signed10Aligned=True)
    if version>=55:
        require(previous==0 if acquisition==1 else 20800<=previous<262144,key+' previous stop')
        check(event,key,freshVerified=True,previousStopped=previous)
        require(event['baseline'] in ([0,0],[previous,0]) and
                64<=event['freshBytes']<20800 and
                0<=event['freshStartUS']<=event['freshEndUS']<=p[0]['beforeUS'] and
                p[2]['rawBytes']<=event['stoppedPosition']==event['stablePosition']<262144,
                key+' old position did not reset or new end moved')
    else:
        check(event,key,baseline=[0,0])
    amounts=(8192,8192,256) if version==53 else (8192,8448) if version>=54 else (16640,)
    if len(amounts)>1:
        check(event,key,completedGrants=len(amounts),creditVerified=True)
        require(len(event['grants'])==len(amounts) and event['wave']['firstCount']+event['wave']['credits'][2]<=8192,key+' initial grant')
        last,total,polls=event['beforeTransferUS'],0,0
        for item,size in zip(event['grants'],amounts):
            total+=size
            check(item,key,amount=size,cumulative=total,remaining=0)
            require(last<=item['beginUS']<=item['endUS']<=event['afterTransferUS'] and
                    polls<item['polls']<=1024,key+' block order')
            last,polls=item['endUS'],item['polls']
        require(event['wave']['transferPolls']==polls and total==16640,key+' block totals')
    else:
        require('grants' not in event,key+' unexpected block transfer')
    return check_wave(event['wave'],key,name,rid,size=16640,record=1,stride=262144,normal=normal,seek=0,
                      extra_grants=len(amounts)-1)


def live_properties(event):
    n=len(event.get('grants',[]))
    counts=dict(LiveIssued=n,LiveCompletedGrants=n) if n else {}
    fields=dict(**counts,LiveReady=1,LiveFailure=0,LiveFlags=0x7c7f,LiveState=5,LiveIdle=1,LiveObserved=3,
                LiveReads=event['registerReads'],LiveWrites=event['registerWrites'],LiveRatio=250,
                LiveProgress=1,LivePayload=1,LiveDMA=0xeff,LiveDMAFailure=0,LiveStopped=65535,
                LiveCompleted=3,LivePrepared=3,LiveBytes=16640,LiveRestored=1)
    if 'stablePosition' in event:
        fields.update(LiveInitial=event['baseline'][0],LiveFresh=event['freshBytes'],LiveStable=event['stablePosition'])
    if event.get("pass")==2:
        return {"Repeat"+k[4:]:v for k,v in fields.items()}
    return fields


def stale_progress_54(root, name, rid, probe):
    raw=(root/'v54-A-repeat.json').read_bytes()
    require(name=='A' and hashlib.sha256(raw).hexdigest()=='da09cc1e093bc9e25a9f14da73b7c340db83bed9e5de91af049534e603e16a84',
            'v54 first repeat report')
    e=json.loads(raw)
    check(e,name,card=name,registryID=rid,verified=False,driverVerified=False,progressVerified=False,
          error=17,stage=6,flags=0x7c1f,baseline=[111552,0],states=[1,0xffffffff,0xffffffff,1],
          writeProgress=[],grants=[],completedGrants=0,triggerMask=0,statePolls=0,ratio=250,
          controls=[0,0],eventRoute=[2,16,2],adc=0x8e0,clock=0x80000440,masks=[65535,65535],
          registerReads=189,registerWrites=50)
    check(e['wave'],name,verified=False,transferVerified=False,rawWords16=[],observedBytes=0)
    check(e['wave']['dma'],name,verified=False,stage='configure',error='prerequisite',
          busMasterEnabled=False,busMasterRequested=False,busMasterWindowUS=0,engineStarted=False,
          prepared=3,completed=3,pciRestored=True,buffersIntact=True,buffersRetained=False,
          beforeStopMask=65535,registerWrites=48,registerReads=78,fetchPolls=0,stopPolls=0)
    check(probe,name,RepeatFailure=17,RepeatFlags=0x7c1f,RepeatIssued=0,RepeatCompletedGrants=0,
          RepeatObserved=0,RepeatReady=0,RepeatReads=189,RepeatWrites=50,RepeatDMA=192,
          RepeatDMAFailure=28,RepeatRestored=1,RepeatPrepared=3,RepeatCompleted=3,
          RepeatBytes=0,RepeatIdle=1,RepeatStopped=0,RepeatRatio=250,RepeatState=0xffffffff,
          RepeatPayload=0,RepeatProgress=0)
    return dict(e,reason='nonzeroPositionBeforeArm')


def verify(root, version=7, *, allow_v13_gap=False):
    require(version in (7, 9, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95, 96, 97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 127, 128, 129, 130, 131, 132, 133, 134, 135, 136, 137, 138, 139, 140, 141, 142, 143, 144, 145, 146, 147, 148, 149, 150, 151, 152, 153, 154, 155, 156, 157, 158, 159, 160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 170, 171, 172, 173, 174, 175, 176, 177, 178, 179, 180, 181, 182, 183, 184, 185, 186, 187, 188, 189, 190, 191, 192, 193, 194, 195, 196, 197, 198, 199, 200, 201, 202, 203, 204, 205, 206, 207, 208, 209, 210, 211, 212, 213, 214, 215, 216, 217, 218, 219, 220, 221, 222, 223, 224, 225, 226, 227, 228, 229, 230, 231, 232, 233, 234, 235, 236, 237, 238, 239, 240, 241, 242, 243, 244, 245, 246, 247, 248, 249, 250, 251, 252, 253, 254, 255, 256, 257, 258, 259, 260, 261, 262, 263, 264, 265, 266, 267, 268, 269, 270, 271, 272, 273, 274, 275, 276, 277, 278, 279, 280, 281, 282, 283, 284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309), 'unknown probe')
    if version == 98:
        if __package__:
            from .verify_edge_record import verify_binding
        else:
            from verify_edge_record import verify_binding
        return verify_binding(root,version)
    if version in (95,96,97):
        if __package__:
            from .verify_edge_record import verify_short_reverse_stop
        else:
            from verify_edge_record import verify_short_reverse_stop
        return verify_short_reverse_stop(root,version)
    if version == 94:
        if __package__:
            from .verify_full_analog import verify_reverse_stop
        else:
            from verify_full_analog import verify_reverse_stop
        return verify_reverse_stop(root)
    if version >= 205:
        # A comparator start trial leaves no waveform. Select its complete
        # binding audit before the generic full-speed fallback can run.
        def present(name):
            path = Path(root) / f'v{version}-{name}.json'
            require(not path.is_symlink(), 'linked trigger evidence')
            return path.exists()

        local = {x for x in ('A-comparator-start', 'B-comparator-start', 'A-comparator-start-cache',
                             'B-comparator-start-cache', 'desk-comparator-start') if present(x)}
        shared = {x for x in ('AB-gate', 'AB-gate-cache', 'desk-joint-gate') if present(x)}
        if local or shared:
            require(not (local and shared) and not any(present(x) for x in
                    ('A-burst-desk', 'A-return-desk', 'A-stream-front-desk', 'A-manual-desk',
                     'AB-start', 'A-tick', 'AB-input-desk', 'A-input-desk', 'A-sense', 'AB-duo', 'AB-desk')),
                    'mixed start and acquisition evidence')
            if shared:
                require(version >= 212, 'shared comparator start version')
                if __package__:
                    from .verify_joint_gate import verify_binding
                else:
                    from verify_joint_gate import verify_binding
            elif __package__:
                from .verify_comparator_start import verify_binding
            else:
                from verify_comparator_start import verify_binding
            return verify_binding(root, version)
    if version == 185 or (version >= 186 and (Path(root)/f'v{version}-A-burst-desk.json').exists()):
        if __package__:
            from .verify_burst import verify_binding
        else:
            from verify_burst import verify_binding
        return verify_binding(root,version)
    if version>=119 and (Path(root)/f'v{version}-A-return-desk.json').exists():
        if __package__:
            from .verify_manual import verify_binding
        else:
            from verify_manual import verify_binding
        return verify_binding(root,version,step=True)
    if version>=118 and (Path(root)/f'v{version}-A-stream-front-desk.json').exists():
        if __package__:
            from .verify_front_stream import verify_binding
        else:
            from verify_front_stream import verify_binding
        return verify_binding(root,version)
    if version>=116 and (Path(root)/f'v{version}-A-manual-desk.json').exists():
        if __package__:
            from .verify_manual import verify_binding
        else:
            from verify_manual import verify_binding
        return verify_binding(root,version)
    if version>=203 and (Path(root)/f'v{version}-AB-start.json').exists():
        if __package__:
            from .verify_launch import verify_binding
        else:
            from verify_launch import verify_binding
        return verify_binding(root,version)
    if version>=115 and (Path(root)/f'v{version}-A-tick.json').exists():
        if __package__:
            from .verify_tick import verify_binding
        else:
            from verify_tick import verify_binding
        return verify_binding(root,version)
    if version>=143 and (Path(root)/f'v{version}-AB-input-desk.json').exists():
        if __package__:
            from .verify_joint_input import verify_binding
        else:
            from verify_joint_input import verify_binding
        return verify_binding(root,version)
    if version>=113 and (Path(root)/f'v{version}-A-input-desk.json').exists():
        if __package__:
            from .verify_input import verify_binding
        else:
            from verify_input import verify_binding
        return verify_binding(root,version)
    if version>=110 and (Path(root)/f'v{version}-A-sense.json').exists():
        if __package__:
            from .verify_sense import verify_binding
        else:
            from verify_sense import verify_binding
        return verify_binding(root,version)
    if version>=108 and (Path(root)/f'v{version}-AB-duo.json').exists():
        if __package__:
            from .verify_duo import verify_binding
        else:
            from verify_duo import verify_binding
        return verify_binding(root,version)
    if version>=106 and (Path(root)/f'v{version}-AB-desk.json').exists():
        if __package__:
            from .verify_paired import verify_binding
        else:
            from verify_paired import verify_binding
        return verify_binding(root,version)
    if version in (91,92,93,99,100,101,102,103,104,105,106,107,108,109,110,111,112,113,114,115,116,117,118,119,120,121,122,123,124,125,126,127,128,129,130,131,132,133,134,135,136,137,138,139,140,141,142,143,144,145,146,147,148,149,150,151,152,153,154,155,156,157,158,159,160,161,162,163,164,165,166,167,168,169,170,171,172,173,174,175,176,177,178,179,180,181,182,183,184,185,186,187,188,189,190,191,192,193,194,195,196,197,198,199,200,201,202,203,204,205,206,207,208,209,210,211,212,213,214,215,216,217,218,219,220,221,222,223,224,225,226,227,228,229,230,231,232,233,234,235,236,237,238,239,240,241,242,243,244,245,246,247,248,249,250,251,252,253,254,255,256,257,258,259,260,261,262,263,264,265,266,267,268,269,270,271,272,273,274,275,276,277,278,279,280,281,282,283,284,285,286,287,288,289,290,291,292,293,294,295,296,297,298,299,300,301,302,303,304,305,306,307,308,309):
        if __package__:
            from .verify_full_analog import verify_binding
        else:
            from verify_full_analog import verify_binding
        return verify_binding(root,version)
    if version == 90:
        if __package__:
            from .verify_edge_record import verify_time_stop
        else:
            from verify_edge_record import verify_time_stop
        return verify_time_stop(root)
    if version == 89:
        if __package__:
            from .verify_calibration import verify_offset_stop
        else:
            from verify_calibration import verify_offset_stop
        return verify_offset_stop(root)
    if version == 88:
        if __package__:
            from .verify_calibration import verify_binding
        else:
            from verify_calibration import verify_binding
        return verify_binding(root, version)
    if version in (75,76,77):
        if __package__:
            from .verify_deferred import verify_binding
        else:
            from verify_deferred import verify_binding
        return verify_binding(root,version)
    if version in (83,84,86):
        if __package__:
            from .verify_ring import verify_binding
        else:
            from verify_ring import verify_binding
        return verify_binding(root,version)
    if version==81:
        if __package__:
            from .verify_preview import verify_binding
        else:
            from verify_preview import verify_binding
        return verify_binding(root,version)
    if version in (78,79,80,82,85,87):
        if __package__:
            from .verify_routed import verify_binding
        else:
            from verify_routed import verify_binding
        return verify_binding(root,version)
    if version==74:
        if __package__:
            from .verify_cross import verify_binding
        else:
            from verify_cross import verify_binding
        return verify_binding(root,version)
    if version in (71,72,73):
        if __package__:
            from .verify_trigger import verify_binding
        else:
            from verify_trigger import verify_binding
        return verify_binding(root,version)
    if version==70:
        if __package__:
            from .verify_direct import verify_binding
        else:
            from verify_direct import verify_binding
        return verify_binding(root,version)
    if __package__:
        from . import verify_stream
    else:
        import verify_stream
    blocks = version in verify_stream.VERSIONS
    phases = V9_PHASES if version == 9 else PHASES
    rechecks = V9_RECHECKS if version == 9 else RECHECKS
    stable = ({('checked-a', 'B'), ('inventory-a', 'B'), ('checked-b', 'A'),
               ('inventory-b', 'A'), ('live', 'A'), ('live', 'B')} if version == 9 else
              {('after-a', 'B'), ('checked-a', 'B'), ('after-b', 'A')})
    if version >= 11:
        phases, rechecks = V11_PHASES, V11_RECHECKS
        stable = {(phase, name) for phase in phases for name in 'AB'
                  if phase == 'live' or phase.endswith('-' + ('b' if name == 'A' else 'a'))}

    if version == 12:
        phases = dict(list(V11_PHASES.items())[:-2], **{'normal-a': (2, 2), 'live': (2, 2)})
        rechecks = {name: ('first', 'aligned') for name in 'AB'}
        stable.add(('normal-a', 'B'))

    if version >= 13:
        phases = dict(list(V11_PHASES.items())[:-2])
        if version >= 15:
            phases.update({'map-a': (2, 2), 'map-b': (2, 2)})
            stable.update({('map-a','B'), ('map-b','A')})
        if version >= 16:
            phases.update({'link-a': (2, 2), 'link-b': (2, 2)})
            stable.update({('link-a','B'),('link-b','A')})
        if version >= 18:
            phases.update({'stamp-a': (2, 2), 'stamp-b': (2, 2)})
            stable.update({('stamp-a','B'), ('stamp-b','A')})
        if blocks or 51<=version<=55:
            phases.update({'stream-a':(2,2),'stream-b':(2,2)})
            stable.update({('stream-a','B'),('stream-b','A')})
            if 54<=version<=55:
                phases.update({'repeat-a':(2,2),'repeat-b':(2,2)})
                stable.update({('repeat-a','B'),('repeat-b','A')})
        elif version >= 25:
            for step in (('record','events','wave') if version==29 else ('record','wave')):
                for name in 'AB':
                    phase = step+'-'+name.lower()
                    phases[phase] = (2,2)
                    stable.add((phase, 'B' if name=='A' else 'A'))
                    if version>=32 and step=='wave':
                        phase='wave2-'+name.lower()
                        phases[phase]=(2,2)
                        stable.add((phase,'B' if name=='A' else 'A'))
        if version == 14:
            phases.update({'response-a': (2, 2), 'response-b': (2, 2)})
            stable.update({('response-a','B'), ('response-b','A')})
        normal_frames = {13:4, 14:1}.get(version,0)
        for name in 'AB':
            for i in range(1, normal_frames + 1):
                phase = f'normal-{name.lower()}-{i}'
                phases[phase] = (2, 2)
                stable.add((phase, 'B' if name == 'A' else 'A'))
        phases.update(both=(3, 3), live=(3, 3))

    if version in (66,68):
        phases=dict(list(phases.items())[:list(phases).index('stream-b')+1])
        rechecks={name:('first','aligned') for name in 'AB'}
        require(not any((root/f'v{version}-{key}.json').exists() for key in
                ('both','host-both','live','host-live','A-recheck-both','B-recheck-both')) and
                not any(root.glob(f'v{version}-B-*.raw')), 'unexpected action after rejected stream')
    if version==54:
        phases=dict(list(phases.items())[:list(phases).index('repeat-a')+1])
        rechecks={name:('first','aligned') for name in 'AB'}
        require(not any((root/f'v54-{key}.json').exists() for key in
            ('B-repeat','repeat-b','host-repeat-b','both','live','A-recheck-both','B-recheck-both')) and
            not any(root.glob('v54-*-repeat.raw')), 'unexpected action after stale progression')
    if version in (16,18,19,21,22,23,24):
        # These runs ended at the first failed A test. No further register access.
        phases = dict(list(phases.items())[:-3])
        rechecks = {name: ('first','aligned') for name in 'AB'}

    if version==30:
        require(not any((root/f'v{version}-{k}.json').exists() for k in ('record-b','B-timed','A-wave','B-wave','live','both')), 'unexpected action after saturated grant')
    if version==43:
        require(hashlib.sha256((root/'v43-A-timed.json').read_bytes()).hexdigest()==
                '62c56821697416e38386a78af94b2d00531a58745690385895f5afd131b1aefa',
                'v43 original stopped capture')
    if version==48:
        require(hashlib.sha256((root/'v48-A-timed.json').read_bytes()).hexdigest()==
                'eafaf9b809993a67964633d76e4c65f983613b05ac52823f418dc65e07a5d65d',
                'v48 original report before router decoder')
    if version in (32,33,34,43,47,48):
        stopped_after_first_record(root,version)
    if version in (25,26,30,32,33,34,43,47,48):
        # Stopped after the A controller report. No query afterwards.
        phases = dict(list(phases.items())[:list(phases).index('record-a')+1])
        rechecks = {name: ('first','aligned') for name in 'AB'}

    if version == 29:
        phases = dict(list(phases.items())[:list(phases).index('events-a')+1])
        rechecks = {name: ('first','aligned') for name in 'AB'}
        require(not any((root/f'v{version}-{key}.json').exists()
                        for key in ('B-events','events-b','A-wave','B-wave','both','live')),
                'unexpected operation after empty event FIFO')
    if version == 35:
        phases = dict(list(phases.items())[:list(phases).index('wave2-a')+1])
        rechecks = {name: ('first','aligned') for name in 'AB'}
        require(not any((root/f'v{version}-{key}.json').exists()
                        for key in ('B-wave','B-wave2','wave-b','wave2-b','both','live'))
                and not any(root.glob('v35-*wave*-cached.*'))
                and sorted(p.name for p in root.glob('v35-*wave*.raw'))==['v35-A-wave.raw'],
                'unexpected readback after second seek failure')
    if version in (27,56):
        # The seek report is the last observation. No second request.
        phases = dict(list(phases.items())[:list(phases).index('wave-a')+1])
        rechecks = {name: ('first','aligned') for name in 'AB'}
        forbidden = ('A-wave-cached','B-wave','B-wave-cached','wave-b','host-wave-b','both','live')
        if version==56:
            forbidden+=('A-wave2','B-wave2','wave2-a','wave2-b','host-wave2-a','host-wave2-b',
                        'A-recheck-both','B-recheck-both')
            require(hashlib.sha256((root/'v56-A-wave.json').read_bytes()).hexdigest()==
                    'fab2e8f3490591700d65f876ef5c1a9ce439857b8579653e2685fa6053b16cbb' and
                    not any(root.glob("v56-*wave*.raw")), 'expected original v56 stopped seek')
        require(not any((root/f'v{version}-{key}.json').exists() for key in forbidden)
                and not any(root.glob(f'v{version}-*-wave.raw')), 'unexpected readback after failed seek')
    if version == 20:
        phases = {'before': (None, None), 'recovery-a': (None, None)}
    if version == 21:
        phases = {'before': (None, None), 'recovery-a': (None, None), **dict(list(phases.items())[1:])}
    if version in (20,21):
        stable.add(('recovery-a','B'))
    missing = []
    if allow_v13_gap:
        require(version == 13, 'gap exception only applies to the first v13 A snapshot')
        pair = [root / f'v13-{p}normal-a-1.json' for p in ('', 'host-')]
        if not any(p.exists() for p in pair):
            missing = ['normal-a-1']

    def read(key):
        return json.loads((root / f'v{version}-{key}.json').read_text(encoding='utf-8'))

    ids, last, events = {}, {}, {}
    previews = {name: [] for name in 'AB'}
    responses, mappings, links, stamps = {}, {}, {}, {}
    active, repeated = {}, {}
    records, record_events, waves, second = {}, {}, {}, {}
    expected_segments=2 if version>=32 else 1
    for phase, counts in phases.items():
        if phase in missing:
            # Both original frame files, the cache and CSV remain. Never
            # synthesize registry observations from the adjacent snapshots.
            first = read('A-normal-1')
            require(first == read('A-normal-1-cached'), 'A first frame cache mismatch')
            previews['A'].append(check_fifo(root, 'v13-A-normal-1', first, 'A', ids['A'], False, 1))
            continue
        p, s = read(phase), read(f'host-{phase}')
        both = all(n is not None for n in counts)
        check(p, phase, enumeration_ok=True, routing_ok=True, probe_ok=True,
              identity_ok=True, capabilities_ok=True, channels=4,
              acquisition_supported=False, fpga_signatures_ok=both, errors=[])
        check(s, f'host-{phase}', identityOK=True, probeOK=True, capabilitiesOK=True,
              acquisitionSupported=False, fpgaSignaturesOK=both, errors=[])
        require(len(p['cards']) == len(s['cards']) == 2, f'{phase} card count')
        for i, name in enumerate('AB'):
            n = counts[i]
            loaded = n is not None
            c, h = p['cards'][i], s['cards'][i]
            port = 2 + i
            key = f'{phase}.{name}'
            rid = ids.setdefault(name, c['registry_id'])
            check(c, key, registry_id=rid, port=port, pci='1093:c4c4', subsystem='1093:76d0',
                  via_8379=True, verified_at_load=loaded, fpga_signature_ok=loaded,
                  resourced=True, memory_bytes=262144, link_gen=1, link_width=4)
            check(h, 'host.' + key, port=port, registryID=int(rid, 16), bdf=c['bdf'],
                  barBytes=262144, channels=2, generation=1, lanes=4)
            for j in (0, 1):
                ch = name + str(j)
                check(p['channel_map'][ch], key + ch, channel=j, port=port, bdf=c['bdf'])
                check(s['channelPorts'], 'host.' + key, **{ch: port})
            obs = 'bind' if not loaded else ('recheck' if n else 'transfer')
            check(s['fpgaByCard'][name], key, lastSignatureOK=loaded, verifiedAtLoad=loaded,
                  rechecks=n or 0, observation=obs)
            r = c['probe']
            other=h['probe']
            if version==25 and key=='record-a.A':
                # A pair of missing UInt64 counter sentinels surfaced as
                # signed -1 in Swift's Int-valued IORegistry projection.
                check(other,key,RecordAfterBytes=-1,RecordAfterCount=-1)
                other=dict(other,RecordAfterBytes=2**64-1,RecordAfterCount=2**64-1)
            require(other == r, f'{key} Swift and Python disagree')
            check(r, key, ProbeVersion=version, ChipSignature=0xC0107AD0, ChipSubsystem=0x76D01093,
                  CoreDescriptor=0x50489030, IOPortDescriptor=0x02090004, DMABase=8192,
                  PCICommand=0, Channels=2, BAR0Bytes=262144, FPGAProbe=2 if loaded else 1,
                  ConfigStatus=32 if loaded else 1, FPGASignature=OHIO if loaded else 0)
            if loaded:
                check(r, key, TopazRestored=1, TopazFailure=0, TopazStage=8, TopazDrains=DRAINS,
                      TopazWords=WORDS, TopazSignature=OHIO, TopazFinalStatus=32, TopazDoneStatus=32,
                      Info14=0, Info18=0)
            else:
                require('TopazStage' not in r, f'{key} unexpected load')
            if n:
                check(r, key, Recheck=n, RecheckRestored=1)
            else:
                require(not r.get('Recheck'), f'{key} unexpected recheck')
            if version == 20:
                if name == 'A' and phase == 'recovery-a':
                    repair = read('A-recovery')
                    check(repair, key, card=name, registryID=rid, verified=False, pciRestored=True,
                          beforeMask=65535, afterMask=0, busMasterRequested=False,
                          initialMode='0x19990010', finalMode='0x19990010', error='confirm',
                          engineState='0x1000C002', registerReads=42, registerWrites=0,
                          lastOffset='0x00002248', lastValue='0x00000000')
                    expected = dict(last[name], RecoveryReady=0, RecoveryFailure=10, RecoveryRestored=1,
                                    RecoveryReads=42, RecoveryWrites=0, RecoveryStopped=0)
                    require(expected == r, f'{key} A recovery stop mismatch')
                elif phase == 'recovery-a':
                    require(last[name] == r, f'{key} peer changed')
                else:
                    require(not any(k.startswith(('Recovery', 'Link', 'Map', 'Stamp', 'Start', 'Align', 'Survey',
                                                  'Pattern')) and k != 'LinkStatus' for k in r),
                            f'{key} unexpected evidence')
                last[name] = r
                continue
            if version == 21:
                if name=='A' and phase!='before':
                    repair = read('A-recovery')
                    require(repair == read('A-recovery-cached'), f'{key} recovery cache')
                    initial=int(repair['initialMode'],16)
                    engine=int(repair['engineState'],16)
                    original=initial==0x19990010
                    clean=original and repair['registerWrites']==0
                    require('error' not in repair and engine&0x08000fff==2 and
                            (clean or (initial in (0x19990010,0x1999c010) and engine&0x8000)), f'{key} recovery mode')
                    check(repair,key,card=name,registryID=rid,verified=True,pciRestored=True,
                          beforeMask=65535,afterMask=65535,busMasterRequested=False,finalMode='0x19990010',
                          registerReads=80 if clean else 83 if original else 84,
                          registerWrites=0 if clean else 2 if original else 3,
                          lastOffset='0x00000448',lastValue='0x00000001')
                    check(r,key,RecoveryReady=1,RecoveryFailure=0,RecoveryRestored=1,
                          RecoveryReads=repair['registerReads'],RecoveryWrites=repair['registerWrites'],
                          RecoveryStopped=65535)
                    if phase=='recovery-a':
                        require(last[name]=={k:v for k,v in r.items() if not k.startswith('Recovery')},
                                f'{key} unexpected recovery changes')
                else:
                    require(not any(k.startswith('Recovery') for k in r), f'{key} unexpected recovery')
            if (phase, name) in stable:
                require(last[name] == r, f'{key} peer snapshot changed')
            if version >= 11:
                started = list(phases).index(phase) >= list(phases).index('startup-' + name.lower())
                aligned = n is not None and n >= 2
                require(('StartStage' in r) == started and ('AlignStage' in r) == aligned,
                        f'{key} unexpected startup state')
                require(p['startup_by_card'] == s['startupByCard'] and
                        (name in p['startup_by_card']) == started, f'{key} startup mismatch')
                complete = all(v is not None and v >= 2 for v in counts)
                check(p, phase, adc_alignment_ok=complete)
                check(s, phase, adcAlignmentOK=complete)
                if started:
                    check(p['startup_by_card'][name], key, adcAligned=aligned)
                    check_startup(read, name, r, rid, False)
                    if aligned:
                        check_startup(read, name, r, rid, True)
            if version >= 9:
                if list(phases).index(phase) >= list(phases).index('inventory-' + name.lower()):
                    check(r, key, TableCRC=0x625f, TableNodes=4, TableReads=148, TableRevision=1,
                          SurveyRestored=1, SurveyFailure=0, TableFailure=0, HardwareWord=257,
                          OldestHW=1, BankTypes=0x1212, Bank0MiB=1024, Bank1MiB=1024,
                          ADCStatus=0x10805, FPGAOptions=0x728, ClockStatus=0x800004c0, PLLStatus=13)
                else:
                    require('SurveyFailure' not in r, f'{key} unexpected inventory')
            if version >= 15:
                require(not any(k.startswith('Response') for k in r), f'{key} unexpected response')
                if phase == 'map-' + name.lower():
                    event = read(f'{name}-map')
                    require(event == read(f'{name}-map-cached'), f'{name} map cache mismatch')
                    check(event, key, card=name, registryID=rid, verified=True, driverStatus='0x00000000',
                          stage=4, prepared=4, completed=4, pageBytes=16384, registerReads=42, buffersIntact=True,
                          pciRestored=True, busMasterRequested=False, dmaTransferVerified=False,
                          lastOffset='0x00021070', lastValue=event['registers']['0x21070'])
                    require('error' not in event and len(event['segments']) == 2 and
                            all(type(n) is int and 1 <= n <= 31 for n in event['segments']) and
                            event['firstLinkBytes'] == [(n+1)*16 for n in event['segments']] and
                            len(event['directionFlags']) == len(event['requires64Bit']) == 4 and
                            all(v in (1+(i%2),3) for i,v in enumerate(event['directionFlags'])) and
                            all(type(v) is bool for v in event['requires64Bit']), f'{key} DMA map sizes')
                    require(set(event['registers']) == {'0xA4','0x2154','0x2160','0x2254','0x2260','0x24800',
                            '0x26800','0x21060','0x2103C','0x2108C','0x21070'} and
                            all(0 <= int(v,16) < 0xffffffff for v in event['registers'].values()),
                            f'{key} DMA status')
                    require(last[name] == {k:v for k,v in r.items() if not k.startswith('Map')},
                            f'{key} unexpected map change')
                    mappings[name] = event
                if name in mappings:
                    masks = []
                    for label in ['enginesWithStartBit','enginesWithStopBit']:
                        bits = mappings[name][label]
                        require(bits == sorted(set(bits)) and set(bits) <= set(range(16)), f'{key} {label}')
                        masks.append(sum(1 << i for i in bits))
                    check(r, key, MapFailure=0, MapReady=1, MapRestored=1, MapPrepared=4, MapCompleted=4,
                          MapReads=42, MapActive=masks[0], MapStopped=masks[1])
                else:
                    require(not any(k.startswith('Map') for k in r), f'{key} unexpected DMA map')
            if version == 16:
                if phase == 'link-a' and name == 'A':
                    e = read('A-link')
                    check(e,key,card='A',registryID=rid,verified=False,stage='fetch',error='timeout',engine=1,
                          prepared=2,completed=2,afterStopMask=65535,beforeStopMask=65535,linkBytes=32,
                          mappedPageBytes=16384,driverStatus='0x00000000',faultOffset='0x00002160',
                          faultValue='0x10000001',transferredBytes=0,registerReads=4223,registerWrites=54,
                          busMasterRequested=True,busMasterEnabled=True,busMasterDisabled=True,pciRestored=True,
                          buffersIntact=True,buffersRetained=False,engineStarted=True,engineStopped=True,
                          linkFetched=False,linkCleared=True,evidence=0,fetchPolls=2048,stopPolls=1,
                          engineStates=['0x90B54001','0x10000001','0x10008001'],
                          operations=['0x02000002','0x00000001','0x00000002'],dmaTransferVerified=False,
                          streamStates=['0x00040402','0x00000402'])
                    require(0 < e['busMasterWindowUS'] <= e['elapsedUS'],key+' duration')
                    check(r,key,LinkFailure=16,LinkFlags=0x2fb,LinkReady=0,LinkRestored=1,LinkPrepared=2,
                          LinkCompleted=2,LinkStopped=65535,LinkEvidence=0,LinkReads=e['registerReads'],
                          LinkWrites=54)
                    require(last[name] == {k:v for k,v in r.items() if not k.startswith('Link') or k=='LinkStatus'},
                            key+' unexpected link change')
                    links['A'] = e
                else:
                    require(not any(k.startswith('Link') and k!='LinkStatus' for k in r),f'{key} unexpected link')
            if version >= 17:
                if phase == 'link-' + name.lower():
                    event = read(f'{name}-link')
                    require(event == read(f'{name}-link-cached'), f'{key} link cache mismatch')
                    check_dma(event, key, name, rid)
                    require(last[name] == {k:v for k,v in r.items() if not k.startswith('Link') or k=='LinkStatus'},
                            f'{key} unexpected link change')
                    links[name] = event
                if name in links:
                    e = links[name]
                    check(r,key,LinkFailure=0,LinkFlags=0xeff,LinkReady=1,LinkRestored=1,LinkPrepared=3,
                          LinkCompleted=3,LinkStopped=65535,LinkEvidence=e['evidence'],LinkReads=e['registerReads'],
                          LinkWrites=57)
                else:
                    require(not any(k.startswith('Link') and k!='LinkStatus' for k in r),f'{key} unexpected link')
            if version >= 18:
                if phase == 'stamp-' + name.lower():
                    event = read(f'{name}-stamp')
                    if version == 18:
                        require(name=='A', f'{key} unexpected attempt on B')
                        check(event,key,card=name,registryID=rid,verified=False,flags=768,events=[],
                              originalTiming='0x00000000',originalEvent='0x00000002',originalPacket='0x00000000',
                              observedBytes=0,transferPolls=0,resetPolls=0,changedWords=0,fifoReads=0,fifoWrites=2)
                        check(event['dma'],key,card=name,registryID=rid,error='prerequisite',stage='configure',
                              faultOffset='0x00026818',faultValue='0x00000000',engine=2,verified=False,
                              prepared=3,completed=3,beforeStopMask=65535,afterStopMask=0,registerReads=89,
                              registerWrites=54,engineStarted=False,busMasterRequested=False,busMasterEnabled=False,
                              busMasterWindowUS=0,buffersIntact=True,buffersRetained=False,pciRestored=True,
                              dmaTransferVerified=False,streamStates=['0x00040402','0x00000402'])
                    elif version == 19:
                        require(name=='A', f'{key} unexpected attempt on B')
                        check(event,key,card=name,registryID=rid,verified=False,flags=7,events=[],
                              originalTiming='0x00000000',originalEvent='0x00000002',originalPacket='0x00000000',
                              packetReadback='0x00000000',descriptorBytes=64,observedBytes=0,remainingBytes=24,
                              streamStatus=['0x00040101','0x00040101','0x00040402'],
                              transferPolls=0,resetPolls=1,changedWords=0,fifoReads=0,fifoWrites=1)
                        check(event['dma'],key,card=name,registryID=rid,error='transfer',stage='transfer',
                              faultOffset='0x00026810',faultValue='0x00000018',engine=2,verified=False,
                              prepared=3,completed=0,beforeStopMask=65535,afterStopMask=0,registerReads=135,
                              registerWrites=67,engineStarted=True,busMasterRequested=True,busMasterEnabled=True,
                              busMasterWindowUS=332,evidence=562,engineStopped=True,transferredBytes=0,
                              buffersIntact=False,buffersRetained=True,pciRestored=True,busMasterDisabled=True,
                              addressModeRestored=False,linkCleared=False,dmaTransferVerified=False,
                              engineStates=['0x90000002','0x10004002','0x1000C002'])
                    elif version == 24:
                        require(name=='A', f'{key} unexpected timestamp on B')
                        check(event,key,card=name,registryID=rid,verified=False,flags=14303,
                              originalTiming='0x00000000',originalEvent='0x00000002',originalPacket='0x00000000',
                              packetReadback='0x00000000',descriptorBytes=64,observedBytes=16,remainingBytes=24,
                              afterGrant=32,beforeGrant=0,primePolls=1,primedStatus='0x00000401',
                              firstAfterPulse=24,lastAfterPulse=24,gateStatus=['0x9999C010']*2,
                              routeStatus=['0x00000000','0x00002000','0x00002000','0x00000000'],
                              pulseEngine='0x10004002',pulseEvidence=625,limitBytes=40,
                              streamStatus=['0x00000101','0x00040101','0x00040402'],
                              prefixBytes=8,committedBeforeTrigger=8,sourceRead='0x00000002',forcedFIFO=False,
                              fifoStatus=['0x60202004','0x60202005','0x60202007','0x60202004'],
                              transferPolls=1,resetPolls=1,changedWords=2,fifoReads=96,fifoWrites=4,
                              synchronizationVerified=False,waveformDMAVerified=False)
                        expected = (0x200000003ADAB745,0x20000006CF391D6B)
                        require(len(event['events'])==len(expected), f'{key} timestamp word count')
                        for item,word in zip(event['events'],expected):
                            check(item,key,raw=f'0x{word:016X}',tag=1,kind='DataPathTrig',
                                  value61=str(word&((1<<61)-1)))
                        check(event['dma'],key,card=name,registryID=rid,error='payload',stage='validate',
                              faultOffset='0x00000004',faultValue='0x00000000',engine=2,verified=False,
                              prepared=3,completed=3,beforeStopMask=65535,afterStopMask=65535,registerReads=338,
                              registerWrites=81,engineStarted=True,busMasterRequested=True,busMasterEnabled=True,
                              busMasterWindowUS=2125,evidence=562,engineStopped=True,transferredBytes=16,
                              buffersIntact=True,buffersRetained=False,pciRestored=True,busMasterDisabled=True,
                              addressModeRestored=True,linkCleared=True,dmaTransferVerified=False,
                              linkFetched=True,linkBytes=32,nextLinkBytes=48,fetchPolls=1,inputAddressMatched=True,
                              successorMatched=True,mappedPageBytes=16384,driverStatus='0x00000000',
                              operations=['0x00000002','0x00000001','0x00000002'],stopPolls=1,
                              streamStates=['0x00040402']*2,engineStates=['0x10000002','0x10004002','0x1000C002'])
                    elif version == 23:
                        require(name=='A', f'{key} unexpected timestamp on B')
                        check(event,key,card=name,registryID=rid,verified=False,flags=13279,events=[],
                              originalTiming='0x00000000',originalEvent='0x00000002',originalPacket='0x00000000',
                              packetReadback='0x00000000',descriptorBytes=0,observedBytes=0,remainingBytes=24,
                              afterGrant=32,beforeGrant=0,primePolls=1,primedStatus='0x00000401',
                              firstAfterPulse=24,lastAfterPulse=24,gateStatus=['0x9999C010']*2,
                              pulseEngine='0x10000002',pulseOffsetBytes=0,limitBytes=40,
                              streamStatus=['0x00000101','0x00040101','0x00040402'],
                              prefixBytes=8,committedBeforeTrigger=0,sourceRead='0x00000002',forcedFIFO=False,
                              fifoStatus=['0x60202004','0x60202005','0x60202007','0x60202004'],
                              transferPolls=741,resetPolls=1,changedWords=0,fifoReads=96,fifoWrites=4,
                              synchronizationVerified=False,waveformDMAVerified=False)
                        check(event['dma'],key,card=name,registryID=rid,error='transfer',stage='transfer',
                              faultOffset='0x00026810',faultValue='0x00000018',engine=2,verified=False,
                              prepared=1,completed=1,beforeStopMask=65535,afterStopMask=65535,registerReads=5523,
                              registerWrites=81,engineStarted=True,busMasterRequested=True,busMasterEnabled=True,
                              busMasterWindowUS=30236,evidence=31,engineStopped=True,transferredBytes=0,
                              buffersIntact=True,buffersRetained=False,pciRestored=True,busMasterDisabled=True,
                              addressModeRestored=True,linkCleared=True,dmaTransferVerified=False,addressing='normal',
                              linkFetched=False,linkBytes=0,nextLinkBytes=0,fetchPolls=0,inputAddressMatched=True,
                              successorMatched=False,memoryAddressCleared=True,mappedPageBytes=16384,
                              operations=['0x00000002','0x00000001','0x00000002'],stopPolls=1,
                              streamStates=['0x00040402']*2,engineStates=['0x10004002','0x10000002','0x10008002'])
                    elif version in (21,22):
                        is22 = version == 22
                        require(name=='A', f'{key} unexpected timestamp on B')
                        if is22:
                            check(event,key,afterGrant=32,beforeGrant=0,primePolls=1,primedStatus='0x00000401',
                                  firstAfterPulse=24,lastAfterPulse=24,gateStatus=['0x9999C010']*2,
                                  pulseEngine='0x10004002',pulseEvidence=112)
                        check(event,key,card=name,registryID=rid,verified=False,flags=13279,events=[],
                              originalTiming='0x00000000',originalEvent='0x00000002',originalPacket='0x00000000',
                              packetReadback='0x00000000',descriptorBytes=64,observedBytes=0,remainingBytes=24,
                              streamStatus=['0x00000101' if is22 else '0x00040101','0x00040101','0x00040402'],
                              limitBytes=40 if is22 else 32,
                              prefixBytes=8,committedBeforeTrigger=0,sourceRead='0x00000002',forcedFIFO=False,
                              fifoStatus=['0x60202004','0x60202005','0x60202007','0x60202004'],
                              transferPolls=739 if is22 else 794,resetPolls=1,changedWords=0,fifoReads=96,fifoWrites=4)
                        check(event['dma'],key,card=name,registryID=rid,error='transfer',stage='transfer',
                              faultOffset='0x00026810' if is22 else '0x000022A4',
                              faultValue='0x00000018' if is22 else '0x00000000',engine=2,verified=False,
                              prepared=3,completed=3,beforeStopMask=65535,afterStopMask=65535,registerReads=5493 if is22 else 5065,
                              registerWrites=79 if is22 else 78,engineStarted=True,busMasterRequested=True,busMasterEnabled=True,
                              busMasterWindowUS=30275 if is22 else 30178,evidence=48,engineStopped=True,transferredBytes=0,
                              buffersIntact=True,buffersRetained=False,pciRestored=True,busMasterDisabled=True,
                              addressModeRestored=True,linkCleared=True,dmaTransferVerified=False,
                              engineStates=['0x10004002','0x10004002','0x1000C002'])
                    else:
                        require(event == read(f'{name}-stamp-cached'), f'{key} timestamp cache')
                        check_stamp(event,key,name,rid)
                    require(last[name] == {k:v for k,v in r.items() if not k.startswith('Stamp')},
                            f'{key} unexpected timestamp changes')
                    stamps[name] = event
                if version == 18 and name in stamps:
                    check(r,key,StampFailure=28,StampReady=0,StampDMA=192,StampFlags=768,StampBytes=0,
                          StampReads=89,StampWrites=54,StampPrepared=3,StampCompleted=3,StampRestored=1,
                          StampEvidence=0,StampStopped=0)
                elif version == 19 and name in stamps:
                    check(r,key,StampFailure=29,StampReady=0,StampDMA=1887,StampFlags=7,StampBytes=0,
                          StampReads=135,StampWrites=67,StampPrepared=3,StampCompleted=0,StampRestored=1,
                          StampEvidence=562,StampStopped=0)
                elif version in (21,22) and name in stamps:
                    check(r,key,StampFailure=29,StampReady=0,StampDMA=3839,StampFlags=13279,StampBytes=0,
                          StampReads=5493 if version==22 else 5065,StampWrites=79 if version==22 else 78,StampPrepared=3,StampCompleted=3,StampRestored=1,
                          StampEvidence=48,StampStopped=65535)
                elif version == 23 and name in stamps:
                    check(r,key,StampFailure=29,StampReady=0,StampDMA=0x1efb,StampFlags=13279,StampBytes=0,
                          StampReads=5523,StampWrites=81,StampPrepared=1,StampCompleted=1,StampRestored=1,
                          StampEvidence=31,StampStopped=65535)
                elif version == 24 and name in stamps:
                    check(r,key,StampFailure=32,StampReady=0,StampDMA=0xeff,StampFlags=14303,StampBytes=16,
                          StampReads=338,StampWrites=81,StampPrepared=3,StampCompleted=3,StampRestored=1,
                          StampEvidence=562,StampStopped=65535,StampRoute=1)
                elif name in stamps:
                    e = stamps[name]
                    d = e['dma']
                    check(r, key, StampFailure=0, StampFlags=e['flags'], StampDMA=0xeff, StampRoute=1,
                          StampReady=1, StampRestored=1, StampStopped=65535, StampPrepared=3,
                          StampCompleted=3, StampReads=d['registerReads'], StampWrites=d['registerWrites'],
                          StampBytes=e['observedBytes'], StampEvidence=d['evidence'])
                else:
                    require(not any(k.startswith('Stamp') for k in r), f'{key} unexpected stamp')
            if blocks:
                if phase=='stream-'+name.lower():
                    if version==66 and name=='B':
                        result=verify_stream.final_poll_timeout(root,rid)
                    elif version==68 and name=='B':
                        result=verify_stream.active_seek_rejected(root,rid)
                    else:
                        result,raw,tail=verify_stream.validate(read(name+'-stream'),name,rid,version)
                    require(last[name]=={k:v for k,v in r.items() if not k.startswith('Stream')},
                            key+' unrelated change during stream')
                    for label,data in ((('blocks',raw),('tail',tail)) if result['verified'] else ()):
                        require(data==(root/f'v{version}-{name}-{label}.raw').read_bytes(),key+' '+label+' data mismatch')
                    active[name]=result
                attrs={k:v for k,v in r.items() if k.startswith('Stream')}
                require(attrs==(verify_stream.properties(active[name]) if name in active else {}),
                        key+' stream properties changed')
            if 51<=version<=55:
                for acq,label,field,dest in ((1,'stream','Live',active),(2,'repeat','Repeat',repeated)):
                    if phase==label+'-'+name.lower():
                        if version==54 and acq==2:
                            require(len(active)==2 and last[name]=={k:v for k,v in r.items() if not k.startswith(field)},
                                    key+' unrelated change on pre-arm failure')
                            dest[name]=stale_progress_54(root,name,rid,r)
                            continue
                        if acq==2:
                            require(len(active)==2,key+' both previous windows required')
                        live=read_live(root,version,name,acq)
                        raw=check_live(live,key,name,rid,version=version,acquisition=acq,
                                       previous=active[name]["stablePosition"] if acq==2 else 0)
                        require(raw==(root/f'v{version}-{name}-{label}.raw').read_bytes(),key+' live data')
                        require(last[name]=={k:v for k,v in r.items() if not k.startswith(field)},
                                key+' unrelated change while acquiring')
                        wave={k:v for k,v in live['wave'].items() if k!='rawWords16'}
                        wave.update(sha256=hashlib.sha256(raw).hexdigest(),rawBytes=len(raw))
                        dest[name]=dict(live,wave=wave,revalidatedOffline=True)
                    observed={k:v for k,v in r.items() if k.startswith(field)}
                    require(observed==(live_properties(dest[name]) if name in dest else {}),
                            key+' unexpected active-slot evidence')
            if version >= 25:
                if phase=='record-'+name.lower():
                    if version>=30:
                        combined=read(name+'-timed')
                        if version==47:
                            failed_reference_47(root,combined,key,name,rid)
                        elif version==32:
                            failed_pair_32(root,combined,key,name,rid)
                        elif version in (33,34):
                            failed_partial_pair(root,combined,key,name,rid,version)
                        else:
                            check_timed(combined,key,name,rid,version=version)
                        event=combined['record']
                        record_events[name]=combined['events']
                    else:
                        event=read(name+'-record')
                    if version==26:
                        require(name=='A',key+' unexpected record')
                        check(event,key,card=name,registryID=rid,verified=False,stage='stop',error='count',
                              pciRestored=True,states=[1,3,10,1],stateMask='0x00000408',statePolls=2,
                              transitions=[[1,3],[2,10]],triggerMask=0,triggerPulses=0,softwareSources=4,
                              waveformDMAVerified=False,byteCounts=[0,0],recordCounts=[1,1],
                              requestedSamples=1024,pretrigger=512,divisor=1,recordStrideBytes=16384,
                              adc='0x000008E0',clock='0x80000440',memoryState=['0x000000D3','0x00000000','0x000000D3'],
                              flags=32255,registerReads=190,registerWrites=52,configPolls=67,idlePolls=4,
                              serialPolls=33,elapsedUS=3451,fault=['0x000210A8','0x00000000'],
                              control=['0x00000000']*2,route=['0x00000002','0x00000010','0x00000002'],
                              stoppedMasks=[65535,65535],streams=['0x00040402']*2,status='0x00000C03')
                    elif version==25:
                        require(name=='A',key+' unexpected record')
                        check(event,key,card=name,registryID=rid,verified=False,stage='observe',error='timeout',
                              pciRestored=True,states=[1,2,2,2],stateMask='0x00000004',statePolls=128,
                              waveformDMAVerified=False,byteCounts=[0,2**64-1],recordCounts=[0,2**64-1],
                              requestedSamples=1024,pretrigger=512,divisor=1,recordStrideBytes=16384,
                              adc='0x000008E0',clock='0x80000440',memoryState=['0x000000D3','0x00000000','0x000000D3'],
                              flags=26751,registerReads=433,registerWrites=294,configPolls=66,idlePolls=130,
                              serialPolls=32,elapsedUS=8041,fault=['0x000210A8','0x00000000'],
                              control=['0x00000000','0xFFFFFFFF'],route=['0x00000002','0x00000010','0xFFFFFFFF'],
                              stoppedMasks=[65535,65535],streams=['0x00040402']*2)
                    elif version<30:
                        require(event==read(name+'-record-cached'),key+' record cache')
                        check_record(event,key,name,rid)
                    changed=('Record','Events') if version>=30 else ('Record',)
                    require(last[name]=={k:v for k,v in r.items() if not k.startswith(changed)},
                            key+' unexpected change in record phase')
                    records[name]=event
                if version==47 and name in records:
                    check(r,key,RecordFailure=7,RecordReady=0,RecordRestored=1,RecordState=2,RecordIdle=1,
                          RecordReads=316,RecordWrites=309,RecordStatus=2**32-1,RecordFlags=31871,RecordStopped=65535,
                          RecordInitialBytes=0,RecordInitialCount=0,RecordCount=0,RecordAfterCount=2**32-1,RecordBytes=0,
                          RecordAfterBytes=2**32-1,RecordPolls=128,RecordPulses=1,RecordSources=4,RecordIdlePolls=4)
                elif version in (32,33,34) and name in records:
                    check(r,key,RecordFailure=17,RecordReady=0,RecordRestored=1,RecordState=10,RecordIdle=1,
                          RecordReads=196 if version==32 else 194,RecordWrites=57 if version==34 else 55,RecordStatus=3075,RecordFlags=32255,RecordStopped=65535,
                          RecordInitialBytes=0,RecordInitialCount=0,RecordCount=1,RecordAfterCount=1,RecordBytes=64,
                          RecordAfterBytes=64,RecordPolls=3,RecordPulses=0,RecordSources=4,RecordIdlePolls=4)
                elif version==26 and name in records:
                    check(r,key,RecordFailure=17,RecordFlags=32255,RecordReady=0,RecordRestored=1,
                          RecordState=10,RecordIdle=1,RecordReads=190,RecordWrites=52,RecordPolls=2,
                          RecordStopped=65535,RecordBytes=0,RecordCount=1,RecordAfterBytes=0,RecordAfterCount=1,
                          RecordSources=4,RecordPulses=0,RecordIdlePolls=4)
                elif version==25 and name in records:
                    check(r,key,RecordFailure=7,RecordFlags=26751,RecordReady=0,RecordRestored=1,
                          RecordState=2,RecordIdle=2,RecordReads=433,RecordWrites=294,RecordPolls=128,
                          RecordStopped=65535,RecordBytes=0,RecordCount=0,RecordAfterBytes=2**64-1,RecordAfterCount=2**64-1)
                elif name in records:
                    e=records[name]
                    if version==50:
                        check(r,key,RecordProgressCount=6)
                    elif version>=56 and not waited(version):
                        check(r,key,RecordProgressCount=0)
                    check(r,key,RecordFailure=0,RecordFlags=32767,RecordReady=1,RecordRestored=1,
                          RecordState=e['states'][2],RecordIdle=1,RecordReads=e['registerReads'],
                          RecordWrites=e['registerWrites'],RecordPolls=e['statePolls'],RecordStopped=65535,
                          RecordBytes=e['byteCounts'][0],RecordCount=expected_segments,RecordAfterBytes=e['byteCounts'][1],RecordAfterCount=expected_segments,
                          RecordInitialCount=0,RecordInitialBytes=0,RecordStatus=int(e['status'],16),
                          RecordSources=4,RecordPulses=e['triggerMask'],RecordIdlePolls=e['idlePolls'])
                else:
                    require(not any(k.startswith('Record') for k in r),key+' unexpected finite record')
                if version>=29:
                    if phase=='events-'+name.lower():
                        event=read(name+'-events')
                        if version==29:
                            require(name=='A',key+' unexpected second card')
                            check(event,key,card=name,registryID=rid,verified=False,transferVerified=False,
                                  pairObserved=False,timebaseVerified=False,synchronizationVerified=False,
                                  grantExhausted=False,flags=12935,tagMask=0,memoryState=[211,211],
                                  originalTiming=0,originalEvent=2,packet=[0,0],limitBytes=40,descriptorBytes=64,
                                  observedBytes=0,changedWords=0,events=[],route=[0,8192,8192,0],
                                  streamState=[0x40401,0x40101,0x40101,0x40402],credits=[0,40,40,40],
                                  gate=[0x9999c010,0xffffffff],transferPolls=787,primePolls=1,
                                  resetPolls=1,stableObservations=0)
                            check(event['dma'],key,card=name,registryID=rid,engine=2,stage='transfer',
                                  error='transfer',faultOffset='0x00026810',faultValue='0x00000028',
                                  driverStatus='0x00000000',verified=False,pciRestored=True,prepared=3,completed=3,
                                  addressModeRestored=True,buffersIntact=True,buffersRetained=False,
                                  busMasterEnabled=True,busMasterDisabled=True,busMasterWindowUS=30271,
                                  engineStarted=True,engineStopped=True,linkFetched=True,linkCleared=True,
                                  dmaTransferVerified=False,beforeStopMask=65535,afterStopMask=65535,
                                  transferredBytes=0,registerReads=5697,registerWrites=74,elapsedUS=31602,
                                  fetchPolls=1,stopPolls=1,evidence=562,streamStates=['0x00040402']*2)
                        else:
                            check_events(event,key,name,rid)
                        require(last[name]=={k:v for k,v in r.items() if not k.startswith('Events')},
                                key+' unexpected change in event phase')
                        record_events[name]=event
                    if version in (32,47) and name in record_events:
                        check(r,key,EventsBaseline=2,EventsReady=0,EventsFailure=29,EventsFlags=12935,EventsDMA=3839,
                              EventsStopped=65535,EventsRestored=1,EventsPrepared=3,EventsCompleted=3,EventsReads=202,
                              EventsWrites=74,EventsBytes=72 if version==32 else 0,EventsChanged=0,EventsRoute=1,EventsTags=0,EventsEvidence=562)
                    elif version==29 and name in record_events:
                        check(r,key,EventsReady=0,EventsFailure=29,EventsDMA=0xeff,EventsFlags=12935,
                              EventsTags=0,EventsRestored=1,EventsPrepared=3,EventsCompleted=3,
                              EventsStopped=65535,EventsReads=5697,EventsWrites=74,EventsBytes=0,
                              EventsChanged=0,EventsRoute=1,EventsEvidence=562)
                    elif name in record_events:
                        e=record_events[name]
                        d=e['dma']
                        check(r,key,EventsReady=1,EventsFailure=0,EventsDMA=0xeff,EventsFlags=13959,EventsBaseline=2,
                              EventsTags=e['tagMask'],EventsRestored=1,EventsPrepared=3,EventsCompleted=3,
                              EventsStopped=65535,EventsReads=d['registerReads'],EventsWrites=d['registerWrites'],
                              EventsBytes=e['observedBytes'],EventsChanged=e['changedWords'],EventsRoute=1,
                              EventsEvidence=d['evidence'])
                    else:
                        require(not any(k.startswith('Events') for k in r),key+' unexpected events')
                if phase=='wave-'+name.lower():
                    event=read(name+'-wave')
                    if version in (27,56):
                        require(name=='A',key+' unexpected readout')
                        state='0x00000093' if version==56 else '0x00000013'
                        if version==56:
                            check(event,key,record=1,slotStartBytes=0,slotOffsetBytes=1920,normalADC=False,
                                  signed10Aligned=False,inputBufferBytes=65536)
                        check(event,key,card=name,registryID=rid,verified=False,transferVerified=False,
                              internalPatternVerified=False,calibrated=False,timebaseVerified=False,
                              channelMappingVerified=False,transferLimit=wave_size(version),descriptorBytes=65536 if version==56 else 4096,
                              flags=1153,changedWords64=0,observedBytes=0,rawWords16=[],distinctWords=0,
                              gate=['0xFFFFFFFF']*2,memoryState=[state,'0xFFFFFFFF'],
                              route=['0x00000000','0x00001000','0xFFFFFFFF','0x00000000'],
                              packet=[0,0,0],credits=[0,4294967295,4294967295,0,0],
                              streamState=['0x00040401','0xFFFFFFFF','0xFFFFFFFF','0x00040402'],
                              primePolls=1,resetPolls=1,seekPolls=1,transferPolls=0)
                        check(event['dma'],key,card=name,registryID=rid,engine=1,stage='configure',
                              error='prerequisite',faultOffset='0x00021030',faultValue=state,
                              driverStatus='0x00000000',verified=False,pciRestored=True,prepared=3,completed=3,
                              buffersIntact=True,buffersRetained=False,busMasterRequested=False,
                              busMasterEnabled=False,busMasterWindowUS=0,engineStarted=False,linkFetched=False,
                              dmaTransferVerified=False,beforeStopMask=65535,afterStopMask=0,fetchPolls=0,
                              stopPolls=0,registerReads=94 if version==56 else 95,registerWrites=64,
                              elapsedUS=970 if version==56 else 1069,evidence=0)
                        raw=None
                    else:
                        require(not (root/f'v{version}-{name}-wave-cached.json').exists(),
                                key+' unexpected second query')
                        raw=check_wave(event,key,name,rid,seek_pair=version>=57,size=wave_size(version),seek=wave_seek(version,record_events[name]['segments'][0] if waited(version) else None),
                                       record=1 if version>=32 else None,stride=262144 if version>=33 else 16384,normal=adc_normal(version))
                        require(raw==(root/f'v{version}-{name}-wave.raw').read_bytes(),key+' raw waveform')
                    require(last[name]=={k:v for k,v in r.items() if not k.startswith('Wave')},
                            key+' unexpected change in wave phase')
                    waves[name]={k:v for k,v in event.items() if k!='rawWords16'}
                    if raw is not None:
                        waves[name]['sha256']=hashlib.sha256(raw).hexdigest()
                        waves[name]['payloadSource']='singleShotReport'
                if version in (27,56) and name in waves:
                    check(r,key,WaveFailure=28,WaveReady=0,WaveFlags=1153,WaveRestored=1,WaveDMA=192,
                          WavePrepared=3,WaveCompleted=3,WaveStopped=0,WaveReads=94 if version==56 else 95,WaveWrites=64,
                          WaveBytes=0,WaveChanged=0,WaveRoute=0,WaveEvidence=0)
                elif name in waves:
                    d=waves[name]['dma']
                    check(r,key,WaveFailure=0,WaveReady=1,WaveFlags=4095,WaveRestored=1,WaveDMA=0xeff,
                          WavePrepared=3,WaveCompleted=3,WaveStopped=65535,WaveReads=d['registerReads'],
                          WaveWrites=d['registerWrites'],WaveBytes=waves[name]['observedBytes'],
                          WaveChanged=waves[name]['changedWords64'],WaveRoute=1,
                          WaveEvidence=d['evidence'])
                else:
                    require(not any(k.startswith('Wave') for k in r),key+' unexpected waveform')
                if version>=32:
                    if phase=='wave2-'+name.lower():
                        require(name in waves,key+' missing first record')
                        require(not (root/f'v{version}-{name}-wave2-cached.json').exists(),key+' unexpected second query')
                        event=read(name+'-wave2')
                        if version==35:
                            require(name=='A' and hashlib.sha256((root/'v35-A-wave2.json').read_bytes()).hexdigest()==
                                    '99b1566b63a4a61c4efb751caf539451ff2bc2b0f344a3f0b78abbaa90e645bc',
                                    key+' v35 original seek failure')
                            check(event,key,card=name,registryID=rid,record=2,slotStartBytes=262144,
                                  verified=False,transferVerified=False,observedBytes=0,rawWords16=[],
                                  flags=1153,memoryState=['0x000000C7','0xFFFFFFFF'],seekPolls=1,transferPolls=0,
                                  route=['0x00000000','0x00001000','0xFFFFFFFF','0x00000000'],packet=[0,0,0])
                            check(event['dma'],key,card=name,registryID=rid,engine=1,stage='configure',
                                  error='prerequisite',faultOffset='0x00021030',faultValue='0x000000C7',
                                  driverStatus='0x00000000',verified=False,pciRestored=True,prepared=3,completed=3,
                                  buffersIntact=True,buffersRetained=False,busMasterRequested=False,
                                  engineStarted=False,beforeStopMask=65535,registerReads=94,registerWrites=64)
                        else:
                            raw=check_wave(event,key,name,rid,seek_pair=version>=57,size=wave_size(version),seek=wave_seek(version,record_events[name]['segments'][1] if waited(version) else None),record=2,stride=262144 if version>=33 else 16384,normal=adc_normal(version))
                            require(raw==(root/f'v{version}-{name}-wave2.raw').read_bytes(),key+' raw waveform 2')
                        require(last[name]=={k:v for k,v in r.items() if not k.startswith('SecondWave')},
                                key+' unrelated change in second waveform')
                        second[name]={k:v for k,v in event.items() if k!='rawWords16'}
                        if version!=35:
                            second[name].update(sha256=hashlib.sha256(raw).hexdigest(),payloadSource='singleShotReport')
                    if version==35 and name in second:
                        check(r,key,SecondWaveFailure=28,SecondWaveReady=0,SecondWaveFlags=1153,SecondWaveDMA=192,
                              SecondWaveRestored=1,SecondWavePrepared=3,SecondWaveCompleted=3,SecondWaveStopped=0,
                              SecondWaveReads=94,SecondWaveWrites=64,SecondWaveBytes=0,SecondWaveChanged=0,
                              SecondWaveRoute=0,SecondWaveEvidence=0)
                    elif name in second:
                        e=second[name]
                        d=e['dma']
                        check(r,key,SecondWaveFailure=0,SecondWaveReady=1,SecondWaveFlags=4095,
                              SecondWaveRestored=1,SecondWaveDMA=0xeff,SecondWavePrepared=3,
                              SecondWaveCompleted=3,SecondWaveStopped=65535,SecondWaveReads=d['registerReads'],
                              SecondWaveWrites=d['registerWrites'],SecondWaveBytes=e['observedBytes'],
                              SecondWaveChanged=e['changedWords64'],SecondWaveRoute=1,SecondWaveEvidence=d['evidence'])
                    else:
                        require(not any(k.startswith('SecondWave') for k in r),key+' unexpected second waveform')
            if version == 14:
                if phase == 'response-' + name.lower():
                    event = read(f'{name}-response')
                    require(event == read(f'{name}-response-cached'), f'{name} offset cache')
                    responses[name] = verify_response(event, name, rid)
                    require(last[name] == {k:v for k,v in r.items() if not k.startswith('Response')},
                            f'{key} unexpected change in response phase')
                if name in responses:
                    check(r, key, ResponseReady=1, ResponseFailure=0, ResponseRestored=1,
                          ResponseCenter=1, ResponseFrame=7, ResponseCount=7, ResponseWrites=56)
                else:
                    require(not any(k.startswith('Response') for k in r), f'{key} unexpected offset test')
            if version >= 13:
                if phase.startswith(f'normal-{name.lower()}-'):
                    index = len(previews[name]) + 1
                    key = f'{name}-normal-{index}'
                    frame = read(key)
                    require(frame == read(key + '-cached'), f'{key} cache mismatch')
                    previews[name].append(check_fifo(root, f'v{version}-{key}', frame, name, rid, False, index))
                    require({k:v for k,v in last[name].items() if not k.startswith('Preview')} ==
                            {k:v for k,v in r.items() if not k.startswith('Preview')}, f'{key} unexpected change')
                if previews[name]:
                    check(r, key, PreviewReady=1, PreviewCount=96, PreviewFailure=0, PreviewRestored=1,
                          PreviewSequence=len(previews[name]),
                          PreviewPulsed=int(previews[name][-1]['completionPulse']))
                else:
                    require(not any(k.startswith('Preview') for k in r), f'{key} unexpected preview')
            last[name] = r
    require(len({int(v, 16) for v in ids.values()}) == 2, 'duplicate endpoint')
    if version == 20:
        return dict(probeVersion=20, snapshots=2, acquisitionSupported=False,
                    cards={name: dict(port=i+2, registryID=ids[name], cold=True, pciRestored=True,
                                      recovery=read('A-recovery') if i==0 else dict(attempted=False))
                           for i, name in enumerate('AB')})
    for name, rid in ids.items():
        common = dict(card=name, registryID=rid, verified=True, acquisitionSupported=False,
                      pciRestored=True, signature=f'0x{OHIO:08X}', configStatus='0x00000020')
        event = read(f'{name}-attempt')
        check(event, name, **common, stage='complete', doneBeforeRestore=True,
              statusBeforeRestore='0x00000020', words=WORDS, drains=DRAINS,
              lastCommand='0x00000204', info14='0x00000000', info18='0x00000000')
        require(int(event['before'], 16) & 0xd1 == 1 and int(event['after'], 16) & 0xf1 == 0xf0,
                f'{name} handshake')
        require(type(event['elapsedUS']) is int and event['elapsedUS'] > 0, f'{name} time')
        for sequence, tag in enumerate(rechecks[name], 1):
            check(read(f'{name}-recheck-{tag}'), f'{name}.{tag}', **common,
                  done=True, sequence=sequence)
        events[name] = dict(port=2 if name == 'A' else 3, elapsedUS=event['elapsedUS'],
                            handshake=[event['before'], event['after']],
                            rechecks=len(rechecks[name]))
        if version >= 11:
            events[name].update(startup=check_startup(read, name, last[name], rid, False),
                                alignment=check_startup(read, name, last[name], rid, True))
        if version >= 12:
            item = read(name + '-align')['pattern']
            require(item == read(name + '-pattern'), f'{name} cache mismatch')
            check(last[name], name, PatternMatched=1, PatternFailure=0, PatternRestored=1, PatternCount=96)
            events[name]['pattern'] = check_fifo(root, f'v{version}-{name}-pattern', item, name, rid, True)
        if version == 21 and name=='A':
            events[name]['recovery']=read('A-recovery')
        if version >= 15:
            events[name]['mapping'] = mappings[name]
        if version >= 16:
            events[name]['link'] = links[name] if name in links else {'attempted': False}
        if version >= 18:
            events[name]['stamp'] = stamps.get(name, {'attempted': False})
        if blocks:
            field='streamFailure' if version in (66,68) and name=='B' else 'streamBlocks'
            events[name][field]=active.get(name,{'attempted':False})
        if 51<=version<=55:
            events[name]['activeWindow']=active.get(name,{'attempted':False})
        if 54<=version<=55:
            events[name]['repeatWindow']=repeated.get(name,{'attempted':False})
        if version >= 25:
            events[name]['record']=records.get(name, {'attempted': False})
            events[name]['wave']=waves.get(name, {'attempted': False})
            if version>=32:
                events[name]['secondWave']=second.get(name,{'attempted':False})
        if version>=29:
            events[name]['recordEvents']=record_events.get(name, {'attempted': False})
            if version==43 and name=='A':
                events[name]['stoppedBeforeReadout']=dict(reason='tdcUpperDelta',observed=[3,4],allowed=[2,3])
            if version==47 and name=='A':
                events[name]['stoppedBeforeReadout']=dict(reason='stateTimeout',state=2,polls=128,referencePulses=0)
            if version==48 and name=='A':
                events[name]['stoppedBeforeReadout']=dict(reason='routerWithoutTDC',wordCount=8)
            if version>=40 and version not in (47,48) and name in record_events:
                events[name]['tickEstimate']=estimate_tick(stamps[name],record_events[name])
        if version == 14:
            events[name]['response'] = responses[name]
        if version >= 13:
            require(len(previews[name]) == normal_frames, f'{name} missing normal-mode record')
            events[name]['normal'] = previews[name]
        if version == 12:
            if name == 'A':
                attempt = read('A-normal')
                check(attempt, name, card=name, registryID=rid, source='normal', verified=False,
                      error='noEdge', released=False, comparatorRestored=True, pciRestored=True,
                      codes=[], rawWords=[], wordsRead=0, writes=5)
                check(last[name], name, PreviewCount=0, PreviewReady=0, PreviewRestored=0, PreviewFailure=10)
                check(attempt['registers'], name, before='0x60202004', armed='0x60202005',
                      done='0x60202005', final='0x60202006', previous='0x00000000', lastValue='0x00000000')
                events[name]['normal'] = {key: attempt[key] for key in (
                    'verified','wordsRead','error','released','comparatorRestored','pciRestored','registers')}
            else:
                require('PreviewCount' not in last[name], 'unexpected B preview')
                events[name]['normal'] = {'attempted': False}
        if version >= 9:
            report = read(f'{name}-inventory')
            check(report, name, card=name, registryID=rid, verified=True, acquisitionSupported=False,
                  spiRestored=True, pciRestored=True, directoryNodes=4, bytesRead=148, checksum='0x625F',
                  currentHWVersion=1, oldestCompatibleHWVersion=1, bank0MiB=1024, bank1MiB=1024)
            check(report['fields'], name, **{'0x100': 257, '0x101': 1, '0x105': 0x1212,
                                             '0x106': 1024, '0x107': 1024})
            for address, expected in {0xc0: 0x508c, 0xe0: 0, 0x100: 0x20091, 0x584: 0x80100808,
                                      0x58c: 0x30006, 0x448: 32, 0x20000: OHIO, 0x20010: 0x728,
                                      0x20100: 0x10805, 0x20e08: 0x800004c0, 0x20e14: 13}.items():
                require(int(report['registers'][hex(address)], 16) == expected, f'{name} register {address:#x}')
            require(p['inventory_ok'] and s['inventoryOK'] and
                    p['inventory_by_card'][name] == s['inventoryByCard'][name], f'{name} inventory')
            check(s['inventoryByCard'][name], name, crc16=0x625f, adcClockFlag=True,
                  versionRangesOverlap=True, declaredBytes=2147483648, bankMiB=[1024, 1024])
            budget = read('preflight')['boards'][name]
            check(budget, name, declaredOnboardBytes=2147483648, adcClockFlag=version < 10,
                  withinDeclaredCapacity=True)
            events[name].update(capabilityBytes=148, crc16=report['checksum'], hardwareVersion=1,
                                bankMiB=[1024, 1024], adcStatus=report['registers']['0x20100'])
    gaps = dict(missingSnapshotPairs=missing) if missing else {}
    return dict(probeVersion=version, snapshots=len(phases) - len(missing), **gaps,
                perCard=dict(words=WORDS, drains=DRAINS,
                statusBeforeRestore='0x00000020', signature='Ohio', pciRestored=True),
                cards=events, acquisitionSupported=False)


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('root', type=Path, nargs='?', default=Path('build'))
    cli.add_argument('--version', type=int, choices=(7, 9, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95, 96, 97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 127, 128, 129, 130, 131, 132, 133, 134, 135, 136, 137, 138, 139, 140, 141, 142, 143, 144, 145, 146, 147, 148, 149, 150, 151, 152, 153, 154, 155, 156, 157, 158, 159, 160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 170, 171, 172, 173, 174, 175, 176, 177, 178, 179, 180, 181, 182, 183, 184, 185, 186, 187, 188, 189, 190, 191, 192, 193, 194, 195, 196, 197, 198, 199, 200, 201, 202, 203, 204, 205, 206, 207, 208, 209, 210, 211, 212, 213, 214, 215, 216, 217, 218, 219, 220, 221, 222, 223, 224, 225, 226, 227, 228, 229, 230, 231, 232, 233, 234, 235, 236, 237, 238, 239, 240, 241, 242, 243, 244, 245, 246, 247, 248, 249, 250, 251, 252, 253, 254, 255, 256, 257, 258, 259, 260, 261, 262, 263, 264, 265, 266, 267, 268, 269, 270, 271, 272, 273, 274, 275, 276, 277, 278, 279, 280, 281, 282, 283, 284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309), default=9)
    cli.add_argument('--allow-v13-gap', action='store_true',
                     help='Report missing v13 normal-a-1 pair, still verify every saved FIFO word')
    try:
        options = cli.parse_args()
        print(json.dumps(verify(options.root, options.version, allow_v13_gap=options.allow_v13_gap), indent=2))
    except (OSError, ValueError, KeyError, TypeError, IndexError) as exc:
        sys.exit(f'Session verification failed: {exc}')
