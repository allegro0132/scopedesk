"""Compare Tomic internal receiver choices around the real virtual k7650 arm.

A route is explicitly selected in the emulator. NI's routing arbitration,
a physical signal and the passage of time are not simulated. Nothing here
opens PCI resources, instantiates a user client or enables a pin.
"""
import json
from pathlib import Path
import sys

from trace_probe import lifecycle
from trace_probe_route import CounterExpert, Routes, tables
from trace_segmented import HI, LO, configured_controller

SOURCE = {36: ("FrequencyOut", 48), 51: ("TestTone", 51),
          60: ("SoftwareReference", 0), 2: ("RTSI0", 8)}
PIN = {0x20a30, 0x20a34, *range(0x20a10, 0x20a30, 4)}
SELECT = {0x20a58, 0x20a60, 0x20b1c}


def check_graph(names, edges, rows):
    assert names["ReferenceTrigger"] == 40
    assert names["TopazDSFInput/StretchedTrigResource"] == 63
    assert names["TopazDSFInput/ReferenceTriggerSelect"] == 69
    links = {(a,b,i) for a,b,_,i in edges}
    assert {(63,69,20), (69,40,25)} <= links
    for src, (label, code) in SOURCE.items():
        assert names[label] == src and {(src,69,20), (src,63,21)} <= links
        assert rows[21][2][src,0] == [(0x18000004,1), (0x08000004,code)]
        assert rows[20][2][src,0] == [
            (0x18000002,1), (0x08000002,code), (0x68000002,0), (0x3800001f,6)]
    assert rows[20][2][63,0] == [
        (0x18000002,1), (0x08000002,23), (0x68000002,1), (0x3800001f,6)]


def sharing(edges, rows):
    """Find potential consumers in the pinned table, not current owners.

    A nominally internal path may still be exported elsewhere. Releasing
    its selector is unsafe in that case. Include the selector's other
    destinations as well as possible consumers of both oscillator names.
    """
    pins = {2,3,4,5,6,7,8,12,13}
    outgoing = {s:{d for a,d,_,_ in edges if a==s} for s in (36,40,51,63,69)}
    assert outgoing[63] == pins | {69}
    assert outgoing[40] == pins | {62} and outgoing[69] == {40}
    assert outgoing[36] == outgoing[51] == pins | {62,63,67,68,69,70}
    assert all(rows[i][0]==d and (a,0) in rows[i][2] for a,d,_,i in edges)
    groups = {}
    for expanded in (False,True):
        nodes = {40,69} | ({63} if expanded else set())
        handles = {2,31} | ({4} if expanded else set())
        related = set()
        for src,dst,_,row in edges:
            if src in nodes or dst in nodes:
                related.add((src,dst))
            # Include both polarities and the release actions. Exports of
            # node 40 change fields on the same input selector as row 20.
            _,reset,variants = rows[row]
            for sign in (0,1):
                if (src,sign) not in variants:
                    continue
                actions = variants[src,sign]+reset
                touched = {key&0x7ffffff for key,_ in actions}
                if handles & touched:
                    assert (src,dst) in related
        assert len(related) == (77 if expanded else 40)
        groups["stretched" if expanded else "direct"] = len(related)
    return dict(edges=len(edges), adjacentEdges=groups,
                otherStretcherDestinations=sorted(outgoing[63]-{69}),
                otherReferenceDestinations=sorted(outgoing[40]),
                possibleSourceDestinations=sorted(outgoing[36]), currentOwnersVerified=False)


def writes(ops):
    return [(a,v) for op,a,v in ops if op == "W"]


def compact(items):
    return [[hex(a),hex(v)] for a,v in items]


