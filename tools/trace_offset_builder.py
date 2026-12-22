"""Verify per-channel Tomic ADC selection and DC offset conversion.

Uses the real tTomicAttributes channel map and tTopazAiOffsetSettingsBuilder.
The two enabled inputs use paired cores (mode 4) or single cores (mode 0).
All attribute dependencies and calibration values are synthetic.
"""
from trace_edge_levels import Builder,fp,regid
from pathlib import Path
import sys
import struct


class Offset(Builder):
    def __init__(self,blob,bank_mode=4):
        super().__init__(blob)
        assert type(bank_mode) is int and bank_mode in (0,4)
        self.bank_mode=bank_mode
        for a in (0x37f440,0x37f450,0x37f2c0):
            self.hook(a,self.allocated)
        self.hook(0x14f260,self.copy)
        self.table=self.allocate(0x40)
        assert self.get(0x4a15c0+0x78)==0x339ec0
        self.call(0x339ec0,self.obj,3,self.table,self.status)
        t=self.table
        start,end=self.get(t+8),self.get(t+16)
        assert end-start==8*56 and self.get(t+0x28,4)==1
        items=[]
        for p in range(start,end,56):
            if self.get(p+8,4)==4:
                items.append((self.get(p,4),self.get(p+48,4)))
        assert items==[(0,0),(1,2)]
        self.dual=self.allocate(0x40)
        first=start+(56 if bank_mode==4 else 0)
        assert self.get(first+8,4)==bank_mode and self.get(first+4,4)==(2 if bank_mode==4 else 1)
        self.put(self.dual+8,first)
        self.put(self.dual+16,first+56)
        self.put(self.dual+32,first+56)
        self.put(self.dual+40,1,4)
        self.call(0x36b8a0,self.dual,self.status)
        assert self.u.reg_read(regid("rax"))==bank_mode
        self.put(self.obj,self.access)
        self.getters[self.obj]=0
        self.put(self.obj+0xd0,1,4)

    def proxy(self,u,addr,*args):
        caller=self.getters[self.arg(0)]
        method=addr-0x600000
        if method==0x20 and caller==0x140:
            return self.ret(self.dual)
        if method==0x60 and caller==0:
            # Separate input limits are enforced by front-plan.
            return self.ret()
        if method==0x20 and self.arg(1)!=self.status:
            self.put(self.arg(0)+8,self.get(self.arg(1)))
        super().proxy(u,addr,*args)

    def ext(self,u,addr,*args):
        name=self.proxies[addr]
        if 'create' in name and 'Identifier' in name:
            kind=name.split('create')[1].split('Identifier')[0]
            if kind in ('Impedance','Range','Bandwidth'):
                self.tags[self.arg(0)]={kind:fp(u.reg_read(regid("xmm0"))&0xffffffffffffffff)}
                return self.ret(self.arg(0))
        super().ext(u,addr,*args)

    def read(self,caller,method):
        assert caller==0x1b8
        tag=self.tags[self.arg(1)]
        self.reads.append(tag)
        x=self.values[tag['field']]
        if method==0xd0:
            self.u.reg_write(regid("xmm0"),struct.unpack('<I',struct.pack('<f',x))[0])
            self.ret()
        else:
            self.ret(x)

    def evaluate(self,channel,nominal,offset,ohms=1_000_000.,band=300e6,coupling=10050,values=None):
        self.reads=[]
        self.writes={}
        self.call(0x36b750,self.table,channel,self.status)
        adc=self.u.reg_read(regid("rax"))&0xffffffff
        # Field 114 for the third analog path uses key 3. This does not
        # make TRIG a third acquisition input.
        assert channel in (0,1,2) and adc==(0,2,3)[channel]
        self.put(self.obj+0x1c0,adc,4)
        self.put(self.obj+0x1b0,channel,4)
        self.values=values or {114:48000.-adc*256,11:32678+channel*53,13:0.00048828125}
        for pos,x in [(0x1d,offset-nominal/2),(0x1e,offset+nominal/2),(0x1f,1.),
                      (0x20,1.),(0x21,0.),(0x22,coupling),(0x23,0.),(0x24,0),(0x25,ohms),
                      (0x26,band),(0x27,nominal),(0x28,0),(0x29,coupling),
                      (0x2d,0),(0x2f,0),(0x31,0),(0x33,0),(0x35,0),(0x37,0)]:
            self.dep_value(pos*8,x)
        self.call(0x35b820,self.obj,self.status)
        slope,mid,base=(self.values[k] for k in (114,11,13))
        actual=((offset+nominal/2)+(offset-nominal/2))/2
        wanted=int((base-actual)*slope+mid+0.5)
        keys=[dict(field=114,AdcChannel=adc,Impedance=ohms,Range=nominal)]
        keys += [dict(field=k,Channel=channel,Impedance=ohms,Range=nominal,AdcMode=self.bank_mode,
                      Bandwidth=band,Coupling=coupling) for k in (11,13)]
        assert self.reads==keys,self.reads
        assert self.writes[0x1a8]&0xffffffff==self.writes[0x168]&0xffffffff==wanted,self.writes
        assert fp(self.writes[0x198])==(mid-wanted)/slope+base
        return wanted


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 tools/trace_offset_builder.py NI_LINUX_DIRECTORY')
    obj=Path(sys.argv[1])/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0'
    b=Offset(obj.read_bytes())
    cases=0
    for ohms in (1e6,50.):
        for channel in (0,1):
            for band in (20e6,175e6,300e6 if ohms==1e6 else 500e6):
                for nominal in (0.05,0.10,0.20,0.5,1.,2.,5.,10.,20.,50.):
                    if ohms==50. and nominal>5.:
                        continue
                    for offset in (-.12,-.015,0.,.02,.135):
                        if ohms==50. and nominal==5. and offset!=0:
                            continue
                        b.evaluate(channel,nominal,offset,ohms,band)
                        cases+=1
    print('NI virtual offset: mode 4, channel 0/1 → ADC 0/2,',cases,'typed lookups, quantization and readbacks')
