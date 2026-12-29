"""Virtual Tomic clock and candidate trigger routes using NI's own writers.

Usage: python tools/trace_sync.py build/ni-linux
Requires pyelftools and Unicorn as in trace_capture.py. Never opens a device.
"""
import json
import sys
from pathlib import Path
from trace_capture import Board
from trace_routes import tables, selected, check


def reference(rows):
    q=Board()
    q.initialize()
    register=q.dsf+0x14a0
    check(q.g(register+8,4)==255 and q.g(register+0x20,4)==0x10211,'Tomic reset and boot')
    q.ops.clear()
    keys=(0x0c020e00,0x10020e00,0x28020e00)
    entries=rows[4][2][54,0]
    check(len(entries)==3,'backplane selectors')
    updates=[]
    for (action,value),key in zip(entries,keys):
        check(action==q.call(3919,key,q.status) and action&0x7ffffff==0xcd,'DSF key')
        q.call(5029,register,action>>27,value,q.status)
        updates.append(q.g(register+8,4))
    check(updates==[0x10ff,0x10ff,0x10df] and not q.ops,'reference shadow')
    q.call(5031,register,q.status,0)
    check(q.ops==[('W',0x20e00,0x10df)],'reference flush')
    return dict(virtual=True,startingControl=255,changes=updates,write=q.ops[0])


def routing(rows, output=False, input_mode=0, edge=3, input_node=2):
    q=Board()
    q.initialize()
    symbols={addr:k for k,addr in q.syms.items()}
    q.slot_bytes=262144
    for off,value in ((0,125),(4,0),(0x20,1024),(0x24,1024),(0x70,8),(0x9c,4)):
        q.p(q.tcfg+off,value,4)
    q.p(q.tcfg+0x18,2)
    q.p(q.tcfg+0x110,4112)
    q.p(q.b+0x3c0,0,4)
    check(input_mode in (0,1,2) and edge in (1,2,3),'invalid trigger settings')
    q.p(q.b+0xc0+3*20+8,input_mode,4)
    q.p(q.b+0xc0+3*20+12,edge,4)
    q.defaults()
    q.call(7650,q.m,q.status)
    programmed=[(op,a,v) for op,a,v in q.ops if a in (0x20a10,0x20a58,0x20b1c,0x20e0c)]
    q.ops.clear()

    def cross(number):
        check(number in (2,6,31),'unexpected crosspoint')
        handle=q.cross+8+40*number
        check(q.g(handle+8)>>32==number,'crosspoint index')
        return handle

    def invoke(handle,method,*args):
        return q.call(symbols[q.g(q.g(handle)+method)],handle,*args)

    history=[]
    def route(mux,source):
        affected={}
        for field,value in rows[mux][2][source,0]:
            index=field&0x7ffffff
            handle=cross(index)
            invoke(handle,0x30,field>>27,value,q.status)
            history.append((index,field>>27,value,q.g(handle+16,4)))
            affected[index]=handle
        # Commit each touched shadow once. This ordering is supplied by
        # the simulation, not evidence of the high-level routing order.
        for handle in affected.values():
            invoke(handle,0x18,q.status,0)

    initial=[q.g(cross(i)+16,4) for i in (2,6,31)]
    check(input_node in (2, 12, 13) and (not output or input_node == 2), 'receiver node')
    route(20,60 if output else input_node)
    route(25,69)
    if output:
        route(9,40)
    writes=q.section()
    # The manufacturer's field-0 getter observes the software shadow.
    # This cannot predict a physical BAR read or the line voltage.
    shadow=q.g(cross(2)+16,4)
    observed=[invoke(cross(2),method,0,q.status) & 0xffffffff for method in (0x48,0x58)]
    check(observed==[shadow,shadow] and not q.section(),'unexpected reference getter access')
    if output:
        q.call(7674,q.m,3,q.status)
    pulse=q.section()
    disable=[]
    if output:
        handle=cross(6)
        for field,value in rows[9][1]:
            check(field&0x7ffffff==6 and not value,'export release')
            invoke(handle,0x30,field>>27,value,q.status)
            history.append((6,field>>27,value,q.g(handle+16,4)))
        invoke(handle,0x18,q.status,0)
        disable=q.section()
    return dict(initial=initial,writes=writes,pulse=pulse,programmed=programmed,
                fields=history,disable=disable,shadowRead=observed)


def verify(directory):
    parsed=tables(directory)
    rows=parsed[2]
    info=selected(parsed)
    sender=routing(rows,True)
    receiver=routing(rows,False)
    check(sender['initial']==receiver['initial']==[0x18000,0,15], 'defaults')
    check(sender['writes']==[('W',0x20a58,0x18100),('W',0x20b1c,0x6000f),
                              ('W',0x20a10,0x2322),('W',0x20a58,0x458100)],'export')
    check([row for row in sender['fields'] if row[0]==6]==[
        (6,1,34,0x22),(6,3,1,0x122),(6,4,1,0x322),(6,6,4,0x2322),
        (6,3,0,0x2222),(6,4,0,0x2022)],'line output fields')
    check(sender['disable']==[('W',0x20a10,0x2022)],'disable before changing mux')
    check(sender['pulse']==[('W',0x20a58,0x454100),('W',0x20a58,0x458100)],'reference pulse')
    check(receiver['writes']==[('W',0x20a58,0x18108),('W',0x20b1c,0x6000f)]
          and not receiver['pulse'],'receive')
    edges=[]
    for edge,value in [(1,0x10000),(2,0x20000)]:
        rx=routing(rows,False,1,edge)
        check(rx['initial']==[value,0,15] and rx['programmed']==[
              ('W',0x20e0c,0x200020),('W',0x20a58,value),('W',0x20b1c,15)],'edge setup')
        check(rx['writes']==[('W',0x20a58,value|0x108),('W',0x20b1c,0x6000f)]
              and not rx['pulse'],'receive without output')
        edges.append(rx)
    return dict(virtual=True,edges=info['directedEdges'],clock=reference(rows),sender=sender,
                receiverVariants=[receiver,routing(rows,False,1),routing(rows,False,2)],
                edgeInputs=edges,inputModeConfirmed=False,hardwareSynchronized=False)


if __name__=='__main__':
    print(json.dumps(verify(Path(sys.argv[1]))))

