"""Compare the native receiver against the NI controller, on virtual buses.

NI supplies the acquisition setup subset, all arm writes, selection and
counter commands. DriverKit's bounded transfer policy, polling and final
restoration are checked separately. The fake bus uses a fixed 3 us clock
increment and fixed IOVAs. No live clients or addresses are accepted.
"""
import json
from pathlib import Path
import sys


def regs(addr, *values):
    return [('W',addr,v) for v in values]


def unpack(words):
    return [('W',int(a,16),int(v,16)) for a,v in words]


def expected(oracle, source, edges):
    setup=unpack(oracle['sharedController']['configuration'])
    arm=unpack(oracle['sharedController']['arm'])
    assert len(setup)==23 and setup[-1]==('W',0x20b1c,15) and len(arm)==18
    assert ('W',0x201d0,257) in setup and oracle['advanceTicks']==257
    route,=[row for row in oracle['cases'] if row['path']==[source,69,40]]
    start,stop=unpack(route['commands'])
    pulse=regs(0x20184,40,8)
    latch=regs(0x21098,1)
    normal=regs(0x20e5c,0x810184)+regs(0x20e54,0x2021710)
    close=regs(0x26800,0,512,4,0,2)

    out=[('C',4,2)]
    for offset in range(0x2000,0x3000,0x100):
        out+=regs(offset+0x54,1)+regs(offset+0x58,2)+regs(offset+0x54,2)
    out+=regs(0x26904,0x2000)+normal
    # DriverKit splits k7650 around route selection. The idle mux value
    # from k7651 is submitted after the two-slot memory setup.
    out+=setup[:-1]+arm[:12]+setup[-1:]+unpack(route['selection'])
    out+=regs(0x26818,16)+regs(0x26800,1,512,4,0,256)
    out+=arm[12:16]+latch+arm[16:]
    out+=pulse*4+(pulse+latch)*3+[start]
    # Simulated incoming events and time are deterministic in ClockBus.
    if edges==2:
        out+=pulse*19+regs(0x20184,40)+[stop]+latch*2
        # Counter off, then one timestamp grant. Never start a waveform.
        out+=regs(0xa4,0x19994010,0x1999c010)+[('Q',0x2248,0x34228000)]
        out+=regs(0x2250,32)+regs(0xa4,0x9999c010)+[('C',4,6)]
        out+=regs(0x2258,5)+regs(0x26810,88)+close+regs(0x2258,2)
        out+=[('C',4,2)]+regs(0xa4,0x1999c010)+[('Q',0x2248,0)]
        out+=regs(0x2250,0)+regs(0xa4,0x19990010)
    else:
        out+=pulse*64+[stop]+latch+close
    out+=regs(0x20184,36,4)+latch
    out+=unpack(route['tableRelease'])+unpack(route['explicitReset'])
    out+=regs(0x20a58,0x4000)+regs(0x20e0c,0x20002e)+normal
    out+=regs(0x2024c,2)+regs(0x20184,0)+regs(0x20b1c,0)
    out+=regs(0x26904,0)+regs(0x26818,0)+[('C',4,0)]
    return out


def verify(path, reference):
    oracle=json.loads(Path(reference).read_bytes())
    assert oracle['virtual'] and not oracle['measuredEvents'] and oracle['pinWrites']==0
    cases={}
    for line in Path(path).read_text().splitlines():
        op,a,v=line.split()
        a,v=int(a),int(v)
        if op=='T':
            assert (a,v) not in cases
            cases[a,v]=rows=[]
        else:
            assert cases and op in ('C','W','Q')
            rows.append((op,a,v))
    assert set(cases)=={(src,n) for src in (36,51) for n in (0,1,2)}
    for key,actual in cases.items():
        target=expected(oracle,*key)
        assert len(actual)==len(target),(key,len(actual),len(target))
        for index,(a,b) in enumerate(zip(actual,target)):
            assert a==b,(key,index,a,b)
            if a[0]!='C':
                assert not (0x20a10<=a[1]<0x20a38) and a[1] not in (0x20a60,0x24800)
    for edges in range(3):
        a=cases[36,edges]
        b=cases[51,edges]
        assert [(p,q) for p,q in zip(a,b) if p!=q]==[(('W',0x20a58,0x10130),('W',0x20a58,0x10133))]
    print("Virtual receivers: 23 common setup and 18 arm writes,",sum(map(len,cases.values())),
          "native writes, 6 traces, no pin writes, credits only after both events")


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=3:
        sys.exit("usage: python3 tests/verify_tick_paths.py TICK_TRACE NI_REFERENCE")
    verify(*sys.argv[1:])
