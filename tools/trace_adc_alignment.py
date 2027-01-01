"""Compare the NI expert's 64-byte ADC descriptor with the cold k11778 tail.

Each run uses the synthetic 0x41c ADC and a new virtual board. Only the
descriptor, mode, and mailbox replies are supplied. The startup sequencer,
alignment pulses, order, busy loop and final settle execute from NI 26.8.
"""
from pathlib import Path
import struct
import sys

from trace_adc_binding import check
from trace_adc_updates import steps, QUERY
from trace_capture import Board


def trial(packed, delays, mode=4):
    assert type(mode) is int and mode in (4, 8, 10)
    q = Board()
    q.setup_board()
    q.call(7628, q.m, q.status)
    adc, cfg = q.m + 0x710, q.alloc(0x700)
    q.copyfill(cfg, q.m+0x8d0, 0x5b8)
    q.p(cfg+0x6c, mode, 4)
    desc = q.alloc(64)
    assert len(packed) == 64
    q.u.mem_write(desc, packed)
    for j in range(3):
        q.p(cfg+0x4f0+j*8, desc+(64 if j else 0))
    expected, replies = [], []
    for lane,(phase,gain,offset,trimmer) in enumerate(struct.iter_unpack('<4I',packed)):
        assert max(phase,gain,offset) < 1024 and trimmer == 7
        answer = [1]*delays[lane]+[0,0]
        replies.extend(answer)
        values = [0x8f0001+lane,0x930007,0xa20000|gain,0xa00000|offset,
                  0xa40000|phase,0x9000a8]+[QUERY]*len(answer)+[0x900000]
        expected.extend(steps(values,iter(answer)))
    expected.append(('T',500,2))
    answers = iter([0x41c]+replies)
    q.bus.update({0x20e5c:lambda: next(answers),0x20108:0})
    q.ops.clear()
    q.call(11778,adc,cfg+0x4f0,cfg+0x10,0,q.m+0xf6c,q.status)
    assert next(answers,None) is None
    assert q.g(q.g(adc+0x10)+0x28,2) == (0x180 | mode), hex(q.g(q.g(adc+0x10)+0x28,2))
    normal = list(steps([0x810180 | mode],iter([])))
    start = q.ops.index(normal[1])-1
    assert q.ops[start:start+4] == normal
    tail = q.ops[start+4:]
    assert tail == expected, (len(tail),len(expected),[(n,a,b) for n,(a,b) in
                              enumerate(zip(tail,expected)) if a!=b][:4])
    return len(tail)


def verify(directory):
    lib = directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0'
    rows,packed = check(lib.read_bytes())
    assert len(rows)==4
    extreme = b''.join(struct.pack('<4I',v,1023-v,v^341,7) for v in (0,511,512,1023))
    n = trial(packed,[0]*4)+trial(packed,[1,0,3,2])+trial(extreme,[0,1,2,5])
    print('k11778 after 0x810184: expert vector twice and boundary codes,',n,
          'virtual operations, each ending with 500 us')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_adc_alignment.py NI_LINUX_DIRECTORY')
    verify(Path(sys.argv[1]))
