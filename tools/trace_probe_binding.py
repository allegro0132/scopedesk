"""Run Tomic driver's probe object creation and pool binding on a virtual bus.

Input is the pinned local NI-SCOPE 26.8 kernel module. The board emulation
supplies memory, initialized DSF and resource storage. Only the Tomic probe
constructor and resource-pool spans are executed, not driver installation.
"""
from trace_dma import STACK, base, k, regid, rip, rsp


SETTINGS='_ZN10nNIHSDR10017tCounterKSettingsC1Ev'


def construct_probe(q):
    """Reproduce the two spans of k1131 that publish the probe and its pool."""
    u = q.u
    factory = q.syms[k(1131)]
    assert factory == base[2]+0xd0a00
    assert q.g(q.syms[k(16448)]+0xa8) == factory
    def check_type(table, offset, name):
        symbol = f'_ZNK10nNIHSDR100{len(name)}{name}8getClassERi'
        assert q.g(q.syms[k(table)]+offset) == q.syms[symbol]

    check_type(16448, 0x78, 'tTomicDriver')
    check_type(16982, 0x28, 'tTopazProbeComp')
    # The other probe type in this package shares the settings class.
    # Its timer writes are not part of the Topaz path.
    check_type(16596, 0x28, 'tIggyProbeComp')
    assert q.g(q.syms[k(16596)]+0x48) == q.syms[k(2534)]
    driver = q.alloc(0x900)
    cleanup = q.alloc()
    q.p(driver+0x20, q.dsf)
    q.p(driver+0x468, cleanup)
    q.p(driver+0x478, 2)

    # The preallocated object vector leaves room for exactly the two
    # cleanup handles. The generic leaf resource base belongs to NIMRL.
    extra = [s for s, name in q.ext.items() if name == '_ZN9nNIMRL10017iLeafResourcePoolC2Ev']
    assert len(extra) == 1
    leaf, = extra
    assert leaf not in q.handlers
    leaves = []
    q.handlers[leaf] = lambda: leaves.append(q.arg(0))
    saved = q.trace
    q.trace = []
    def run(first, last):
        u.reg_write(regid("rbx"), driver)
        u.reg_write(regid("r12"), q.status)
        u.reg_write(regid("r14"), 0)
        u.reg_write(regid("rbp"), STACK+0x200)
        u.reg_write(rsp, STACK-8)
        u.emu_start(factory+first, factory+last, timeout=1_000_000, count=2000)
        assert u.reg_read(rip) == factory+last
        assert q.g(q.status+8,4) == 0

    try:
        before = list(q.ops)
        # Allocate the counter and invoke its DSF initializer through the
        # just-constructed virtual table. Skip unrelated managers.
        run(0x240, 0x2bd)
        obj = q.g(driver+0x630)
        assert obj and q.g(obj+8) == q.dsf and q.g(driver+0x470)==1
        assert q.g(cleanup) == driver+0x638
        assert q.trace == [k(19108), k(5460), SETTINGS, k(5454)]
        assert q.g(obj) == q.syms[k(16982)]+0x18
        assert q.g(obj+0x48) == q.syms[k(16982)]+0xa0
        assert q.g(obj+0x10) == q.syms[k(17035)]+0x78
        assert (q.g(obj+0x20,4), q.g(obj+0x24,4)) == (12500, 2)
        # Create the exclusive leaf pool. k9603 will later obtain the
        # counter through this pool's real cast method and payload slot.
        run(0x36e, 0x481)
        pool = q.g(driver+0x660)
        assert len(q.trace)==5 and q.trace[-1] == k(19108)
        assert leaves == [pool] and pool and q.g(pool+0x40)==obj
        assert q.g(driver+0x470)==2 and q.g(cleanup+8)==driver+0x668
        assert q.g(pool) == q.syms[k(17238)]+0x18
        assert q.g(q.g(pool)+8) == q.syms[k(14951)]
        assert q.call(14951,pool,base[13]+0x2f8)==pool
        assert q.ops==before
        return obj, pool
    finally:
        del q.handlers[leaf]
        q.trace = saved


def supervisor_for(q, manager, words):
    """Use NI settings clone and state transitions, with an in-memory manager."""
    supervisor = q.call(9600, q.status+8) - 0x30
    vt = q.syms[k(17472)] + 0xa0
    assert q.g(supervisor) == vt
    assert [q.g(vt+off) for off in (0x30,0x40,0x48,0x60,0x70)] == [
        q.syms[k(n)] for n in (9596,9606,9603,9602,9609)]
    assert q.g(supervisor+0x10,4)==0
    request = q.alloc()
    q.call(SETTINGS, request)
    assert len(words)==2 and all(0<=v<=65535 for v in words)
    for i,v in enumerate(words):
        q.p(request+0x10+4*i,v,4)

    factory, = (s for s,n in q.ext.items() if n=='_1e8d495e99c7ef7f2b1ac79c2eab3224')
    assert factory not in q.handlers
    def get_manager():
        assert q.arg(0)==q.status
        return manager
    q.handlers[factory] = get_manager
    try:
        q.call(9596, supervisor, request, 0, q.status)
    finally:
        del q.handlers[factory]
    assert q.g(supervisor+0x10,4)==1 and q.g(supervisor+0x18)==manager
    copied=q.g(supervisor+0x20)
    assert copied and copied!=request and q.g(copied)==q.g(request)
    assert q.g(copied+0x10)==q.g(request+0x10)
    # Prove that the supervisor uses its own copy after submission.
    q.p(request+0x10,0xffffffffffffffff)
    q.call(9606, supervisor, q.status)
    assert q.g(supervisor+0x10,4)==2 and not q.g(supervisor+0x28)
    return supervisor
