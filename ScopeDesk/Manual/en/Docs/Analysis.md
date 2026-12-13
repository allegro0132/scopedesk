# Measurement definitions

The app and MCP share `ScopeDSP`. Measurements use a contiguous selection of original samples in one record, up to 2 million per channel. Display envelopes have no effect. Amplitudes keep the input unit, such as volts, codes, or a derived math unit. Seconds, hertz, and time integrals require a known clock. Cross-channel operations require equal lengths on the same timebase.

## Time domain and histogram

| Field | Definition |
| --- | --- |
| `minimum`, `maximum`, `peakToPeak`, `midLevel` | Extrema, their difference, and their midpoint. |
| `mean`, `rms`, `acRMS` | Arithmetic mean, RMS including DC, and RMS after removing the mean. Each uses the total sample count as denominator. |
| `crestFactor`, `area` | Largest absolute value divided by RMS, and signed trapezoidal integral from first to last sample. |
| `risingEdges`, `fallingEdges` | Define 0% and 100% from the selected minimum and maximum. Interpolate the 50% crossing linearly. Confirm edges by alternating crossings of 45% and 55%. |
| `positiveWidthS`, `negativeWidthS` | Mean complete high and low widths between consecutive 50% crossings in opposite directions. |
| `periodS`, `frequencyHz` | Mean interval between consecutive rising edges and its reciprocal. Use falling edges if fewer than two rises are available. |
| `dutyCycle` | Total high time divided by total duration of complete cycles, from 0 to 1. |
| `jitterRmsS` | Population standard deviation of complete cycle lengths. Requires at least two cycles. |
| `riseTimeS`, `fallTimeS` | Mean duration of complete 10% → 90% and 90% → 10% transitions respectively. |

Compensated summation preserves small variations on a large DC offset. Linear interpolation cannot recover edges beyond the sampled bandwidth. Outliers affect automatic thresholds, so first narrow the selection around a local pulse. Insufficient data or a zero denominator leaves the corresponding field absent. A constant signal, for instance, has no frequency reading.

`histogram` splits the min-to-max interval into 2…1024 equal bins, default 64. Each includes its lower bound and excludes its upper bound, except the last bin includes the maximum. Constant input goes entirely into the first bin. Counts sum to the selection length.

## Math channel

| Operation | Rule |
| --- | --- |
| `add`, `subtract`, `multiply`, `divide` | Combine corresponding samples in matching units. The first signal is the left operand. Multiplication squares the unit and division is dimensionless. A zero divisor fails the operation and identifies its position. |
| `absolute`, `invert`, `removeDC` | Absolute value, sign inversion, or subtraction of the selection mean. |
| `movingAverage` | Centered rectangular window, default 5 samples, at most the selection length. An even window has one extra point on the right. Shorten and renormalize at both ends. |
| `lowPass`, `highPass` | First-order bilinear filter with prewarped cutoff. Require `0 < cutoffHz < sample rate / 2`. Initialize to steady state at the first sample. |
| `derivative` | Centered differences with one-sided endpoints. Requires at least two samples. Unit is input unit per second. |
| `integral` | Cumulative trapezoidal integral starting at zero. Unit is input unit times seconds. |

Filters and integrators start fresh for each selection. If history matters, process the full record and then select part of the derived channel. Changing the input file, enabled simulation channels, cache type, raw-code mode, or lane split disables the previous formula and automatic trigger on the new data. A single channel has no channel comparison.

## Compare channels

`rmsDifference` and `correlation` align the first samples and compute RMS difference and Pearson correlation. A constant channel leaves correlation and lag undefined.

`maxLag` defaults to 0 and permits a bidirectional search up to 32,768 samples. The actual bound is also limited to half the selection length and at least two overlapping samples. Each candidate recomputes means and energies over its overlap. Skip a candidate if a channel's centered energy falls below 10⁻¹² of the corresponding full-record energy. Wide searches use zero-padded FFT correlation to avoid circular wraparound.

