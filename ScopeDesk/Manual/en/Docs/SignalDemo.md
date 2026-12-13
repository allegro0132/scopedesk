# PWM, NRZ, and audio test signals

Load the PWM or NRZ example from simulation, then click Single or Run. Defaults are 1 MS/s and 8192 samples per frame. Both sources are synthesized in software and work without a card.

| Example | Frequency | Peak | Offset | Peak noise |
| --- | --- | ---: | ---: | ---: |
| PWM modulation | 10 kHz carrier | 3.3 V | 0 V | 0 V |
| NRZ · PRBS7 | 25 kbit/s | 1.65 V | 1.65 V | 0.04 V |

At other sample rates, the PWM carrier defaults to `rateHz / 100` and NRZ bit rate to `rateHz / 40`. Override individual parameters as needed. Each 360° of `phaseDeg` corresponds to one carrier or bit period. Positive values advance the waveform and negative values delay it.

## Load through MCP

Pass any one of these argument objects to `scope_open`. Signal parameters apply to A0. Reuse the returned `frameId` for analysis. Simulation `first` is an absolute zero-based index. Analysis ranges are local to the opened frame.

```json
{"source":"demo","shape":"pwm","rateHz":1000000,"frequencyHz":10000,"duty":0.5,"count":8192}
```

```json
{"source":"demo","shape":"nrz","rateHz":1000000,"frequencyHz":25000,"noiseV":0.04,"seed":5160,"count":8192}
```

```json
{"source":"demo","shape":"audio","rateHz":48000,"frequencyHz":1000,"noiseV":0.0001,"seed":5160,"count":32768}
```

## Audio test tone

Choose **Examples > Audio Test Tone · Harmonics and Noise**. This example uses 48 kS/s and 32768 samples per channel. A0 has a 1 V peak fundamental plus 1% H2, 0.5% H3, and uniform noise of 100 µV peak. A1 is a pure 0.7 V peak sine leading by 60°. For a separately configured `audio` signal, the default fundamental is the lower of 1 kHz and the sample rate divided by 48. The third harmonic must stay below Nyquist. See [single-tone audio analysis](Audio.md).

## PWM

As for a regular pulse, low is `offsetV` and high is `offsetV + amplitudeV`. Carrier period is fixed and pulse width updates once per cycle. Center duty `duty` must lie strictly between 0 and 1. For center d, the duty of carrier cycle k is

`dₖ = d + 0.6 × min(d, 1−d) × sin(2πk/32)`.

Default modulation frequency is 312.5 Hz, period 3.2 ms. High times on carrier cycles 0, 8, 16, and 24 are 50, 80, 50, and 20 samples. The default frame begins high and contains 80 complete rising-edge-to-rising-edge cycles. The carrier must stay below half the sample rate. Narrow high or low levels can fall between samples. Allow more samples per pulse for width measurements.

## NRZ

A unit interval (UI) is `1 / frequencyHz` seconds. Defaults give 40 µs and 40 samples per UI. At least 4 samples/UI are required. Use at least 20 to inspect edges, ringing, and jitter.

- Nominal 0 and 1 levels are `offsetV − amplitudeV` and `offsetV + amplitudeV`, default 0 V and 3.3 V.
- PRBS7 uses a seven-stage shift register with polynomial `x⁷+x⁶+1`, initialized to all ones. Output the most significant bit and shift the XOR of the top two bits into the least significant position. A 127-bit cycle contains 64 ones and 63 zeros. See [AMD XAPP884, Table 3](https://docs.amd.com/api/khub/documents/gYlAK_4raq3aAZ_rFGSPmQ/content#page=2) for the polynomial. The specified initial state, polarity, and bit order make the example reproducible.
- Equal adjacent bits hold their level. Transitions use a smooth cubic curve with about 0.20 UI for a 10%–90% rise or fall. Two cycles of damped ringing follow, bounded by 6% of `amplitudeV`. Actual extrema can extend beyond nominal levels.
- Each edge shifts by `0.02 sin(2π × 11k/127)` UI from the ideal boundary at bit index k. Default peak shift is 0.8 µs. The deterministic shifts remain visible with noise off.

## Continuous acquisition and averaging

The simulator computes each value from its absolute sample index. With fixed parameters and seed, that sample is identical in a single load, paged read, Run, and Roll. Each load can contain up to 2 million points.

`noiseV` sets the peak of extra uniform noise. `seed` affects the noise sequence only. Averaging changes the seed at the same position while preserving modulation, pattern, edges, jitter, and ringing. Inspect the NRZ eye first with zero noise, then restore 0.04 V and compare single capture with an eight-frame average. Synthetic waveforms test algorithms and displays. They cannot establish real-link BER or compliance.

`bash ScopeDesk/test.sh` runs offline checks of modulation period, all 127 nonzero PRBS7 states, edge and jitter ranges, negative phase, large indices, slicing, and noise averaging.
