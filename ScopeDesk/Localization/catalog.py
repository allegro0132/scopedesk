"""Validate the translators' tables and bundle them into every executable.

ScopeDesk's standalone stdio server can be copied without its app bundle. A
generated Swift string also keeps CLI and small test binaries independent of
the working directory and prevents accidental translation of protocol fields.
"""
from collections import Counter
import json
from pathlib import Path
import re
import sys
import tempfile


def unique(items):
    result = {}
    for key, value in items:
        if key in result:
            raise ValueError(f"Repeated translation key {key!r}")
        result[key] = value
    return result


def tokens(value):
    return Counter(int(n) for n in re.findall(r"\{([0-9]+)\}", value))


def load(folder):
    translations = {}
    origins = {}
    for path in sorted(folder.glob("*.json")):
        values = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique)
        for key, value in values.items():
            if not key or not isinstance(value, str) or not value:
                raise ValueError(f"{path.name}: missing translation of {key!r}")
            positions = tokens(key)
            if positions != tokens(value) or set(positions) != set(range(len(positions))):
                raise ValueError(f"{path.name}: invalid placeholders for {key!r} -> {value!r}")
            if path.stem == "Driver":
                # These legacy errors arrive already formatted in Chinese.
                if re.findall(r"\{(\d+)\}", value) != [str(i) for i in range(len(positions))]:
                    raise ValueError(f"Driver message must capture each argument once in order: {value!r}")
                key = "driver." + key
            if key in translations and value != translations[key]:
                raise ValueError(f"{path.name} conflicts with {origins[key]} for {key!r}")
            translations[key] = value
            origins[key] = path.name
    if not translations:
        raise ValueError(f"No translations in {folder}")
    return translations


def generate(destination):
    catalog = load(Path(__file__).parent / 'zh-Hans.lproj')
    data = json.dumps(catalog, ensure_ascii=True, sort_keys=True, separators=(',', ':'))
    if '"###' in data or '\\###(' in data:
        raise ValueError("Invalid raw string delimiter in translation")
    source = ('// Generated from the ScopeDesk localization resources. Do not edit.\n'
              'enum ScopeCatalog {\n    static let chineseJSON = ###"' + data + '"###\n}\n')
    if destination.exists() and destination.read_text(encoding="utf-8") == source:
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=destination.parent, delete=False) as tmp:
        tmp.write(source)
    Path(tmp.name).replace(destination)


if __name__ == "__main__":
    generate(Path(sys.argv[1]))
