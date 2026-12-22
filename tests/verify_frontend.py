"""Compare the Mac 5160 plan to the offline NI 26.8 virtual-bus trace."""
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
import tempfile

SOURCE = Path(__file__).with_name("tomic-frontend.json")
EXPECTED = "e88a8e34e5e34d607d242703162e799d17a8a96972c1d470faaad486c71b730a"
NAMES = ("A0", "A1", "B0", "B1")


def main(host):
    data = SOURCE.read_bytes()
    assert sha256(data).hexdigest() == EXPECTED
    table = json.loads(data)
    rows = table["rows"]
    assert len(rows) == len({tuple(row[:5]) for row in rows}) == 102

    def run(*args, valid=True):
        cmd = subprocess.run([host, *args], capture_output=True, timeout=15)
        if not valid:
            assert cmd.returncode == 1 and not cmd.stdout and cmd.stderr
            return
        assert cmd.returncode == 0, cmd.stderr[:240]
        return json.loads(cmd.stdout)

    defaults = run("front-plan")
    assert defaults["productKey"] == table["product"]
    assert defaults["device"] == "1093:c4c4" and defaults["subsystem"] == "1093:76d0"
    assert set(defaults["channels"]) == set(NAMES)
    settings = run("example")
    settings["trigger"]["mode"] = "immediate"
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "settings.json"

        def check(valid=True):
            path.write_text(json.dumps(settings))
            return run("front-plan", path, valid=valid)

        for start in range(0, len(rows), 4):
            active = dict(zip(NAMES, rows[start:start+4]))
            for name in NAMES:
                channel = settings["channels"][name]
                channel["enabled"] = name in active
                if name in active:
                    ohm, span, limit, mhz, ac = active[name][:5]
                    channel.update(impedanceOhm=ohm, rangeVpp=span, offsetV=limit if name[1]=="0" else -limit,
                                   bandwidthMHz=mhz, coupling="AC" if ac else "DC")
            result = check()
            assert set(result["channels"]) == set(active)
            assert not any(result[k] for k in ("applied", "physicalChannelsVerified", "calibrated", "offsetDACResolved"))
            for name, row in active.items():
                setting = result["channels"][name]
                assert setting["requested"] == settings["channels"][name]
                assert setting["maximumAbsOffsetV"] == row[2]
                assert [setting[k] for k in ("couplingID", "rangeID", "bandwidthID", "virtualWord37",
                                               "localLatch", "firstTimerUS")] == row[4:]
        original = settings["channels"]["A0"].copy()
        for invalid in (dict(impedanceOhm=50, rangeVpp=10, offsetV=0), dict(offsetV=100),
                        dict(rangeVpp=0.631), dict(bandwidthMHz=500), dict(coupling="GND"),
                        dict(virtualWord37=0)):
            settings["channels"]["A0"] = dict(original, **invalid)
            check(valid=False)
    print("Tomic front end: 102 offline settings, nominal offsets, both filter bits, latch and timer matched")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: python3 tests/verify_frontend.py PATH_TO_CLI")
    main(Path(sys.argv[1]).resolve())