def receive(rows, src, stretched, before_arm, ticks):
    # Same two full-rate slots, rising edge, route and input mode as the
    # internal reference diagnostic. All hardware read responses are supplied.
    # Match the 257-tick advance in FiniteRecord.hpp. k7651 accepts
    # fine units. One tick spans 16 times the calibration width.
    q = configured_controller(2, True, intervals=(0,0,257*16*(HI-LO)))
    setup = q.section()
    config = writes(setup)
    assert [(a,b) for a,b in config if a in (0x201cc,0x201c8,0x201d0)] == [
        (0x201cc,0),(0x201c8,0),(0x201d0,257)]
    assert (0x20e0c,0x200020) in config
    assert (0x20420,0x30000001) in config
    assert (0x20290,160000) in config and (0x20298,170001) in config
    routes = Routes(rows, configured=q)

    def state():
        def shadow(index):
            return q.g(routes.point(index)+16, 4)
        assert shadow(14) == shadow(15) == 0 and q.g(q.dsf+0x15a8,4) == 0
        return tuple(shadow(i) for i in (2,4,31))

    def arm():
        original = state()
        q.call(7650, q.m, q.status)
        trace = q.section()
        seq = writes(trace)
        assert not SELECT.intersection(a for a,_ in seq)
        assert seq[-5:] == [(0x21098,16),(0x202a0,2),(0x202a4,0),(0x20184,1),(0x20184,8)]
        assert (0x21010,1<<29) in seq and (0x21014,1<<28) in seq
        assert state() == original
        return trace

    idle = state()
    assert idle == (0x10000,0,15)
    assert src in SOURCE
    code = SOURCE[src][1]
    if not before_arm:
        armed = arm()
    steps = ([(21,src),(20,63)] if stretched else [(20,src)]) + [(25,69)]
    selected = []
    for i,source in steps:
        selected += routes.apply(i,source)
        assert not routes.apply(i,source)
    expected = [(0x20a60,code|0x100)] if stretched else []
    rx = 0x210117 if stretched else 0x10100|code
    expected.extend([(0x20a58,rx),(0x20b1c,0x6000f)])
    assert selected == [("W",a,v) for a,v in expected]
    current = state()
    assert current == (rx,(0x100|code) if stretched else 0,0x6000f)
    if before_arm:
        armed = arm()
    # Controls test the receive selection only. Never send a software
    # reference pulse or drive a backplane output.
    cycles = []
    if src in (36,51):
        report = lifecycle(ticks, board=q)
        assert len(report["runs"]) == 3
        for run in report["runs"]:
            assert run["ops"] == [("W",0x20e20,2),("W",0x20e20,1)]
            cycles += run["ops"]
        assert q.section() == cycles[-2:]
    assert state() == current

    # k1225 sees an idle controller and an empty event queue. These inputs
    # are a fixture, so they say nothing about real reference events.
    q.bus.update({0x201f8:0,0x201a0:1,0x2109c:0,0x210a0:0,0x210a4:0,0x210a8:0})
    q.hook(8844, lambda: 0)
    q.call(1225, q.t, q.status)
    stopped = q.section()
    assert state() == current and not SELECT.intersection(a for a,_ in writes(stopped))
    released = []
    for i,_ in reversed(steps):
        released += routes.apply(i)
        assert not routes.apply(i)
    remain = state()
    assert remain == (0x10000,0x50000|code if stretched else 0,0x6000f)
    expected_release = [(0x20a58,0x10000)]
    if stretched:
        expected_release.append((0x20a60,0x50000|code))
    assert released == [("W",a,v) for a,v in expected_release]

    # Separate, explicit cleanup on the virtual board. The NI table's
    # release actions above deliberately do not clear all selector fields.
    cleared = []
    if stretched:
        h = routes.point(4)
        for field in (1,10,11):
            routes.invoke(h,0x30,field,0,q.status)
        assert not q.section()
        routes.invoke(h,0x18,q.status,0)
        assert q.section() == [("W",0x20a60,0)]
        cleared.append((0x20a60,0))
    routes.restore_field(31,7,0,0x20b1c,15)
    cleared.append((0x20b1c,15))
    assert state() == idle
    for sequence in (setup,armed,selected,cycles,stopped,released):
        assert not PIN.intersection(a for a,_ in writes(sequence))
    assert not PIN.intersection(a for a,_ in cleared)
    result = dict(source=SOURCE[src][0], path=[src]+([63] if stretched else [])+[69,40],
                  selection=compact(expected), tableRelease=compact(expected_release),
                  remainingShadow=list(map(hex, remain)), explicitReset=compact(cleared),
                  cycles=len(cycles)//2, commands=compact(writes(cycles)[:2]))
    return result,(setup,armed,stopped)


def common_writes(baseline):
    """Separate the controller projection from setup not repeated by the Mac.

    NI's virtual k7651 also initializes serial devices, peer paths and
    seven other muxes. The native trial keeps the prepared front end.
    """
    setup, arm, _ = map(writes,baseline)
    serial = {0x20e54,0x20e5c,0x20e60}
    peer = {*range(0x301b0,0x301d0,4),0x30200,*range(0x30230,0x30240,4)}
    other_mux = set(range(0x20b00,0x20b1c,4))
    assert sorted((a,b) for a,b in setup if a in peer) == sorted((a,0) for a in peer)
    assert [(a,b) for a,b in setup if a in other_mux] == [(a,15) for a in sorted(other_mux)]
    assert sum(a in serial for a,_ in setup) == 111
    omitted = serial | peer | other_mux
    control = [(a,b) for a,b in setup if a not in omitted]
    assert len(control)==23 and control[-1]==(0x20b1c,15) and len(arm)==18
    return dict(configuration=compact(control), arm=compact(arm),
                otherSetup=dict(serial=111,peer=len(peer),mux=len(other_mux)))


def compare(directory):
    names, edges, rows = tables(directory)
    check_graph(names, edges, rows)
    resources = sharing(edges, rows)
    ticks = CounterExpert(directory).compile(1000,0.5,"PFI1")
    assert ticks == (9999,5000)
    baseline = None
    cases = []
    for src in SOURCE:
        for stretched in (False,True):
            first = None
            for early in (True,False):
                row, trace = receive(rows, src, stretched, early, ticks)
                if baseline is None:
                    baseline = trace
                assert trace == baseline
                if first is None:
                    first = row
                assert row == first
            cases.append(first)
    return dict(virtual=True, measuredEvents=False, physicalOutputVerified=False,
                resourceManager="simulated", automaticRouteSelection=False,
                sharing=resources, pinWrites=0, cases=cases, orders=["select then arm","arm then select"],
                slots=2, advanceTicks=257, sharedController=common_writes(baseline),
                commandCounts=[len(writes(t)) for t in baseline],
                controllerPhases=["configure","arm","stop"],
                inputTicks=list(ticks), counterCycles=sum(r["cycles"] for r in cases)*2)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python3 tools/trace_tick_paths.py NI_LINUX_DIRECTORY")
    print(json.dumps(compare(Path(sys.argv[1])),sort_keys=True,indent=2))
