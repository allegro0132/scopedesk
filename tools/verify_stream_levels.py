"""Recompute per-column table estimates from a sealed stream and its saved plan."""
import argparse
import os
from hashlib import sha256
from pathlib import Path
import json
import math
import struct
import sys

if __package__:
    from .verify_levels import conversion, same
    from .verify_stream_codes import measurement, duo_measurement
    from .verify_calibration import validate, require
    from .verify_manual import centers, offset_steps
    from .verify_analog import unpack_sweep, validate_report
    from .verify_trim import verify as adc_readback
    from .verify_duo import encoded, regular
    from .verify_ring import inspect, inspect_no_start, front_fields, pairs, wait_selector, check_clock_state, bulk_clock, BULK_SIZE, LARGE_SIZE, EIGHT_SIZE
    from .verify_sense import settings
else:
    from verify_levels import conversion, same
    from verify_stream_codes import measurement, duo_measurement
    from verify_calibration import validate, require
    from verify_manual import centers, offset_steps
    from verify_analog import unpack_sweep, validate_report
    from verify_trim import verify as adc_readback
    from verify_duo import encoded, regular
    from verify_ring import inspect, inspect_no_start, front_fields, pairs, wait_selector, check_clock_state, bulk_clock, BULK_SIZE, LARGE_SIZE, EIGHT_SIZE
    from verify_sense import settings


def checked_plan(folder, identity, receipt, paired, report=None, *, return_plan=False):
    card=identity['card']
    version=identity['probeVersion']
    rid=identity['registryID']
    require(card in ('A','B') and version>=118 and type(receipt) is dict,'missing front-end receipt')
    path=folder/(card+'-front.json')
    regular(path,262144)
    raw=path.read_bytes()
    plan=json.loads(raw)
    canonical=encoded(plan)
    if not paired:
        canonical=canonical.replace(b'/',b'\\/')
    require(set(plan)=={'binding','front','trim','table'} and canonical==raw and
            type(plan['binding']) is int and plan['binding']==receipt['binding'],'wrong plan or binding')
    data=validate(plan['table'],card,rid,version)
    table=sha256(data).hexdigest()
    require(table==receipt['tableSHA256'],'stream table identity')
    adc_readback(plan['trim'],data,card,rid,version)
    check=plan['front']
    require(set(check)=={'card','meta','passed','payload','registryID','sha256','tableSHA256','test'},
            'unexpected front report shape')
    front,props=validate_report(check,'front-'+card.lower(),data,rid,version)
    fields=receipt['fields']
    key=fields['RingFrontKey']
    term,mask=divmod(key>>24,4)
    require(not term or 0<term<=3 and version>=141,'stream load selector')
    inputs=unpack_sweep(key&65535,version)
    mv,band=inputs[0]
    mixed=inputs[0]!=inputs[1]
    require(not mixed or version>=150,'unsupported mixed stream')
    require(front['fifoMasks']==[3,12] and (props.get('AnalogSweep')==key&65535 if mixed else
            props.get('AnalogRangeMV')==mv and props.get('AnalogBandwidthMHz')==band),
            'incorrect lane response, range or filter')
    offsets,caps,commands,delay=centers(data,mv,band,offset_steps(key,version),mask=mask,term=term,other=inputs[1])
    start=None
    if 'RingFrontGate' in fields:
        require(paired and report is not None and report.get('front')==receipt,'missing paired comparator record')
        proof=front_fields(report,pairs(report['summary'])[13][1],table=data)['sharedEdge']
        if card=='A':
            stepped=fields['RingFrontGate']&~255==0x5160bc00
            commands+=21 if stepped else 9
            delay+=122000 if stepped else 2000
            start=start_levels(report,proof,data,inputs,sha256(raw).hexdigest())
    if any(k.startswith(('RingFrontStep','RingFrontEdge')) for k in fields):
        require(not paired and report is not None and report.get('front')==receipt,'missing start trace')
        verified=front_fields(report,pairs(report['summary'])[13][1],table=data)['start']
        passive=verified['source']=='analogInputEdge'
        commands+=9 if passive else 21
        delay+=2000 if passive else 122000
        if passive and version>=211:
            start=start_levels(report,verified,data,inputs,sha256(raw).hexdigest())
    require([fields['RingFrontOffset'+i] for i in '01']==offsets and
            [fields['RingFrontCap'+i] for i in '01']==caps and fields['RingFrontWaitUS']==delay and
            fields['RingFrontCommands']==commands,'settings do not match the table')
    path={'coupling':['AC' if mask&(1<<i) else 'DC' for i in (0,1)]} if mask else {}
    if term:
        path['impedanceOhms']=[50 if term&(1<<i) else 1000000 for i in (0,1)]
    if mixed:
        path.update(rangesMV=[x for x,_ in inputs],bandsMHz=[x for _,x in inputs])
    if term or mixed:
        path['bandwidthMHz']=[500 if term&(1<<i) and f==300 else f for i,(_,f) in enumerate(inputs)]
    if return_plan:
        return plan
    return data,sha256(raw).hexdigest(),inputs,offsets,path,start


