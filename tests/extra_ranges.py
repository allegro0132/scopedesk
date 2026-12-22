"""Exercise every capture layer with 2 and 5 Vpp on the virtual second card.

Run after edge_capture.sh and full_capture.sh with their binary directory.
Each pass has a private destination. No user client or device is opened.
"""
from pathlib import Path
import subprocess
import sys
import tempfile


def run(*args):
    subprocess.run(args, check=True)


def check(out, span):
    with tempfile.TemporaryDirectory(dir=out) as path:
        folder = Path(path)
        run(out / 'tomic_readback', folder / 'actualtrim.fixture')
        run(out / 'analog', folder / 'analog.fixture', folder / 'compensated.fixture', span)
        run(out / 'edge_dma', folder / 'edge.bin', span)
        run(out / 'check-packet', folder, span)
        run(sys.executable, '-B', 'tests/verify_edge_record.py', folder, span)
        run(out / 'edge-wire', folder / 'wire.bin', span)
        run(out / 'check-full', folder, span)
        run(sys.executable, '-B', 'tests/verify_full_analog.py', folder)
        print('Passed both short and full-rate records with B at', span, 'mVpp', flush=True)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        sys.exit('Usage: python3 -B tests/extra_ranges.py FIXTURE_BINARIES')
    for mv in ('2000', '5000'):
        check(Path(sys.argv[1]), mv)
