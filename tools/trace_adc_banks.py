"""Cross-check the two NI 26.8 converter modes against the same emulated CPUs.

The expert and runtime execute on a private memory bus. No driver endpoint
is opened. The ADC words and the front-end levels are synthetic sentinels.
"""
from pathlib import Path
import sys
from trace_adc_trim import Trim, Table, Expert, TOPAZ, RANGES_MV, cell, serializer
from trace_offset_builder import Offset


def verify(directory):
    lib=Path(directory)/'files/usr/lib/x86_64-linux-gnu'
    expert=(lib/'libnihsdeu.so.26.8.0').read_bytes()
    runtime=(lib/'libnihsdru.so.26.8.0').read_bytes()
    entries=Expert(expert).make(TOPAZ, True)
    seen=set()
    for mode in (0,4):
        resolver=Table(runtime)
        resolver.generate(entries)
        resolver.verify(mode)
        assert seen.isdisjoint(resolver.previous)
        seen.update(resolver.previous)
        assert set(resolver.previous)=={cell(f,a,mode) for a in range(4) for f in (90,91,92)}
        scheduler=Trim(expert,mode)
        scheduler.configure()
        offsets=Offset(expert,mode)
        n=t=0
        for i,mv in enumerate(RANGES_MV):
            spans=(mv/1000,RANGES_MV[-1-i]/1000)
            for adc in range(4):
                for override in range(16):
                    scheduler.evaluate(adc,spans,override)
                    n+=1
            if mv==631:
                continue
            for ch in (0,1):
                for z in (50.,1e6):
                    if z==50. and mv>5000:
                        continue
                    for mhz in (20,175,500 if z==50. else 300):
                        for v in ((0,) if z==50. and mv==5000 else (-1,0,1)):
                            # A fixed 48,000 codes/V would overflow at 50 Vpp.
                            # Keep both signed test points inside a 16-bit DAC.
                            values={114:48000./max(mv/1000,1.),11:32400+41*ch,13:0.00048828125}
                            offsets.evaluate(ch,mv/1000,v*mv/32000,z,mhz*1e6,values=values)
                            t+=1
        assert (n,t)==(704,294)
        # One serializer transaction per core, in the order constructed
        # by the expert. No calibration values from an instrument are used.
        serializer([scheduler.evaluate(a,(1.,1.),0) for a in range(4)])
        print(f'mode {mode}: {n} ADC settings and overrides, {t} offset and range checks')
    assert len(seen)==24
    print('24 distinct adjustment locations, 264 key lookups, two Tomic paths')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 tools/trace_adc_banks.py NI_LINUX_DIRECTORY')
    verify(sys.argv[1])
