"""Replay both verified calibration images in the NI virtual ADC builder and serializer.

Usage: build/scope-venv/bin/python -B tools/trace_trim_session.py build/ni-linux 90
No client, SPI transport or board. Numeric cells stay local and are not printed.
"""
from pathlib import Path
import struct
import sys

import trace_adc_trim as adc
from verify_calibration import NativePair, inspect_pair, validate


def verify(directory, version):
    p = NativePair(version, Path("build"))
    inspect_pair(p, p.run())
    blob = (directory / 'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    for name, rid in zip('AB', p.ids):
        data = validate(p.read(name + '-calibration'), name, rid, version)
        words = [struct.unpack_from('<4I', data, base) for base in (18048, 18144, 18240)]
        assert all(0 <= x <= 1023 for row in words for x in row)
        expected = [(gain, offset, phase, 7) for offset, gain, phase in zip(*words)]
        # Only the cells behind the 3 intercepted numeric attributes change.
        # The range-to-channel choices, descriptor handling and serial bus
        # sequence still come from the NI code under test.
        def lookup(field, index):
            assert field in (90, 91, 92) and 0 <= index < 4
            return struct.unpack_from('<I', data, adc.cell(field, index))[0]
        old = adc.code
        try:
            adc.code = lookup
            model = adc.Trim(blob)
            model.configure()
            rows = [tuple(model.evaluate(k, (1., 1.), 0)) for k in range(4)]
            assert rows == expected
            adc.serializer(rows)
        finally:
            adc.code = old
        print(name, 'all four offset, gain and phase triples matched')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 3:
        sys.exit('Expected NI directory and local session number')
    verify(Path(sys.argv[1]), int(sys.argv[2]))
