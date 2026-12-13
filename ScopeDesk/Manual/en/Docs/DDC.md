# Digital downconversion (DDC)

DDC extracts a band from the selection and returns two synchronous columns, `I` and `Q`. Inputs require a known start time and sampling interval. Output keeps the input unit `V`, `FS`, `code`, or `word`. Filtering and mixing codes can produce fractional or negative values and values outside the original quantizer range.

## Run DDC in the workbench

1. Choose **Examples > RF and Vector > 16-QAM · 1 MHz IF**. The input is one real page at 4 MS/s. The panel sets a 1 MHz local oscillator (LO), decimation by 4, and 300 kHz two-sided bandwidth. Select DDC → VSA for 1 MS/s output, DDC → I/Q for a trajectory, or the chart button for a two-sided spectrum.
2. For your own recording, set the time-domain measurement range. Place a marker on the spectrum. Use marker A as the LO or use the A–B band to set LO and passband together. An absolute tuning center can change the displayed frequency. Always enter the LO as a baseband offset.
3. From I/Q or VSA, select Time for the current baseband samples. Open **Locate** and choose **Locate current sample** or **Locate current symbol** to return one level and place a cursor at the nearest input sample. The same menu can locate a cursor or a selection endpoint. The status bar shows the fractional position. Use **DDC input** in the toolbar or **Back to DDC input** in the sidebar to restore the waveform, trigger, selection, and markers one stage at a time. A saved child snapshot retains original sample positions without embedding its parent waveform.
4. After converting a direct simulation or file input, Single, Run, Average, and Roll repeat the whole DDC chain on subsequent input pages. A full-page selection tracks page length. A partial range keeps its page-local coordinates. For a triggered record, the app searches for the same ordinal match on each page and moves the partial selection with it. A changed clock, unit, or missing trigger leaves the last complete result visible. Reopening a file or example exits the chain. History retains acquired pages, continuous recording saves raw pages, and MCP shares the displayed derived page. A source without a repeatable direct input, such as extracted PCM or a standalone history frame, is converted only once.

Editing LO, decimation, bandwidth, or range updates estimates of output sample rate, two-sided passband, FIR tap count, and valid I/Q pairs. Hover over the valid output count to see both trims. If no complete filter window or aligned center fits, the app disables conversion and shows why. Enlarge the range, narrow the bandwidth, or reduce decimation.

Each page is filtered independently. Incomplete end windows are dropped. No FIR state crosses pages. For bursts near page boundaries, analyze overlapping Roll windows or open a longer record with the burst and enough filter margin on both sides.

## Frequency and phase

`DDCSettings.centerHz` gives this stage's LO frequency `L` relative to the input frequency origin. `phaseDegrees` is positive LO phase at `t = 0`, default 0°. Sample `k` mixes at `t = startS + residualS + k × intervalS`. Multiply by `exp(−j × (2π L t + π phaseDegrees / 180))`, low-pass filter, and decimate.

