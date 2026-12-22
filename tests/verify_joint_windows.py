"""Offline sender and listener receipts. No waveform pages are submitted."""
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_joint_input import GEOMETRY, validate, input_rows


def run(path):
    complete = stopped = 0
    with path.open('rb') as stream:
        sample = json.loads(next(stream))
        for limit, caps in ((100000, (4, 4, 3, 2)), (200000, (4, 4, 4, 3))):
            for n, cap in zip((2, 4, 8, 16), caps):
                for hold in (0, 2500, 5000, 10000, 20000)[:cap+1]:
                    for before, after, _, _ in GEOMETRY:
                        for count in range(n+1):
                            left, right = json.loads(next(stream))
                            for side, words in (('a', left), ('b', right)):
                                sample[side]['words'] = words
                                assert words[7:9] == [before, after]
                            # The minimum read count just selects the success
                            # validator. Only full waveform tests can prove the
                            # physical split count, page integrity and delivery.
                            summaries = [{'physicalReads': 689*n}]*2 if count == n else None
                            info, positions, config, _ = validate(sample, summaries, True)
                            rows = input_rows(sample, config, summaries or [])
                            assert info['count'] == count and info['expired'] == (count<n)
                            assert info.get('target', 2) == n
                            assert info['edgeWaitLimitUS'] == limit and info['listenerLimitUS'] == limit+60000
                            assert info['edgePollIntervalUS'] == limit//80
                            assert info.get('holdoffUS', 0) == hold
                            for row in rows:
                                assert row['JointDeadlineUS'] == limit and row['JointInputCount'] == count
                                assert row['JointMaster'] == int(count == n)
                                assert row['JointPages'] == (53*n if count == n else 0)
                            if count<n:
                                assert limit <= info['waitUS'] < limit+10000
                                assert info['masterWindowsUS'] == [[0, 0], [0, 0]]
                                assert info['eventBytes'] == [0, 0] and positions == ([], [])
                                stopped += 1
                            else:
                                assert info['waitUS'] < limit and info['transferOrder'] == ['B', 'A']
                                assert info['eventBytes'] == [40*n, 32*n]
                                assert all(len(card) == n for card in positions)
                                assert info['equalSpacing']
                                complete += 1
        assert not stream.read(1)
    assert (complete, stopped) == (144, 976)
    print('Checked both receipts, intervals and limits for', complete, 'full and', stopped, 'incomplete plans')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        sys.exit('expected the simulated paired wait receipts with assertions enabled')
    run(Path(sys.argv[1]))
