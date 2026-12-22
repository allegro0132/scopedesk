"""Read-only 5160 logical field sums. A match never authorizes calibration."""
from dataclasses import dataclass

if __package__:
    from .calibration_map import LOGICAL_BYTES, SECTIONS
else:
    from calibration_map import LOGICAL_BYTES, SECTIONS


@dataclass(frozen=True)
class Area:
    name: str
    word: int
    start: int
    end: int
    fields: int

    @property
    def size(self):
        return self.end - self.start


# These are indices into the virtual NI runtime's field image. The six
# independent 16-bit sums each omit their own checksum and any padding.
AREAS = (
    Area("Factory1", SECTIONS[0], 4, 123, 37),
    Area("Factory2", SECTIONS[1], 128, 160, 8),
    Area("ExtCal1", SECTIONS[2], 260, 358, 29),
    Area("ExtCal2", SECTIONS[3], 388, 7816, 1857),
    Area("SelfCal1", SECTIONS[4], 7824, 7906, 26),
    Area("SelfCal2", SECTIONS[5], 8040, LOGICAL_BYTES, 5158),
)


@dataclass(frozen=True)
class Comparison:
    name: str
    matches: bool
    constant: bool


def compare(raw: bytes):
    """Compare only the typed field sums. Never infer units or validity.

    This accepts an immutable in-memory image only. No transport, patching,
    readback or file-writing operations are provided.
    """
    if type(raw) is not bytes or len(raw) != LOGICAL_BYTES:
        raise ValueError("expected a complete 0x7000-byte logical image")
    report = []
    for area in AREAS:
        data = raw[area.start:area.end]
        word = int.from_bytes(raw[area.word:area.word + 2], "little")
        report.append(Comparison(area.name, (sum(data) & 0xffff) == word,
                                 data.count(data[0]) == len(data)))
    return tuple(report)