def start_levels(report,edge,data,inputs,digest):
    """Settings only. A zero-cursor receipt never provides waveform samples."""
    front=report['front']
    version=report['probeVersion']
    field=front['fields']['RingFrontKey']
    width=0
    if 4096<=edge.get('comparatorKey',0)<8192:
        if __package__:
            from .verify_sense import relative_selector
        else:
            from verify_sense import relative_selector
        key,ch,rising,uv,percent=relative_selector(edge['comparatorKey'],inputs,single=False,held=field>>16)
        config,volts,_,_=settings(data,inputs[0][0],key,inputs[0][1],version=version,
                                  other=inputs[1] if inputs[0]!=inputs[1] else None,receive=True)
        low,high=(v*1000 for v in volts)
        require([config['lowDAC'],config['highDAC']]==edge['levels'],'wrong fractional thresholds')
    elif 'comparatorKey' in edge:
        if __package__:
            from .verify_analog import coefficients, full_width_mv
        else:
            from verify_analog import coefficients, full_width_mv
        ch,rising,uv,percent=edge['channel'],edge['rising'],1000*edge['levelMV'],0
        span,band=inputs[ch]
        width=full_width_mv(version,span)
        config=coefficients(data,ch,rising,step_scale=True,level_mv=edge['levelMV'],version=version,
                            range_mv=span,band=band,width_mv=width)
        low,high=config['lowMV'],config['highMV']
        require([config['lowDAC'],config['highDAC']]==edge['levels'],'wrong shared thresholds')
    else:
        key,ch,rising,uv,percent=wait_selector(edge['tag'],field,inputs,version)
        config,volts,_,_=settings(data,inputs[0][0],key,inputs[0][1],version=version,
                                  other=inputs[1] if inputs[0]!=inputs[1] else None,receive=True)
        low,high=(v*1000 for v in volts)
        require([config['lowDAC'],config['highDAC']]==edge['thresholdDAC'] and
                config['offsetDAC']==edge['centerDAC'],'comparator disagrees with settings')
    require(math.isfinite(low) and math.isfinite(high) and low<high,'invalid comparator spacing')
    c=dict(input=ch,rising=rising,requestedMV=uv/1000.,lowMV=low,highMV=high,
           lowDAC=config['lowDAC'],highDAC=config['highDAC'])
    if 'comparatorKey' in edge and width:
        c['requestedHysteresisMV']=float(width)
    elif percent:
        c['requestedHysteresisMV']=inputs[ch][0]*percent/100.
    result=dict(card=report['card'],registryID=report['registryID'],version=version,
                seconds=report['seconds'],tag=edge['tag'],levelUV=uv,origin=report['origin'],
                planSHA256=digest,tableSHA256=front['tableSHA256'],binding=front['binding'],
                expired=edge['expired'],comparator=c,activeMV=high if rising else low,
                rearmMV=low if rising else high,spacingMV=high-low,voltageVerified=False,
                physicalChannelsVerified=False,timebaseVerified=False,unit='mV-est')
    if not edge['expired']:
        result['frameSHA256']=report['sha256']
    return result


