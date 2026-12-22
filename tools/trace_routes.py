"""Decode the two Tomic PXI route tables in the pinned NI-SCOPE Linux module.

The output is a set of abstract NI routing actions. None of these words is
a BAR offset. No kernel code, user client or device is accessed.
"""
import argparse
import hashlib
import io
import json
from pathlib import Path
import struct
import zlib

if __package__:
    from .inspect_niscope import inspect_packages
else:
    from inspect_niscope import inspect_packages


def check(condition, field):
    if not condition:
        raise ValueError('Inconsistent Tomic routing table: '+field)


class Reader:
    def __init__(self, data):
        self.data=data
        self.pos=0

    def read(self, size):
        check(0<=size<=len(self.data)-self.pos, 'bounds')
        self.pos+=size
        return self.data[self.pos-size:self.pos]

    def fields(self, fmt):
        return struct.unpack('<'+fmt,self.read(struct.calcsize('<'+fmt)))

    def number(self):
        return self.fields('I')[0]


def graph(r):
    check(r.number()==1299, 'edge words')
    edges=list(struct.iter_unpack('<3H',r.read(1299*2)))
    check(r.number()==71, 'endpoint count')
    result=[]
    for endpoint in range(71):
        count=r.fields('H')[0]
        if not count:
            continue
        start=r.number()
        check(start==len(result)*3 and start+3*count<=1299, 'edge range')
        result.extend((endpoint,*e) for e in edges[start//3:start//3+count])
    check(len(result)==433 and len(set(result))==433,'edge count')
    return result


def tables(directory):
    return object_tables(inspect_packages(directory)['driver'])


def object_tables(raw):
    from elftools.elf.elffile import ELFFile
    check(hashlib.sha256(raw).hexdigest()=='13cf33b14dc17a37854b0f3b0b893a7d1e9dae2d1b1271d60c4f06adb120ecfe','kernel')
    ro=ELFFile(io.BytesIO(raw)).get_section_by_name('.rodata').data()
    check(ro[0x567e2:].startswith(b'nTomicRoutePXI::tTopography\0'),'type')
    topology=zlib.decompress(ro[0x3dc60:0x3dc60+0xd3c])
    commands=zlib.decompress(ro[0x56a20:0x56a20+0xd22])
    check((len(topology),len(commands))==(15534,15694),'length')
    return decode(topology,commands,struct.unpack_from('<135I',ro,0x56800))


def vertices(r):
    check(r.fields('4I')==(2,0,6,158),'format')
    names={}
    for _ in range(158):
        label=r.read(r.number()).decode('ascii')
        names[label]=r.number()
    check(len(names)==158 and r.number()==71,'names')
    labels=list(names)
    flags={}
    for i in range(1,71):
        row=r.fields('7i')
        key=row[2]
        check(0<=key<158 and names[labels[key]]==i,'map')
        flags[i]=row[0]
    return names,flags


def decode(topology,commands,index):
    r=Reader(topology)
    names,_=vertices(r)
    links=graph(r)
    check(set(links)=={(src,dst,field,row) for dst,src,field,row in graph(r)},'reverse links')
    check(r.number()==27,'selectors')
    choices=[[r.fields('IB') for _ in range(r.number())] for row in range(27)]
    check(len(topology)-r.pos==752, 'end of choice table')
    c=Reader(commands)
    check(c.number()==1177, 'actions')
    actions=[]
    for _ in range(1177):
        a,b=c.fields('II')
        check(a<len(index) and b<len(index),'action index')
        actions.append((index[a],index[b]))
    check(c.fields('3I')==(27,459,0),'action groups')
    used=0

    def take(start,count):
        nonlocal used
        check((start==used or start==-1 and count==0) and used+count<=len(actions),'action range')
        used+=count
        return actions[used-count:used]

    rows=[]
    for options in choices:
        dst,flag,attr,default=c.fields('IBiB')
        check(flag<=1 and attr==-1 and default<=1,'header')
        initial=take(*c.fields('iI')) if default else []
        check(c.number()==len(options),'option count')
        inputs={}
        for expected in options:
            start,n,src,invert=c.fields('iIIB')
            check((src,invert)==expected and expected not in inputs,'choice mapping')
            inputs[expected]=take(start,n)
        check(c.fields('B')==(0,),'reserved')
        rows.append((dst,initial,inputs))
    check(c.pos==len(commands) and used==1177,'action total')
    check(len(set((s,d) for s,d,_,_ in links))==433,'unique directed pairs')
    check({(k,s,d) for k,(d,_,inputs) in enumerate(rows) for s,inv in inputs if not inv}==
          {(k,s,d) for s,d,_,k in links},'full correspondence')
    return names,links,rows


def selected(tables):
    names,edges,rows=tables
    def path(*labels):
        result=[]
        for a,b in zip(labels,labels[1:]):
            src,dst=names[a],names[b]
            row,=[i for s,d,_,i in edges if (s,d)==(src,dst)]
            _,defaults,choices=rows[row]
            def show(actions):
                return [[f'0x{key:08x}',value] for key,value in actions]
            result.append(dict(source=a,destination=b,selector=row,actions=show(choices[src,0]),
                               defaults=show(defaults)))
        return result
    return dict(hardwareAccess=False,barActionsVerified=False,terminals=70,aliases=len(names),
                selectors=len(rows),directedEdges=len(edges),
                internal=path('Internal10MHzOsc','ReferenceClock'),
                backplane=path('PXI_Clk10','ReferenceClock'),
                software=path('SoftwareReference','TopazDSFInput/ReferenceTriggerSelect','ReferenceTrigger'),
                candidate=path('ReferenceTrigger','PXI_Trig0','TopazDSFInput/ReferenceTriggerSelect','ReferenceTrigger'))


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory',type=Path)
    args=parser.parse_args()
    print(json.dumps(selected(tables(args.directory)),indent=2))
