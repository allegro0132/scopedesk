"""Offline composition of a Tomic analog reference and a PXI_Trig0 export.

Runs the pinned NI module against virtual register files for both roles.
The reference setup and shadow fields belong to the NI module. Commit order
is an explicit experimental variable here. No device or user client is opened.
"""
import argparse
import json
from pathlib import Path

from trace_edge_path import Analog
from trace_routes import tables
from trace_sync import routing


def commit(trial, fields, first):
    q = trial.q
    touched = {}
    for field, value in fields:
        i = field & 0x7ffffff
        assert i in (2, 6, 31)
        h = q.cross + 8 + 40*i
        assert q.g(h+8) >> 32 == i
        q.call(trial.syms[q.g(q.g(h)+0x30)], h, field >> 27, value, q.status)
        touched[i] = h
    assert not q.section()  # setting a shadow must not produce any I/O
    for i in sorted(touched, key=lambda k: k != first):
        h = touched[i]
        q.call(trial.syms[q.g(q.g(h)+0x18)], h, q.status, 0)
    return q.section()


def sender(directory, channel, rising, first):
    trial = Analog(directory)
    trial.rising = rising
    trial.input(0, True, 32770)
    trial.input(1, True, 32771)
    trial.input(channel, True, 26057 if rising else 38999)
    trial.levels(channel, rising, 1905, 2117)
    trial.reference()
    q = trial.q

    def shadows():
        return [q.g(q.cross+8+40*i+16, 4) for i in (6, 2, 31)]

    assert shadows() == [0, 0x200148, 0x6000f]
    select = trial.rows[9][2][40, 0]
    assert [(f & 0x7ffffff, f >> 27, v) for f, v in select] == [
        (6, 1, 34), (6, 3, 1), (2, 11, 1), (2, 14, 1), (6, 4, 1), (6, 6, 4)]
    install = commit(trial, select, first)
    wanted = [('W', 0x20a58, 0x640148), ('W', 0x20a10, 0x2322)]
    assert install == (wanted if first == 2 else wanted[::-1])
    assert shadows() == [0x2322, 0x640148, 0x6000f]
    assert commit(trial, select, first) == []
    # Exercise a local threshold crossing with the export still selected.
    # No software reference is requested, and no virtual edge is injected.
    trial.input(channel, True, 38999 if rising else 26057)
    assert shadows() == [0x2322, 0x640148, 0x6000f]
    disable = commit(trial, trial.rows[9][1], 6)
    assert disable == [('W', 0x20a10, 0x2022)]
    assert shadows() == [0x2022, 0x640148, 0x6000f]
    assert not trial.rows[25][1]
    drop = commit(trial, trial.rows[20][1], 2)
    assert drop == [('W', 0x20a58, 0x440000)]
    # The NI releases leave selectors installed. Model explicit neutral
    # assignments with the NI field writers and report them separately.
    assert shadows() == [0x2022, 0x440000, 0x6000f]
    neutral = commit(trial, [(f, 0) for f, _ in select], 6)
    assert neutral == [('W', 0x20a10, 0), ('W', 0x20a58, 0)]
    assert shadows() == [0, 0, 0x6000f]
    trial.restore()
    trial.input(0, False, 32768)
    trial.input(1, False, 32768)
    return dict(install=install, release=disable+drop, neutralSimulation=neutral,
                finalMuxShadow=shadows()[2])


def verify(directory):
    names, edges, rows = tables(directory)
    assert names['PXI_Trig0'] == 2
    assert {(a,b,k) for a,b,_,k in edges}.issuperset({
        (41,43,0), (37,69,20), (69,40,25), (40,2,9), (2,69,20)})
    receiver = routing(rows, False, 1, 1)
    assert receiver['writes'] == [('W', 0x20a58, 0x10108), ('W', 0x20b1c, 0x6000f)]
    assert not receiver['pulse'] and not receiver['disable']
    orders = {}
    for first in (2, 6):
        paths = [sender(directory, i, rising, first) for i in range(2) for rising in (True, False)]
        assert paths[1:] == paths[:1]*3
        orders['routeFirst' if first == 2 else 'outputFirst'] = paths[0]
    return dict(virtual=True, measuredEdges=0, signalPropagationVerified=False,
                sharedAnalogHardwareVerified=False, comparisons=8,
                receiver=receiver['writes'], sender=orders)


if __name__ == '__main__':
    if not __debug__:
        raise SystemExit('Requires Python assertions')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    print(json.dumps(verify(parser.parse_args().directory), indent=2, sort_keys=True))
