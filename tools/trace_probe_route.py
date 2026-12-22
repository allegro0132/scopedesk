"""NI-SCOPE 26.8 probe-compensation task and Tomic front-panel routing.

The DMF start and stop functions, the virtual Topaz route and the kernel
probe resource are checked separately. IVI and MAPI are test doubles.
There is no connection to a real instrument and no proof of the physical
link between the counter task and the separate probe-compensation command.
"""
from pathlib import Path
from io import BytesIO
import struct,sys
from elftools.elf.elffile import ELFFile
from trace_calibration import Expert,Machine,UC_PROT_READ,READ_EXEC,READ_WRITE,regid,rax
from trace_frontend import TOPAZ
from trace_routes import tables
from trace_capture import Board
from trace_probe import lifecycle

DMF='fcd81938858fc04c79c14a3cfb62fc00a130930b3f5a00e1ee7503b080001f1c'

START,STOP=0x103ac0,0x103b90
CONFIG_LIST=0xbffa40ac
STATE=0x118c72


class Counter(Machine):
    def __init__(self,d):
        raw=(d/'files/usr/lib/x86_64-linux-gnu/libniscopedmf2u.so.26.8.0').read_bytes()
        super().__init__(raw,DMF)
        self.u.mem_map(0x6f000,0x122000,READ_EXEC)
        self.u.mem_write(0x6f000,raw[0x6f000:0x191000])
        self.u.mem_map(0x191000,0xd8000,READ_WRITE)
        self.u.mem_write(0x191000,raw[0x191000:])
        elf=ELFFile(BytesIO(raw))
        for fn,name in [(START,'Start'),(STOP,'Stop')]:
            entry,=elf.get_section_by_name('.dynsym').get_symbol_by_name(
                'niScopeDMF_ProbeCompensationSignal'+name)
            assert entry['st_value']==fn
        slots={0x23bd50+0x390:0xbac30,0x23bd50+0x398:0xbad10,
               0x234368+0xf8:0xa60f0,0x234368+0x100:0xa69d0}
        for r in elf.get_section_by_name('.rela.dyn').iter_relocations():
            if r.entry.r_info_type==8 and r.entry.r_offset in slots:
                self.put(r.entry.r_offset,r.entry.r_addend)
        assert {k:self.get(k) for k in slots}==slots
        for a in (0x6f130,0x6f2f0):
            self.hook(a,self.copy)
        for a in (0xbe030,0xaaa80,0x91f60,0xe0e00,0x18c1a0,0xd4dd0,0xd4d10,
                  0x6f680,0x6fa90,0x6fc60,0x6fdb0,0x6fe80,0x70c40,0x6f3c0,0x6fcd0,
                  0x18c030,0x18c190,0x70060,0x6f0d0,0xa5c10,0x9d430):
            self.hook(a,self.mock)
        self.products=[]
        self.history=[]
        self.session=123
        self.locks=0
        self.null_session=False
        self.token=self.allocate(256)
        self.call(0xdbf00,self.obj,0,0,TOPAZ,self.status)
        self.dev=self.get(self.obj+0x78)
        assert self.get(self.obj)==0x23bd50 and self.products==[self.dev]
        # Execute the original DMF vtable installation. The rest of its
        # constructor is replaced with an isolated device and session.
        self.u.reg_write(regid('rdi'),self.dev)
        self.run(0xaaa8f,0xaaacf)
        assert self.get(self.dev)==0x234368
        path=self.allocate(64)
        self.u.mem_write(path,"TestDev".encode("utf-32-le"))
        self.put(self.dev+0x20,path)
        self.put(self.dev+0x28,path+28)
    def wide(self,p):
        a,b=self.get(p),self.get(p+8)
        assert a<=b and b-a<256
        return bytes(self.u.mem_read(a,b-a)).decode('utf-32-le') if b!=a else ""

    def mock(self,u,a,*_):
        x,y,z,t,v=(self.arg(j) for j in range(5))
        if a in (0x18c030,0x18c190):
            return self.ret(self.allocate(x))
        if a==0xaaa80:
            self.products.append(x)
        elif a==0x6fdb0:
            assert x==self.session and self.locks in (0,1)
            self.locks+=1
        elif a==0x6f680:
            assert x==self.session and self.locks in (1,2)
            self.locks-=1
        elif a==0x6fa90:
            assert x==self.session and z==0x10c94f and self.locks==1
            self.put(v,0 if self.null_session else self.obj)
        elif a==0x6fe80:
            assert x==self.dev+0xc8 and not self.get(x)
            self.put(x,self.token)
            self.history.append('create')
        elif a==0x70c40:
            assert x==self.token and (t,v)==(0x2787,0x2794)
            self.history.append(('channel',self.wide(y),self.wide(z)))
        elif a==0xa5c10:
            assert (x,y,t)==(self.dev+0x178,2,0x18e1)
            self.history.append(('terminal',self.wide(v)))
        elif a==0x9d430:
            assert x==self.dev+0x178 and y==2
            bits=u.reg_read(regid('xmm0')) & ((1<<64)-1)
            self.history.append((t,struct.unpack('<d',struct.pack('<Q',bits))[0]))
        elif a==0x6f3c0:
            assert x==self.token
            self.history.append(('control',y))
        elif a==0x6fcd0:
            assert x==self.token
            self.history.append('release')
        elif a==0x6fc60:
            assert x==self.session and (z,t)==(STATE,4) and self.locks==2
            self.history.append(('active',v))
        elif a==0x70060:
            self.put(x+8,y,4)
            self.history.append(('status',y))
        elif a==0x91f60:
            assert x==self.dev
            return self.ret(self.get(y+8,4))
        elif a==0x6f0d0:
            assert x==self.session
            self.history.append(('report',z))
        else:
            assert a in (0xbe030,0xe0e00,0x18c1a0,0xd4dd0,0xd4d10)
        self.ret()

    def action(self,pc,expected,code=0):
        self.history.clear()
        self.call(pc,self.session)
        assert self.locks==0 and self.history==expected,(hex(pc),self.history,self.locks)
        assert self.u.reg_read(rax)&0xffffffff==code

    def check(self):
        begin=['create',('channel','Counter0','TestDev/Counter0'),('terminal','PFI1'),
               (0x1178,1000.),(0x1176,0.5),('control',3),('active',1)]
        end=[('terminal',''),('control',3),'release',('active',0)]
        for _ in range(2):
            self.action(START,begin)
            assert self.get(self.dev+0xc8)==self.token
            self.action(START,[('active',1)])
            self.action(STOP,end)
            assert not self.get(self.dev+0xc8)
            self.action(STOP,[('active',0)])
        self.put(self.dev+0x6f0,1,4)
        self.action(START,[('status',CONFIG_LIST),('report',CONFIG_LIST)],CONFIG_LIST)
        assert not self.get(self.dev+0xc8)
        self.null_session=True
        for fn in (START,STOP):
            self.action(fn,[('report',0xbffa1190)],0xbffa1190)
        print('Tomic DMF: two Counter0 lifecycles, repeat calls and three rejection paths passed')

