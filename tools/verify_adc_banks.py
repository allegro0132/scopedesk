"""Read-only comparison of the two Topaz ADC banks in verified 5160 reports.

This is a calibration-table diagnostic. It neither changes the converter
mode nor authorizes voltage scaling for a recording.
"""
import argparse
from hashlib import sha256
import json
from math import isfinite
from pathlib import Path
import struct

if __package__:
    from .calibration_map import trim_cell, control_keys, LOGICAL_BYTES
    from .verify_calibration import fields, validate, require
else:
    from calibration_map import trim_cell, control_keys, LOGICAL_BYTES
    from verify_calibration import fields, validate, require


def adjustments(data, mode):
    require(type(data) is bytes and len(data)==LOGICAL_BYTES,'wrong numeric image')
    rows=[]
    for adc in range(4):
        words=[struct.unpack_from('<I',data,trim_cell(mode,f,adc))[0] for f in (90,91,92)]
        require(all(0<=w<=1023 for w in words),'out of range ADC adjustment')
        rows.append(words)
    return rows


def compare(data):
    trims={mode:adjustments(data,mode) for mode in (0,4)}
    values=fields(data)
    slopes={(args[0xb0],int(args[0x40]),round(args[0x58]*1000)):
            struct.unpack_from('<f',data,offset)[0]
            for field,offset,kind,args in control_keys() if field==114 and kind==7}
    active=[]
    for ch in range(2):
        different=[0,0,0]
        rows=0
        max_delta=0
        for key in values:
            if key.field!=11 or key.mode!=0 or key.channel!=ch or key.range_mv==631:
                continue
            # The slope lookup uses the first core, independently of
            # the ADC mode. The three vertical fields do depend on mode.
            slope=slopes[2*ch,key.ohm,key.range_mv]
            require(isfinite(slope) and slope>0,'invalid offset slope')
            def selected(mode):
                mid,span,base=(values[key._replace(field=f,mode=mode)] for f in (11,12,13))
                require(0<=mid<=65535 and isfinite(base) and isfinite(span) and span>0,
                        'invalid vertical coefficient')
                unrounded=mid+base*slope
                require(0<=unrounded<65535.5,'offset center outside DAC')
                return int(unrounded+0.5),span,base
            single,dual=selected(0),selected(4)
            max_delta=max(max_delta,abs(single[0]-dual[0]))
            for i in range(3):
                different[i]+=int(single[i]!=dual[i])
            rows+=1
        require(rows==72,'missing input rows')
        active.append(dict(input=ch,primaryADC=2*ch,frontRows=rows,
                           changedCenter=different[0],changedSpan=different[1],
                           changedBaseline=different[2],maxCenterDACDelta=max_delta))
    return dict(adjustments=[dict(mode=mode,words=12,midpointWords=sum(x==512 for row in trims[mode] for x in row),
                                  enabledADCs=[0,2] if mode==0 else [0,1,2,3]) for mode in (0,4)],
                inputs=active,adjustmentWordsChanged=sum(x!=y for a,b in zip(trims[0],trims[4])
                                                         for x,y in zip(a,b)))


def inspect(path,version):
    require(type(version) is int and version>=90,'invalid calibration version')
    versioned={}
    seen=set()
    for name in 'AB':
        raw=json.loads((path/f'v{version}-{name}-calibration.json').read_bytes())
        identity=raw['registryID']
        require(type(identity) is str and 0<int(identity,16)<1<<64 and hex(int(identity,16))==identity
                and identity not in seen,'invalid or duplicated input')
        seen.add(identity)
        data=validate(raw,name,identity,version)
        versioned[name]=dict(sha256=sha256(data).hexdigest(),**compare(data))
    return dict(probeVersion=version,cards=versioned,hardwareModeChanged=False,
                voltageScaleVerified=False)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory',type=Path)
    parser.add_argument('--version',type=int,required=True)
    args=parser.parse_args()
    try:
        print(json.dumps(inspect(args.directory,args.version),sort_keys=True,indent=2,allow_nan=False))
    except (OSError,ValueError,TypeError,KeyError,OverflowError,struct.error) as exc:
        raise SystemExit('Invalid ADC calibration evidence: '+str(exc)) from None
