"""Check source language, coverage and the two shipped manuals without running the app."""
import json
from pathlib import Path
import re
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "Localization"))
import catalog


def invalid_tables():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        for data in [
            '{"Duplicate": "x", "Duplicate": "y"}',
            '{"Blank": ""}',
            '{"Skipped {1}": "y {1}"}',
            '{"More {0}": "y {0} {0}"}',
            '{"Missing {0}": "y"}',
            '{"Extra": "y {0}"}',
        ]:
            (root / "Invalid.json").write_text(data, encoding="utf-8")
            try:
                catalog.load(root)
            except ValueError:
                continue
            raise AssertionError(data)
        (root / "Invalid.json").write_text('{"A {0} {1}": "B {1} {0}"}', encoding="utf-8")
        assert catalog.load(root)["A {0} {1}"] == "B {1} {0}"
        (root / "Conflict.json").write_text('{"A {0} {1}": "C {1} {0}"}', encoding="utf-8")
        try:
            catalog.load(root)
        except ValueError:
            return
        raise AssertionError("Conflicting translations were accepted")


def source_check():
    table = catalog.load(ROOT / "Localization/zh-Hans.lproj")
    literals = set()
    for path in ROOT.rglob("*"):
        if path.suffix not in {".swift", ".py", ".sh", ".plist"}:
            continue
        text = path.read_text(encoding="utf-8")
        assert not re.search(r"[\u3400-\u9fff]", text), f"Move interface copy to a catalog in {path.name}"
        if path.suffix != ".swift" or path.parent.name == "Tests":
            continue
        for match in re.finditer(r'\bL\(\s*("(?:[^"\\]|\\.)*")', text):
            value = json.loads(match[1])
            assert value in table, f"{path.name} has no translation for {value!r}"
            literals.add(value)
    assert literals
    print(f"Localization: {len(table)} catalog entries, {len(literals)} literal keys, English source and valid placeholders")


def manuals():
    def collect(folder):
        files = [folder / "README.md", *sorted((folder / "Docs").glob("*.md"))]
        return {p.relative_to(folder): p.read_text(encoding="utf-8") for p in files}

    english = collect(ROOT / "Manual/en")
    chinese = collect(ROOT)
    assert english.keys() == chinese.keys(), set(english) ^ set(chinese)
    chunks = 0
    for path, en in english.items():
        zh = chinese[path]
        assert en != zh and en.startswith("# ") and zh.startswith("# "), path
        a, b = [re.findall(r"^```[^\n]*\n(.*?)^```[ \t]*$", t, re.MULTILINE | re.DOTALL) for t in (en, zh)]
        assert a == b, f"Code examples differ in {path}"
        chunks += len(a)
    print(f"Guide: {len(english)} pairs of articles and {chunks} matching code examples")


if __name__ == "__main__":
    invalid_tables()
    source_check()
    manuals()