`bestCorrelation` is the largest signed coefficient. `lagSamples` and `lagS` give its lag. Positive means the second signal is later. Within 10⁻¹² of a tie, prefer the smaller absolute lag, then the positive lag. Periodic signals can have several plausible delays. A correlation peak cannot establish hardware synchronization.

## Pin a reference trace

In **Analyze**, pin the full primary page under **Reference waveform**, then select another channel, open a file, or acquire again. The app retains just that channel and overlays a dashed white trace in time. The pages need matching sample counts, units, and intervals with relative interval tolerance 10⁻¹². If both clocks are unknown, only sample indices can be compared. The app hides an incompatible reference and restores it on a match.

The primary and reference align by page-local index. Measurements follow the selection. Positive lag means the reference is later. Maximum lag defaults to 0. Use the current-page difference action to subtract the reference from the primary and create M. The overlay turns off to expose the residual. This subtraction applies only to the current page. Export M or publish it to MCP. With the overlay active, JSON reports record the source, original index, alignment, and results under `referenceComparison`. MCP can [compare or combine frames](MCP.md#comparing-frames) over equal-length subranges using `otherFrameId` and `otherFirst`.

## One-sided FFT

1. `maxFFT` defaults to 65536, range 8…1048576. Capacity is the largest power of two at or below that limit. Use up to that many samples from the beginning of the selection. At least 8 actual samples (`sampleCount`) are required.
2. By default subtract the arithmetic mean and apply a periodic Hann window. Alternatives are `rectangular`, `hamming`, and `blackman`. Windowing can leave a DC component. With `removeDC` enabled, the peak list ignores bin 0.
3. Zero-pad the windowed input to `fftSize`, the smallest power of two at least as large as the sample count. Bin k has frequency `k × binHz`, where `binHz = sample rate / fftSize`. Padding samples the frequency axis more densely. Resolution still depends on the observed duration and window.
4. Divide the complex FFT magnitudes by the sum of actual window weights. Double all but DC and Nyquist. This gives linear peak amplitude. For an isolated bin-centered sine away from the endpoints, read the peak directly. Off-center tones leak into nearby bins.
5. `peaks` finds local maxima before one-sided doubling and ranks by corrected amplitude. `peakCount` defaults to 8 with a maximum of 64. Numerical remnants up to 10⁻¹² of the spectrum maximum are ignored. Peak frequencies use bin centers. Sidelobes can appear as local peaks.

### Band measurements

Drag horizontally across the spectrum to zoom to a band. The readout shows the first and last included bin centers, band RMS, and strongest bin. Drag again to refine or reset the band for the full spectrum. JSON reports include the band readings. Spectrum CSV always includes all bins. The time selection is unchanged.

Let `N` be the padded FFT length, `w` the actual unpadded window, and `A[k]` the one-sided peak amplitudes above. Equivalent noise bandwidth in bins is `B = N × Σ(w²) / (Σw)²`, or `B × binHz` in hertz. Band RMS is `sqrt(Σ(c[k] × A[k]²) / B)`, with weight 1 for DC and Nyquist and 0.5 for interior bins. Include bin centers in the closed frequency interval.

Full-band RMS therefore equals `sqrt(Σ((w × x)²) / Σ(w²))`, where x is the input after the selected DC treatment. With a rectangular window, retained DC, and identical samples, this matches time-domain RMS. Other windows weight portions of the record differently. Cover the whole main lobe of a tone to avoid missing energy. The strongest bin has the greatest amplitude in the band, even if it is not a local maximum.

## Verify offline

Run `bash ScopeDesk/test.sh` at the repository root. Analysis tests cover nonzero slice starts, known duty and jitter, small DC ripple, filter cutoffs, four windows, direct DFT comparison per bin, and Pearson comparison per lag. Run the analysis executable with `--large` for 2 million samples, a 1048576-point FFT, and the 32768-sample lag limit.