- With `channel` alone, multiply by 2 before mixing. Selecting the positive-frequency component of `A cos(2π f t + φ)` produces a complex envelope of magnitude approximately `A` at `f − L`. A 1 V peak sine gives a 1 V envelope and equivalent RF mean square `mean(I² + Q²) / 2`. You can also select the negative-frequency conjugate of a real input. See [Analog Devices on real-input DDC](https://www.analog.com/en/resources/analog-dialogue/raqs/raq-issue-124.html).
- With two distinct channels, interpret `channel + j × quadrature` with unity mixer gain. Negative frequencies retain their sign. A positive 90° LO phase rotates the output vector clockwise by 90°.
- LO phase follows the input time axis. Recomputing the phase every 256 input points limits recurrence error on long records. Moving the selection does not reset the LO.

A `Double` can lose timing precision when adding a small sample offset to a large epoch. At 2³² s, adding 16 µs rounds to an increase of about 16.21246 µs. Driving a 125 kHz LO from that rounded value would shift phase by about −9.56°. Slicing and DDC retain the low-order multiplication and addition errors as `residualS` alongside `anchorS = startS` in `metadata.startCorrection`. The mixer reduces the high time-frequency product and its error to fractional cycles before adding the low-order phase.

A `.scope` snapshot preserves this correction. The high part follows `startS + Double(index) × intervalS`. If successive slices accumulate too much residual, the app folds the correction into the high part and keeps the new low part. Reads check finiteness and bounds. To allow cancellation near zero, the bound is the larger of the floating-point spacing at the start and 2 million times the spacing at the sample interval. Changing the start invalidates a correction with a mismatched anchor. Missing corrections count as zero. Zero residuals add no snapshot fields. Ordinary time labels and CSV still use one `Double`. Precision already lost in a source file cannot be recovered.

## Choose bandwidth and decimation

`decimation` is an integer `D` from 1…65,536, default 1. For input rate `Fin`, output rate is `Fout = Fin / D`. `bandwidthHz` specifies the full two-sided width `B` from `−B/2` to `+B/2`. A 300 kHz passband extends 150 kHz on either side of center.

Start with the stopband edge `E = min(Fout/2, Fin/2 − |L|)` and apply the relevant limits.

1. For a real input, cap `E` at `|L|` to stay clear of DC and the opposite image. Choose a nonzero LO.
2. To convert an existing DDC output again, pass `I`, then `Q`. Also cap `E` at the previous stage's `B/2 − |L|` to exclude its attenuated transition region.

Require `0 < B < 2E`. Omitting bandwidth uses `B = 1.6E`, leaving 20% of the available half-band for transition. Gain between `B/2` and `E` is unspecified. If the filter is too long, reduce bandwidth or decimation or enlarge the selection. High decimation can leave a short record without any usable centers even with valid settings.

## Filter and valid output

The low-pass FIR is real, symmetric, odd-length, Kaiser-windowed, and normalized for unity DC gain. The ideal sinc cutoff is halfway through the transition band. The [Kaiser order and window estimates](https://www.mathworks.com/help/signal/ref/kaiserord.html) use a 104 dB design target. Round the order up to an even number, minimum order 32. The design target cannot certify the instrument's dynamic range.

Ordinary decimation uses [Accelerate FIR decimation](https://developer.apple.com/documentation/accelerate/resampling-a-signal-with-decimation) to calculate retained points only. Long filters with dense output use double-precision complex FFT [overlap-save](https://www.mathworks.com/help/dsp/ug/overlap-add-save.html). The kernel center sits at zero lag. Discard both ends affected by circular convolution. Both paths use identical coefficients. Neither FFT padding nor out-of-range data enters a valid output window.

For filter length `M`, let `H = (M − 1) / 2`. Each output requires its center plus `H` real samples on both sides. In the half-open parent range `[a, b)`, retain centers `k` satisfying both conditions.

- `a + H ≤ k < b − H` keeps the full filter inside the selection.
- `(parent.first + k) mod D = 0` anchors the decimation grid to the record.

`inputFirst` is the first retained center. Output time starts there with interval `D` times the parent's. Group delay is compensated. `trimLeft` and `trimRight` count boundary points excluded as centers, including filter radius and grid alignment. When processing sections separately, overlap each target range by at least `H` inputs at each end and deduplicate by output grid index.

For a record starting at sample 0 at 4 MS/s, use LO 1 MHz, bandwidth 300 kHz, and decimation 4. The filter has 79 coefficients and radius 39. The first aligned center is sample 40, or 10 µs after the start. A full 2-million-sample selection gives 499,981 I/Q pairs at 1 MS/s. An input tone at 1.025 MHz appears at +25 kHz and one at 0.975 MHz at −25 kHz.

## Positions and metadata

`DDCResult.frame.metadata.format` is `ddc`. Source and record number are preserved. `frame.first` is the absolute index on the decimated grid. `metadata.totalSamples` is an upper bound for the original record's length on that grid. Readable length `frame.count` can be smaller because of the selection and end trims.

| `metadata.details` fields | Meaning |
| --- | --- |
| `centerHz`, `loHz`, `phaseDegrees` | Cumulative center, local LO, and positive LO phase. Add `loHz` to the input's `centerHz`, which may inherit a SigMF capture center. An unknown origin uses 0 Hz for relative frequency. |
| `inputFormat`, `inputType`, `inputChannel`, `quadrature`, `mixerGain` | Direct parent format, `real` or `iq`, real channel, optional imaginary channel, and mixer gain. |
| `inputRateHz`, `outputRateHz`, `decimation` | Input rate, output rate, and stage decimation factor. |
| `bandwidthHz`, `stopbandHz`, `filterTaps`, `delaySamples`, `delayS` | Full passband, one-sided stopband edge, FIR length, and stage group delay in input samples and seconds. |
| `rangeFirst`, `rangeCount`, `trimLeft`, `trimRight` | Selection start and length in the parent, and both end trims. |
| `inputFirst`, `inputSourceFirst`, `inputStride` | Output sample 0 in local and absolute parent coordinates, and the parent stride per output. |
| `sourceFirst`, `sourceStride`, `sourceIntervalS` | Output sample 0 in original coordinates, product of all stage factors, and original interval. |
| `sourceDelaySamples`, `totalPhaseDegrees` | One-sided support of cascaded filters in original samples and cumulative LO phase modulo 360°. |

Output sample `j` maps to parent index `inputFirst + j × inputStride` and original sample `sourceFirst + j × sourceStride`. Add frequency offsets and multiply strides. Conversion to a format that drops these fields loses the earlier source mapping.

Slicing DDC output or paging a `.scope` snapshot keeps `sourceFirst = frame.first × sourceStride`. `inputFirst` and `inputSourceFirst` advance by the stage stride. `rangeFirst` and `rangeCount` describe the equivalent reproducible parent selection. `trimLeft` and `trimRight` stay unchanged. After factors 5 and 3, skipping 11 outputs advances the parent index by 33 and the original index by 165.

## Downconvert a real math projection

Math on DDC output produces one real channel `M` tagged `ddcProjection=real`. Each point corresponds to one primary input sample. `inputStride` is 1 and `inputFirst` is the math selection start. A second operand from another frame or offset does not change the primary source coordinates. Further slices, math, and snapshot pages update source indices and preserve the start-time residual.

Original sample spacing and earlier DDC filter support remain valid. `sourceDelaySamples` counts DDC FIR radii only, excluding history needed by moving averages, integration, or other math. `centerHz` is a frequency-axis reference only. Selecting I or Q alone folds images together. Nonlinear operations such as absolute value can add frequencies. You cannot recover the original complex phase or identify the original sideband from this projection. M inherits neither complex passband nor mixer gain.

For `M` in V, FS, code, or word, choose a nonzero LO to convert it as a real input. Output is marked `phaseReference=realProjection`. `totalPhaseDegrees` starts accumulating at the first LO after projection. Further paired I/Q stages again enforce the preceding valid passband.

This MCP example assumes successive frame IDs `f1`, `f2`, `f3`, and `f4`.

```jsonl
{"name":"scope_open","arguments":{"source":"demo","rf":"qamIF","count":8192}}
{"name":"scope_ddc","arguments":{"frameId":"f1","channel":"A0","centerHz":1000000,"bandwidthHz":300000,"decimation":4}}
{"name":"scope_math","arguments":{"frameId":"f2","channel":"I","op":"invert","first":10}}
{"name":"scope_ddc","arguments":{"frameId":"f3","channel":"M","centerHz":50000,"bandwidthHz":20000,"decimation":2}}
```

The first DDC starts at original sample 40 with stride 4 and radius 39. Skipping 10 points for math starts `M` at original sample 80. The second DDC's first filter center is M sample 84. Its `sourceMap` gives `sourceFirst=80+84×4=416`, `sourceStride=4×2=8`, and `sourceDelaySamples=39+84×4=375`. The top-level `sourceFirst` is still the index on the current decimated grid, here 52.

[DDCTests](../../../Tests/DDCTests.swift) checks signed frequencies, image and alias rejection, large-epoch absolute phase, overlapping selections, cascaded positions, sliced snapshot paging, corrupt mappings and residuals, impulses at convolution block boundaries, frequency response, and direct versus FFT results. `--large` adds 2 million samples and decimation factors 4,096 and 65,536.

The [MCP regression tests](../../../Tests/rf_session.py) check this example, different operand starts, repeated projections, direct-mixing phase agreement, older and current math snapshots, and damaged source mappings.
