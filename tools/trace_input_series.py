"""Replay the event geometry for one explicitly armed fixed-input series.

Uses the locally pinned NI-SCOPE 26.8 Linux code and the Mac segmented
reader test executable. Does not access a card or test physical rearming.
"""
import argparse
import gc
import json
from pathlib import Path

from trace_segmented import MEMORY, controller, positions, walk
from verify_input import verify_series


def replay(paths, executable, all_frames, fixture):
    for path in paths:
        assert path.is_file() and not path.is_symlink()
        assert path.suffix == ('.fixture' if fixture else '.pxinput')
    evidence = []
    report = verify_series(paths, evidence=evidence)
    assert len(paths) == len(evidence)
    return trace_geometry(report, evidence, executable, all_frames, fixture)


def trace_geometry(report, evidence, executable, all_frames, fixture):
    """Replay the geometry extracted from an already checked sequence."""
    rounds = report['rounds']
    assert 1 <= len(rounds) == len(evidence) <= 4
    for row, capture in zip(rounds, evidence):
        refs = row['referenceTicks']
        n = len(refs)
        origin = capture['origin']
        words = capture['words']
        limits = capture['tdc']
        by_tag = {tag: [] for tag in (2, 3, 4, 5, 7)}
        for word in words:
            tag, value = divmod(word, 1 << 61)
            by_tag[tag].append(value)
        assert all(len(v) == n for v in by_tag.values())
        assert by_tag[3] == by_tag[7] == refs
        event_rows = [[0, ref, fine, start, sync, 8*stop]
                      for start, ref, stop, fine, sync in zip(*(by_tag[tag] for tag in (2, 3, 4, 5, 7)))]
        q, ops = controller(n, True, origin, tdc=limits)
        assert len(ops) == 319
        starts = positions(q, n, True, words, event_rows, origin, tdc=limits)
        assert starts == capture['first']
        stats = walk(q, n, True, words, event_rows, starts, executable, all_frames, origin, tdc=limits)
        assert stats['dmaCalls'] == capture['transfers']
        assert stats['splitFrames'] == capture['splits']
        assert not all_frames or stats['dmaCalls'] == stats['fetches']
        row.update(probeVersion=capture['version'], records=n, firstGroups=starts, slotBytes=MEMORY//n,
                   pretriggerCode=origin, tags=[w >> 61 for w in words], **stats)
        del q
        gc.collect()
    report.update(ni='26.8', virtualReplay=True, allFrames=all_frames, simulationFiles=fixture,
                  physicalRearmVerified=False, externalTriggerVerified=False)
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path, help='local pinned NI-SCOPE directory, first argument')
    parser.add_argument('executable', type=Path, help='compiled tests/segmented.cpp')
    parser.add_argument('files', nargs='+', type=Path, help='one to four files starting at series1')
    parser.add_argument('--all', action='store_true', help='replay every k717 fetch')
    parser.add_argument('--fixture', action='store_true', help='accept only the test .fixture files')
    args = parser.parse_args()
    if not __debug__:
        parser.error('enable assertions')
    print(json.dumps(replay(args.files, args.executable.resolve(), args.all, args.fixture), indent=2))