def read_start(path,fixture=False):
    path=Path(path)
    if path.name=='AB-no-start.json':
        if __package__:
            from .verify_duo import no_start
        else:
            from verify_duo import no_start
        a,b=no_start(path,fixture=fixture)['noStart']['cards']
        *_,start=checked_plan(path.parent,a,a['front'],True,a)
        *_,listener=checked_plan(path.parent,b,b['front'],True,b)
        require(start and start['expired'] and listener is None,'incorrect expired source or listener')
        return start
    if path.name=='AB.pxduo':
        a,b=evidence(path,fixture)
        require('start' in a and 'start' not in b and not a['start']['expired'],'missing paired edge start')
        return a['start']
    quiet=path.name.endswith('-no-start.json')
    card=path.name[:1]
    require(card in ('A','B') and path.name==card+('-no-start.json' if quiet else '.pxstream'),
            'expected card-specific edge recording or no-start report')
    other=path.with_name(card+('.pxstream' if quiet else '-no-start.json'))
    require(not os.path.lexists(other),'ambiguous edge outcome')
    r,_,_=(inspect_no_start if quiet else inspect)(path,fixture=fixture)
    require(r['card']==card and r['probeVersion']>=211,'wrong card or legacy edge attempt')
    *_,start=checked_plan(path.parent,r,r.get('front'),False,r)
    require(start is not None and start['expired']==quiet,'not a passive input wait')
    return start


def verified_front(folder, codes, receipt, paired, *, clock_pair=False, report=None):
    data,digest,inputs,offsets,path,start=checked_plan(folder,codes,receipt,paired,report)
    card,rid,version=codes['card'],codes['registryID'],codes['probeVersion']
    key=receipt['fields']['RingFrontKey']
    term,mask=divmod(key>>24,4)
    mv,band=inputs[0]
    table=receipt['tableSHA256']
    gated=any(k.startswith(('RingFrontStep','RingFrontEdge')) for k in receipt['fields'])
    if start is not None:
        path['start']=start
    # Validate the complete plan even when the ADC columns cannot be
    # assigned to inputs. Keep provenance for offline raw-code packages.
    internal_pair=receipt['fields'].get('RingFrontGate',0)&~255 in (0x5160bc00,0x5160bd00)
    if (internal_pair or (codes['divisor'] not in (750,1250,6250) and not clock_pair) or
            (gated and (not start or start['expired'] or start['seconds']!=20 or codes['divisor']!=6250))):
        return dict(**path,card=card,registryID=rid,version=version,origin=codes['origin'],rangeMV=mv,bandMHz=band,
                    binding=receipt['binding'],planSHA256=digest,tableSHA256=table,
                    groups=codes['groups'],frameSHA256=codes['frameSHA256'],divisor=codes['divisor'],
                    streamInputLayout='unknown')
    factors=conversion(data,offsets,inputs,mask,term)
    # [0,1,0,1] is valid at 750, 1250 and 6250 or a verified paired-clock profile.
    # Keep the original four words in order. Only the scale index changes.
    for i,cols in enumerate(([0,2],[1,3])):
        factors[i]['columns']=cols
    rows=[]
    for j,row in enumerate(codes['lanes']):
        a=factors[j%2]
        n=codes['groups']
        mean=a['zeroMV']+row['sum']*a['mvPerCode']/n
        ac=a['mvPerCode']*math.sqrt(row['sumOfSquares']*n-row['sum']**2)/n
        high,low=row['maxCode'],row['minCode']
        rows.append(dict(column=j,input=j%2,minCode=low,maxCode=high,
                         atMinRail=row['atMinRail'],atMaxRail=row['atMaxRail'],
                         meanMV=mean,acRMSMV=ac,rmsMV=math.hypot(mean,ac),
                         peakToPeakMV=(high-low)*a['mvPerCode']))
    keep=('card','registryID','origin','round','frameSHA256','groups','divisor','stoppedEarly')
    return dict({k:codes[k] for k in keep},**path,version=version,binding=receipt['binding'],tableSHA256=table,
                planSHA256=digest,rangeMV=mv,bandMHz=band,scales=factors,lanes=rows,
                timebaseVerified=False,physicalChannelsVerified=False,voltageVerified=False,unit='mV-est')


