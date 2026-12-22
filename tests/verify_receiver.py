"""Replay the receive-only C++ fixture with the independent report decoder."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_trigger import verify_report


def main():
    s, v, t = [list(map(int, sys.stdin.readline().split())) for _ in range(3)]
    mask = 0xffffffff
    event = dict(card='A', registryID='0x123', path=s, control=v, trace=t, verified=True,
                 sharedTriggerVerified=False, busMasterRequested=False, readbackConfirmed=True,
                 positions=[a >> 32 for a in s[8:12]], observedUS=[a & mask for a in s[8:12]],
                 elapsedUS=v[3], registerReads=v[2] & mask, registerWrites=v[2] >> 32,
                 polls=v[7] & mask, stablePosition=v[10])

    def validate():
        assert verify_report(event, 'A', '0x123')['ListenReady'] == 1

    validate()
    for initial, active, expected in [(0, 0, True), (2, 2, True), (2, 0, False), (0, 2, False),
                                      (2, 3, False), (3, 3, False), (2, 0x10108, True),
                                      (2, 0x3c077, True), (2, 0x3c076, True),
                                      (2, 0x3c07e, False), (0, 0x3c077, False)]:
        s[1], s[2], s[3], s[4], s[5] = initial << 32, 0, active, initial << 32, 4 << 32
        if active & 0x3c000 == 0x3c000:
            s[4] = 0x3c076 << 32
        event['readbackConfirmed'] = False
        try:
            validate()
            assert expected
        except ValueError:
            assert not expected
    print('Python trigger: input readback and mismatched transitions checked')


if __name__ == '__main__':
    main()

