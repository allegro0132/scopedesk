"""Optional FFT check against an existing same-point PCIe clock recording.

The Swift test emits just its corrected holdouts to a private temporary folder.
Read the raw DMA independently, recover trigger origins and compare the woven
spectra. No fixture from another binding may supply the original samples.
"""
import argparse
import json
import math
from pathlib import Path
import subprocess
import tempfile

import numpy as np

from tools import verify_interleave as fft
from tools import verify_paired

WIDTH = 1 << 20


def verify(model, original):
    note = json.loads(original.with_name("paired-probes.json").read_bytes())
    fft.require(note.get("command") == "desk-p6139b-pair" and note.get("round") == 2 and
                note.get("declaredWiring") == "same-a0-b1-10x" and "oscillator" not in note,
                "expected an archived same-point external clock")
    payload = []
    with original.open("rb") as stream:
        doc = verify_paired.header(stream.read(verify_paired.HEADER), burst=True)
        stream.seek(0)
        info = verify_paired.verify(stream, retain=payload)
    fft.require(len(payload) == 8 and info["jointPass"] == note["round"] and
                info["registryIDs"] == note["registryIDs"] and doc["source"]["bindings"] == note["bindings"] and
                info["referenceTicks"] == note["referenceTicks"], "paired recording metadata")
    origins = list(fft.geometry(doc, info))
    with tempfile.TemporaryDirectory(prefix="ScopeDesk-check-") as folder:
        root = Path(folder)
        subprocess.run([model, "--paired-tone", original, root], check=True)
        rows = json.loads((root / "observations.json").read_bytes())
        fft.require(len(rows) == len(origins) == 4, "expected four complete segments")
        results = []
        for i, (row, (group, _, ticks)) in enumerate(zip(rows, origins)):
            geometry = ((ticks - origins[0][2]) * 8 - group) * 800
            fft.require(row["segment"] == i + 1 and row["geometryPS"] == geometry and
                        row["inputSHA256"] == doc["summaries"][1]["dataSHA256"][i],
                        "wrong segment, clock origin or ADC data")
            hz = row["measuredHz"]
            period = 1e12 / hz
            fft.require(abs(hz / 1e8 - 1) < .025 and
                        abs(math.remainder(row["arrayLagPS"] + geometry, period) -
                            row["normalizedLagPS"]) < 1e-6, "wrong frequency or phase branch")
            raw = fft.weave(payload[i], payload[i + 4])
            original_windows, corrected_windows = [], []
            # Windows 1 and 3 (zero based) are excluded from the Swift fit.
            # Each holds exactly sixteen entire FFT blocks after the FIR margins.
            for j in (1, 3):
                start = len(raw) * (2 * j + 1) // 8 - WIDTH // 2
                waveform = np.fromfile(root / f"s{i}-w{j}.f32", dtype="<f4")
                fft.require(waveform.size == WIDTH * 2 and np.all(np.isfinite(waveform)),
                            "incomplete corrected window")
                original_windows.append(raw[start:start + WIDTH])
                corrected_windows.append(waveform.reshape(WIDTH, 2))
            before = fft.spectrum(np.concatenate(original_windows), hz)
            after = fft.spectrum(np.concatenate(corrected_windows), hz)
            # Here a positive value denotes later arrival at the listener.
            lag = -before["phaseDeg"] * period / 360
            residual = -after["phaseDeg"] * period / 360
            image = [a - b for a, b in zip(before["imageDBc"], after["imageDBc"])]
            fft.require(abs(math.remainder(lag - row["arrayLagPS"], period)) < 20 and
                        abs(residual) < 20 and min(image) > 0, "independent holdout spectrum")
            results.append(dict(segment=i + 1, before=before, after=after, imageReductionDB=image,
                                residualLagPS=residual, holdoutLagPS=math.remainder(lag + geometry, period)))
        return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("original", type=Path)
    args = parser.parse_args()
    print("Independent held-out FFT", json.dumps(verify(args.model, args.original), allow_nan=False))
