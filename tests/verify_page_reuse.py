"""Compare complete Buffer recordings through pipes, without temporary captures."""
import argparse
from hashlib import sha256
from pathlib import Path
import subprocess


def fingerprint(exe, option):
    args = [str(exe), "-", *([option] if option else [])]
    process = subprocess.Popen(args, stdout=subprocess.PIPE)
    digest = sha256()
    size = 0
    with process:
        while block := process.stdout.read(1 << 19):
            size += len(block)
            digest.update(block)
    pages = 424 if option == "--again" else 212
    if process.returncode or not pages*500864 < size < pages*500864+(1 << 20):
        raise ValueError(f"missing page data from {exe.name}, status {process.returncode}, length {size}")
    return size, digest.hexdigest()


def compare(one, pooled, options):
    total = 0
    for option in options:
        original = fingerprint(one, option)
        candidate = fingerprint(pooled, option)
        if original != candidate:
            raise ValueError(f"DMA output mismatch for {option!r} {original} {candidate}")
        print("Buffer", option or "default", *candidate, flush=True)
        total += original[0]
    print(len(options), "Buffer transports identical,", total, "bytes per implementation")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ordinary", type=Path)
    parser.add_argument("pooled", type=Path)
    parser.add_argument("--all", action="store_true", help="Also check every alternate manual input case")
    args = parser.parse_args()
    choices = ["", "--mixed", "--again"]
    if args.all:
        choices.extend(["--50mv", "--small", "--positions", "--wide", "--returns", "--load", "--coupling"])
    compare(args.ordinary.resolve(strict=True), args.pooled.resolve(strict=True), choices)