def evidence(path,fixture=False):
    path=Path(path)
    if path.suffix.lower()=='.pxduo':
        verified=duo_measurement(path,fixture)
        fronts=verified['index'].get('fronts')
        require(type(fronts) is list and len(fronts)==2,'two front-end receipts required')
        reports=[None,None]
        if verified['index']['format']=='SD200U03':
            reports=[inspect(path.parent/(name+'.pxstream'),fixture=fixture,paired=True)[0] for name in 'AB']
            require([r['sha256'] for r in reports]==verified['index']['frameSHA256'],'changed paired recording')
        return [verified_front(path.parent,c,receipt,True,report=r)
                for c,receipt,r in zip(verified['cards'],fronts,reports)]
    require(path.suffix.lower()=='.pxstream' and path.is_file() and not path.is_symlink(),'expected stream file')
    codes,raw,state,_=measurement(path,fixture)
    # inspect() already verified the command trace and cleanup. Require
    # the exact duration, source, ordinal, divisor and ratio again here.
    clock_pair=raw['seconds'] in (5,6,9,15)
    if clock_pair:
        check_clock_state(state,raw['seconds'],codes['round'])
        require(raw['probeVersion']>=(191 if raw['seconds']==5 else 198) and
                codes['divisor']==state['StreamDivisor'] and 'pairedArm' not in raw and
                'sharedStart' not in raw, 'invalid two-input clock profile')
    elif (raw['probeVersion']>=228 and state.get('RingSource')==4 and
          'sharedStart' not in raw and 'pairedArm' not in raw and
          not any(state.get(k) is not None for k in ('RingFrontEdgeTag','RingFrontStepTag','RingFrontGate'))):
        # Normal single-card streams support independent calibrated
        # channels only with their exact rate and clock receipt.
        selected={1:500,2:500,12:500,8:2500,60:2500,16:5000,120:5000,40:12500,300:12500}
        if state.get('RingWindowBytes') in (BULK_SIZE,LARGE_SIZE, EIGHT_SIZE):
            _,div,views,_=bulk_clock(raw,state)
            require(codes["divisor"]==div and codes["groups"]==views*3840,"bulk clock or retained samples")
            clock_pair=True
        elif raw['seconds'] in selected:
            div=selected[raw['seconds']]
            require(codes['divisor']==state['StreamDivisor']==div and state.get('StreamClockSteps')==31 and
                    state.get('StreamClockRatio')==(0x02000000|div),'invalid single-stream clock receipt')
            clock_pair=True
    return [verified_front(path.parent,codes,raw.get('front'),False,clock_pair=clock_pair,report=raw)]


def read(path,fixture=False):
    records=evidence(path,fixture)
    require(all('scales' in r for r in records),
            'unconfirmed input layout. requires a verified input mapping and a matching clock trace')
    return records


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('file',type=Path)
    ap.add_argument('--report',type=Path,help='compare against the stream-levels host JSON')
    ap.add_argument('--fixture',action='store_true',help='expect a synthetic recording')
    ap.add_argument('--start',action='store_true',help='recompute the passive comparator pair, including a quiet expiry')
    args=ap.parse_args()
    result=(read_start if args.start else read)(args.file,args.fixture)
    if args.report:
        regular(args.report,262144)
        require(same(json.loads(args.report.read_bytes()),result),'table estimate mismatch')
    print(json.dumps(result,sort_keys=True,indent=2,allow_nan=False))


if __name__=='__main__':
    try:
        main()
    except (KeyError,TypeError,ValueError,OSError,OverflowError,IndexError,ArithmeticError,struct.error) as exc:
        sys.exit('Invalid stream estimate: '+str(exc))
