# Single-carrier modulation and constellation measurements

Use [I/Q signals](IQ.md) with the same timebase and units, interpreted as `I + jQ`. Counterclockwise rotation means positive frequency offset. Select a continuous steady payload and specify the modulation and known symbol rate. Aim for at least 512 symbols, or several thousand for higher-order QAM or noisy input. Check `reliable` and `warnings` before interpreting the metrics.

The nearest ideal constellation point serves as the reference. ScopeDesk has no transmitter data or training sequence. An incorrect symbol can land on another ideal point. Low EVM cannot establish correct bits, modulation format, or compliance with a communications standard.

## Inspect a constellation

1. Choose **Examples > RF and Vector > 16-QAM · 1 MHz IF**. Click DDC → VSA. The example uses 100,000 symbols/s with a root-raised-cosine matched filter at roll-off 0.35. On the first default page expect about 4079 decisions, +420 Hz carrier offset, 0.29% RMS EVM, and 50.8 dB MER. These values come from a synthetic signal.
2. Switch between Constellation and Error. The constellation compares received and reference points. Error shows the deviation of corrected samples from their ideals. Plot EVM, magnitude error, or phase error. Use Peak to find the largest absolute error in the current trend. Inspect the waveform in **Time** or use **Locate** to see the input.
3. For [SigMF](SigMF.md) or other synchronized I/Q, first check channel order, symbol rate, and pulse shaping. If synchronization needs review, inspect offset, timing, valid symbol count, and selection. Exclude idle gaps and long repeats. The six baseband examples illustrate different decision regions.
4. CSV records symbol index, decision, ideal coordinates, errors, and source location. In `scope_vsa`, request a summary and peak locations, then page nearby symbols and original samples. See [MCP examples](MCP.md#rf-spectrum-and-vector-analysis).

## Parameters and symbol locations

| Parameter | Setting |
| --- | --- |
| `modulation` | Default `qpsk`. Also `bpsk`, `psk8`, `qam16`, `qam64`, and `qam256`. |
| `symbolRateHz` | Default 100000 symbols/s. Samples per symbol `SPS = Fs/Rs` for sample rate Fs and symbol rate Rs. Fractional values from 2…4096 are supported. |
| `timingOffsetSamples` | Decision time in samples from the selection start, including fractions, `0 ≤ offset < SPS`. Omit for automatic timing. |
| `frequencyOffsetHz` | Signed input carrier offset with magnitude below Fs/2. Correct by this value or omit for automatic estimation. |
| `phaseOffsetDeg` | Carrier phase in degrees at the selection start, reduced modulo 360°. Omit for automatic estimation. |
| `gain` | Positive amplitude factor mapping normalized points to received symbols. Defaults to automatic fitting. With matched filtering it refers to the filter output. |
| `rrcRollOff` | Omit for no filter. Set 0…1 for root-raised-cosine receive filtering. Zero means a truncated sinc. Match the transmitter's pulse shaping and roll-off. |
| `rrcSpan` | Total receive filter span in symbols, default 10, even values 4…32. |
| `maxSymbols` | Default 65536, range 16…262144. For longer inputs, analyze the beginning of the selection with the boundary samples needed for timing and filtering. |

At 1 MS/s and 100 ksym/s, each symbol spans 10 samples. Rectangular symbols covering samples 0…9 have centers at 4.5, 14.5, 24.5, and so on. Starting the selection at page sample 100 makes the first `sample` 104.5. The report's `firstSample` and every symbol's `sample` refer to the current input page. `index` is the zero-based decision number. `samplesUsed` includes boundary samples. `symbolCount` counts actual decisions only.

## Constellations and errors

All ideal constellations have unit mean energy under equal probabilities. `decision` is a zero-based geometric index. It implies no Gray coding, bit order, or framing.

- BPSK starts on the positive real axis, QPSK at 45°, and 8PSK at 0°. Numbering runs counterclockwise.
- Square QAM orders rows by increasing Q and columns by increasing I. Each axis uses odd levels symmetric about 0. Divide by √10, √42, or √170 for 16-, 64-, or 256-QAM respectively.
- `i` and `q` give the normalized measured symbol z. `idealI` and `idealQ` give its decision point d. `uniqueDecisions` counts the different points used.

The report uses [Keysight Reference RMS normalization](https://helpfiles.keysight.com/csg/89600B/Webhelp/Subsystems/digdemod/content/dlg_digdemod_comp_evmnormref.htm). Let `D = √mean(|d|²)`, reported as `referenceRMS`. Unequal populations in finite QAM records can make D differ from 1. Before comparing instruments, check reference level, filters, selected symbols, and automatic corrections.

| Reading | Calculation |
| --- | --- |
| `evmPercent` | `100 × abs(z − d) / D` per symbol. The report gives `evmRMSPercent` and `evmPeakPercent`. |
| `merDB` | `10 log₁₀(Σ abs(d)² / Σ abs(z − d)²)`, equivalent to `−20 log₁₀(EVM_RMS / 100)`. Omitted for zero error. |
| `magnitudeErrorPercent` | `100 × (abs(z) − abs(d)) / D` per symbol. The report gives `magnitudeErrorRMSPercent` and absolute peak `magnitudeErrorPeakPercent`. |
| `phaseErrorDeg` | Shortest signed angle of z relative to d, in degrees. Zero-amplitude symbols have no phase. Remaining points give `phaseErrorRMSDeg` and absolute peak `phaseErrorPeakDeg`. |

With fixed compensation, scaling all points inward by 5% at unchanged angles gives 5% magnitude error RMS, 5% EVM, and about 26.02 dB MER. Automatic gain would absorb the common amplitude change. See the [EVM normalization equations](https://www.mathworks.com/help/comm/ref/comm.evm-system-object.html) and [MER equation](https://www.mathworks.com/help/comm/ref/comm.mer-system-object.html).

## Synchronization and matched filtering

1. For rotational symmetry order M, search the spectrum of the Mth power of the complex input. Refine the peak and remove coarse offset. Use M = 2 for BPSK, 8 for 8PSK, and 4 for QPSK or square QAM. Automatic search works best below `Rs/(2M)` in absolute offset. Larger offsets can fold to a wrong estimate. Enter a known large offset manually. See [Mth-power carrier estimation](https://www.mathworks.com/help/comm/ref/comm.coarsefrequencycompensator-system-object.html).
2. The optional RRC filter has unit energy and `2 × round(rrcSpan × SPS / 2) + 1` taps. Complex overlap-save convolution compensates symmetric filter delay in timestamps. At each end discard half the filter length rounded down, then 12 more samples for fractional interpolation support. Finite length introduces some residual intersymbol interference. See [root-raised-cosine filters and cascades](https://www.mathworks.com/help/signal/ref/rcosdesign.html).
3. Edge-energy periodicity locates the eye center for rectangular signals. For shaped or weakly periodic signals, search for timing with a small normalized fourth moment and refine by decision error. Interpolation is linear on raw samples and Lanczos after matched filtering. Both interpolation and filtering change noise bandwidth.
4. Refine residual frequency offset on the symbol sequence. Iterate with nearest points to fit common gain, phase, and phase slope. Manual corrections stay fixed. Automatic phase is ambiguous by multiples of `360°/M` and uses the equivalent angle centered on 0°. Absolute numbering requires known phase or an independent training sequence. See [carrier phase ambiguity](https://www.mathworks.com/help/comm/ref/comm.carriersynchronizer-system-object.html).

## Reliability and limits

- With no signal or fewer than 16 complete symbols, settings, sample information, and warnings remain. Fewer than 64 symbols, insufficient coverage, highly correlated neighbors, weak timing evidence, or suspected offset folding mark a report unreliable. Constant preambles or periodic test data can trigger conservative warnings. Recheck with varied payload.
- A symbol rate set too high can read the same symbol repeatedly. Setting 500 ksym/s on 100 ksym/s rectangular QPSK can repeat each symbol 5 times while EVM stays low. With at least 16 decision changes, a warning appears if more than 90% occur at the same residue modulo 2, 3, 5, or 7. This also catches composite factors such as 4, 6, and 8. Only changes count, so a single long run does not inflate the count.
- Without matched filtering, the estimator forms a mean edge phase vector over one specified symbol period, weighted by squared magnitudes of adjacent sample differences. Length below 0.10 indicates weak automatic timing. Below 0.40 it checks bandwidth against symbol rate for manual or automatic timing to detect skipped symbols.
- The bandwidth test uses integer delay `d` near a quarter symbol, minimum 1 sample. For components within `±Rs/2`, delayed differencing has amplitude gain at most `2 sin(πd/(2·SPS))`. If second-difference RMS exceeds first-difference RMS times this bound, check the clock. This heuristic allows known timing on low-roll-off signals with weak edge periodicity. Noise and window boundaries affect it.
- A carrier offset error of `Rs/M` adds `360°/M` between successive decisions yet can leave symbols on ideal points. Both automatic and manual offsets are checked against adjacent raw-sample phase changes. Warnings leave manual values and fits unchanged.
- RMS EVM warning thresholds for BPSK, QPSK, 8PSK, 16QAM, 64QAM, and 256QAM are 25%, 20%, 15%, 12%, 7%, and 4% respectively. These empirical thresholds help detect obvious loss of lock. Peak EVM above 100% or invalid phase also warns.
- Each selection uses one fixed symbol rate, one timing offset, and a linear carrier phase model. Drift, multipath, burst gaps, I/Q imbalance, and DC offset affect results. There is no adaptive equalization, drift tracking, bitstream recovery, or compliance verdict. Shorten the selection and compare several sections.
- JSON omits full symbol arrays and undefined metrics. [Independent tests](../../../Tests/VSATests.swift) cover all six constellations, fractional SPS, independently generated shaped signals, noise, offsets, manual corrections, long runs, folding, wrong symbol rates, and absent signals. `--sweep` runs 720 reproducible random cases. `--large` checks the maximum symbol count and long filters on 2 million samples.
