"""Logical Tomic calibration keys for offline comparison with NI-SCOPE.

The integers below index a model in memory. No EEPROM transport, calibration
values or code-to-voltage conversion are provided by this module.
"""
from dataclasses import dataclass
from hashlib import sha256
from itertools import product
from typing import NamedTuple
import json

# NI public coupling numbers. These differ from the serial control bits.
DC, AC = 10050, 10045
HIGH_Z = 1_000_000
RANGES_MV = (50, 100, 200, 500, 631, 1000, 2000, 5000, 10000, 20000, 50000)
# 631 is an internal calibration point. It is not a selectable input range.
HIGH_BANDS = (20, 175, 300)
LOW_BANDS = (20, 175, 500)
LOGICAL_BYTES = 0x7000
SECTIONS = (0, 123, 256, 384, 7820, 8036)
# NI field IDs and typed access tags, independent of position in the map.
FIELD_TAGS = {11: 1, 12: 7, 13: 7, 130: 1, 131: 7, 133: 1, 134: 7, 135: 4}


class Key(NamedTuple):
    field: int
    channel: int
    mode: int = -1
    ohm: int = 0
    coupling: int = 0
    bandwidth_mhz: int = 0
    range_mv: int = 0


@dataclass(frozen=True)
class Entry:
    key: Key
    offset: int
    tag: int


def layout(two_channel=True):
    """Return exactly the selected typed scalars in logical address order."""
    if type(two_channel) is not bool:
        raise ValueError("explicit model flag required")
    paths = ([(0, c) for c in range(4)] + [(8 + c, c) for c in range(4)]
             + [(4, 0), (4, 1 if two_channel else 2)])

    def block(start, field, ohm, ranges):
        bands, couplings = ((HIGH_BANDS, (DC,)) if ohm == HIGH_Z
                            else (LOW_BANDS, (DC, AC)))
        axes = product(paths, bands, couplings, ranges)
        for i, ((mode, channel), band, coupling, mv) in enumerate(axes):
            key = Key(field, channel, mode, ohm, coupling, band, mv)
            yield Entry(key, start + i * 4, FIELD_TAGS[field])

    for base, field, size in [(740, 130, 11), (2060, 131, 11),
                              (3380, 133, 6), (4100, 134, 6)]:
        yield from block(base, field, HIGH_Z, RANGES_MV[:size])
    for base, field in [(8256, 11), (10176, 12), (12096, 13)]:
        yield from block(base, field, 50, RANGES_MV[:8])
    for base, field in [(14016, 11), (15336, 12), (16656, 13)]:
        yield from block(base, field, HIGH_Z, RANGES_MV)
    for channel in range(4):
        yield Entry(Key(135, channel), 18304 + 4 * channel, FIELD_TAGS[135])


def summarize(entries):
    rows = [[e.offset, e.tag, *e.key] for e in entries]
    digest = sha256(json.dumps(rows, separators=(",", ":")).encode()).hexdigest()
    return dict(scalars=len(rows), sha256=digest)


def verify(entries, two_channel=True):
    """Fail closed on a wrong model, duplicate, truncation, extra or retag."""
    expected = list(layout(two_channel))
    if len(entries) != len(expected):
        raise ValueError("unexpected number of typed fields")
    for i, (value, wanted) in enumerate(zip(entries, expected)):
        if (type(value) is not Entry or type(value.key) is not Key
                or any(type(x) is not int for x in (value.offset, value.tag, *value.key))
                or value != wanted):
            raise ValueError(f"unexpected key, address or type at entry {i}")
    return summarize(entries)


def trim_cell(mode, field, adc):
    """Byte offset of a converter adjustment in the two-input numeric image."""
    if (type(mode) is not int or mode not in (0, 4, 8, 10) or
            type(field) is not int or field not in (90, 91, 92) or
            type(adc) is not int or not 0 <= adc < 4):
        raise ValueError("unknown ADC adjustment key")
    # Modes 9 and 11 have no physical path on a two-input card.
    return {8: 17984, 10: 18016, 4: 18048, 0: 18064}[mode] + 96*(field-90) + 4*adc


def control_keys():
    """Return the 128 control keys in the two numeric blocks."""
    for adc in range(4):
        for ohm, first, count in [(50,0,8), (HIGH_Z,8,11)]:
            for i,mv in enumerate(RANGES_MV[:count]):
                yield (114, 388 + 4*(adc*19+first+i), 7,
                       {0xb0:adc, 0x40:float(ohm), 0x58:mv/1000})
    for channel in range(4):
        for i,v in enumerate([0.05,2.,20.]):
            yield (7,692+4*(channel*3+i),1,{0x38:channel,0x58:v})
        for i,edge in enumerate([10171,10280]):
            yield (1,8048+4*(channel*2+i),7,{0x38:channel,0x70:edge})
            for j,threshold in enumerate([10469,10470]):
                for kind in [0,1]:
                    yield (10,8128+4*(16*kind+8*j+2*channel+i),7 if kind else 1,
                           {0x38:channel,0x68:kind,0x70:edge,0x78:threshold})