class CounterExpert(Expert):
    """Run the counter compiler with a mock route specifier and settings sink."""
    def __init__(self,d):
        b=(d/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
        super().__init__(b)
        u=self.u
        for addr,size in [(0x150000,0x1000),(0x1b0000,0x4000),(0x1d6000,0x5000)]:
            u.mem_map(addr,size,READ_EXEC)
            u.mem_write(addr,b[addr:addr+size])
        elf=ELFFile(BytesIO(b))
        self.vtable=0x473010
        u.mem_map(0x470000,0x5000,UC_PROT_READ)
        for r in elf.get_section_by_name('.rela.dyn').iter_relocations():
            loc=r['r_offset']
            if 0x470000<=loc<0x475000 and r['r_info_type']==8:
                self.put(loc,r['r_addend'])
        for off,fn in [(0x38,0x1d7a50),(0x48,0x1d9390),(0x60,0x1d82a0),(0x88,0x1da4f0)]:
            assert self.get(self.vtable+off)==fn
        self.put(self.obj,self.vtable)
        # Substitute an empty nNIORB GUID base. It is unrelated to the tick math.
        u.mem_map(0x4a8000,0x1000,UC_PROT_READ)
        stub=self.allocate(0x200)
        self.put(0x4a8cb8,stub)
        self.put(0x4a8c18,stub)
        self.put(stub+24,stub+0x80)
        self.hook(0x14f410,lambda *_: self.ret(self.arg(0)))
        self.hook(0x14f210,lambda *_: self.ret())
        self.put(self.obj+0x6c,1,4)
        self.manager=self.allocate(0x80)
        self.put(self.obj+8,self.manager)
        self.put(self.manager,self.manager+8)
        self.put(self.manager+8+0x40,0x150040)
        self.hook(0x150040,self.submit)
        for loc in (0x1500e0,0x14f200,0x14fb70):
            self.hook(loc,self.route)

    def submit(self,u,addr,*_):
        assert [self.arg(i) for i in range(5)]==[
            self.manager,self.obj+0x28,self.obj+0x70,0,self.status]
        base=self.arg(1)
        self.sent=self.get(base+16,4),self.get(base+20,4)
        self.log.append('settings')
        self.ret()

    def route(self,u,addr,*_):
        assert self.arg(0)==self.obj+0x248
        if addr==0x14fb70:
            assert self.arg(1)==self.status
            self.log.append('compile')
        else:
            assert self.arg(2)==self.status
            p=self.arg(1)
            start,end=self.get(p),self.get(p+8)
            assert 0<=end-start<=128 and (end-start)%4==0
            value=bytes(u.mem_read(start,end-start)).decode('utf-32le') if end>start else ''
            self.log.append(('source' if addr==0x1500e0 else 'destination',value))
        self.ret()

    def dispatch(self,slot):
        return self.get(self.get(self.obj)+slot)

    def compile(self,hz,duty,pin):
        u=self.u
        for off,num in [(0xf0,hz),(0x1e8,duty)]:
            u.mem_write(self.obj+off,struct.pack('<d',num))
        raw=pin.encode('utf-32le')
        data=self.allocate(len(raw)+4)
        u.mem_write(data,raw+bytes(4))
        self.put(self.obj+0x160,data)
        self.put(self.obj+0x168,data+len(raw))
        self.log=[]
        self.sent=None
        self.call(self.dispatch(0x88),self.obj,self.status)
        assert self.log==[('source','FrequencyOut'),('destination',pin),'compile','settings'],self.log
        period=min(65536,2*max(1,int(10e6/hz)//2))
        high=min(period-1,max(1,int(period*duty+0.5)))
        words=self.get(self.obj+0x38,4),self.get(self.obj+0x3c,4)
        assert words==self.sent==(period-1,high),(words,period,high)
        return words

    def check(self):
        for enabled in (0,1):
            self.put(self.obj+0x20,enabled,4)
            for field,offset in [(0x1178,0xb8),(0x18e1,0x110),(0x1176,0x1b0),(0x1179,0)]:
                self.call(self.dispatch(0x38),self.obj,field)
                assert self.u.reg_read(rax)==(self.obj+offset if enabled and offset else 0)
        assert self.compile(1000.,0.5,'PFI1')==(9999,5000)
        for hz in (100.,153.,1000.,1e6,2e6,3e6,5e6):
            for duty in (0.,0.25,0.5,0.75,1.):
                for pin in ('PFI0','PFI1',''):
                    self.compile(hz,duty,pin)
        for hz,duty in [(1000.,0.5),(100.,0.25),(5e6,0.75)]:
            words=self.compile(hz,duty,'PFI1')
            report=lifecycle(words)
            assert report['virtual'] and len(report['runs'])==3
            assert not report['physicalOutputVerified']
        print('Counter0 expert: 109 virtual compilations, FrequencyOut -> PFI1, 9999 / 5000')


class Routes:
    """Apply only the NI table actions to its original virtual dispatchers."""
    def __init__(self,rows,input_mode=None,edge=3,*,configured=None):
        self.rows=rows
        q=self.q=Board() if configured is None else configured
        self.syms={addr:name for name,addr in q.syms.items()}
        if configured is not None:
            assert input_mode is None and edge==3 and not q.ops
            return
        q.initialize()
        if input_mode is not None:
            q.p(q.b+0xc0+3*20+8,input_mode,4)
            q.p(q.b+0xc0+3*20+12,edge,4)
        q.defaults()
        q.call(7650,q.m,q.status)
        assert not any(addr in (0x20a30,0x20a34,0x20e20) for _,addr,_ in q.section())

    def point(self,i):
        q=self.q
        assert i in (2,4,14,15,31)
        handle=q.cross+8+40*i
        assert q.g(handle+8)>>32==i
        return handle

    def invoke(self,h,method,*args):
        q=self.q
        return q.call(self.syms[q.g(q.g(h)+method)],h,*args)

    def apply(self,row,src=None):
        q=self.q
        _,reset,choices=self.rows[row]
        cfg=reset if src is None else choices[src,0]
        handles={}
        for k,v in cfg:
            i=k&0x7ffffff
            h=self.point(i)
            self.invoke(h,0x30,k>>27,v,q.status)
            handles[i]=h
        assert not q.section()
        for h in handles.values():
            self.invoke(h,0x18,q.status,0)
        return q.section()

    def restore_field(self,point,field,value,addr,expected):
        h=self.point(point)
        self.invoke(h,0x30,field,value,self.q.status)
        assert not self.q.section()
        self.invoke(h,0x18,self.q.status,0)
        assert self.q.section()==[('W',addr,expected)]
        assert self.q.g(h+16,4)==expected

    def outputs(self):
        count=0
        for row in (6,7):
            pos=row+8
            handle=self.point(pos)
            addr=0x20a30+4*(row-6)
            assert self.q.g(handle+8,4)==addr and self.q.g(handle+16,4)==0
            _,release,choices=self.rows[row]
            assert release==[(0x18000000+pos,0)]
            assert choices[36,0]==[(0x08000000+pos,48),(0x18000000+pos,1)]
            assert choices[51,0]==[(0x08000000+pos,51),(0x18000000+pos,1)]
            for (src,invert),cfg in choices.items():
                if len(cfg)!=2:
                    continue   # Other routes also change their trigger selectors.
                select=cfg[0][1]
                assert not invert and 0<select<128
                assert cfg==[(0x08000000+pos,select),(0x18000000+pos,1)]
                assert self.apply(row,src)==[('W',addr,0x100|select)]
                assert self.apply(row,src)==[]
                assert self.apply(row)==[('W',addr,select)]
                assert self.q.g(handle+16,4)==select
                assert self.apply(row)==[]
                # Releasing the path clears its enable bit only.
                self.restore_field(pos,1,0,addr,0)
                count+=1
        assert count==56

    def internal(self,initial,source,code):
        q=self.q
        assert q.g(self.point(2)+16,4)==initial
        assert q.g(self.point(31)+16,4)==15
        assert self.apply(20,source)==[('W',0x20a58,initial|0x100|code),('W',0x20b1c,0x6000f)]
        assert self.apply(25,69)==[]
        assert self.apply(25)==[]
        assert self.apply(20)==[('W',0x20a58,initial)]
        # The NI release leaves the time detector's selector in place.
        assert q.g(self.point(31)+16,4)==0x6000f
        self.restore_field(31,7,0,0x20b1c,15)
        assert q.g(self.point(2)+16,4)==initial


def check(directory):
    english=directory/'files/usr/local/natinst/share/mierrors/niScope/English/ni-scope-errors.txt'
    message=english.read_text(errors='strict').split(
        f'<nierror code="{CONFIG_LIST-(1<<32)}">',1)[1].split('</nierror>',1)[0]
    assert 'configuration list' in message.lower()
    Counter(directory).check()
    CounterExpert(directory).check()
    names,edges,rows=tables(directory)
    assert (names['PFI0'],names['PFI1'],names['ChuckTDC/PFI1'])==(12,13,61)
    assert names['TestTone']==51 and names['FrequencyOut']==36
    assert {(s,d,r) for s,d,_,r in edges}.issuperset(
        {(51,12,6),(51,13,7),(51,69,20),(36,12,6),(36,13,7),(36,69,20),(69,40,25)})
    Routes(rows).outputs()
    for mode,edge,shadow in [(None,3,0x4000),(0,3,0x18000),(1,1,0x10000),(1,2,0x20000)]:
        for src,code in [(36,48),(51,51)]:
            Routes(rows,mode,edge).internal(shadow,src,code)
    print('Routes: 56 PFI selections, repeated commits, eight internal paths and nine module lifecycles')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_probe_route.py NI_LINUX_DIRECTORY')
    check(Path(sys.argv[1]))

