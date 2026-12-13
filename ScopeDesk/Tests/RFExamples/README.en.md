# ScopeDesk RF experiments

[简体中文](README.md)

These recordings come from the offline simulator. You can explore them on a Mac without a PXIe card. Extract the files, then press ⌘O in ScopeDesk to open a snapshot.

## 1. Recover 16-QAM from a real IF

1. Open `IF.scope` and inspect the signal near 1 MHz in Analyzer. The record contains 163,840 samples at 4 MS/s. This example assumes a 50 Ω load.
2. Click **DDC → VSA**. A 1 MHz local oscillator, 300 kHz two-sided bandwidth and decimation by four yield 40,941 I/Q pairs. The first filter center maps to input sample 40. Each subsequent pair advances by four input samples.
3. Select 16-QAM at 100,000 symbols/s with a root-raised-cosine matched filter, 0.35 roll-off and a span of 12 symbols. Expect 4,079 symbols, a carrier offset near +420 Hz, RMS EVM of about 0.287% and MER of about 50.84 dB. Click **Peak** to find the largest error, then **Locate input** to inspect the source samples.
4. To go directly to the constellation, open `VSA.scope`. This file retains the complex samples, analysis settings and source mapping. To return to the original IF in the workbench, start the conversion from `IF.scope`.

`VSA.json` contains a summary. `Symbols.csv` contains the measured values, decisions, ideal points, errors and source positions for every symbol. Low EVM indicates that the samples are close to their constellation decisions. Verifying the bit sequence requires a separate reference.

## 2. Exchange I/Q data

Keep `Baseband.sigmf-meta` and `Baseband.sigmf-data` together, then open the metadata file. The data type is `cf64_le`. Each pair contains a little-endian double for I followed by Q. The frequency origin is 1 MHz and the complex sample rate is 1 MS/s. Enter the modulation parameters from the first experiment to reproduce the symbol analysis.

## 3. Inspect band power in zero span

Open `ZeroSpan.scope`. This separate three-carrier and sweep example shows two rises in power inside the 350–410 kHz band. The analysis uses a 4,096-point Hann window with 50% overlap. Each of the 79 segments covers 1.024 ms and adjacent starts are 512 µs apart. Select a segment and go to its time view. Compare the linear power, RMS, dBm and source positions with `ZeroSpan.csv`.

## Verify over MCP

Start the local stdio server `scopedesk-mcp` with `--root` and the absolute path to this directory. Add `--language en` to request English tool descriptions. File names in calls are relative to the directory.

```json
{"name":"scope_open","arguments":{"source":"file","file":"IF.scope"}}
```

Pass the returned `analysis.name` and `analysis.arguments` to `tools/call` for DDC. Reuse the new frame's `analysis` to run VSA. Read `reliable`, `warnings`, `evmRMSPercent` and `peakEVM` first. Request raw samples in pages only when needed.

The measurements check software behavior. For physical signals, independently verify the clock, synchronization, gain, impedance and probe calibration.
