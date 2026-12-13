# PWM and signal integrity

The app and [MCP](MCP.md) analyze the same raw samples. The measurement range is independent of horizontal zoom. Choose the record, the visible time span, or the interval between cursors. Sample uses the current page, Peak uses every underlying sample, and Roll uses the current sliding window. Average analyzes the averaged waveform, which may suppress jitter and isolated pulses. Retain single captures when investigating intermittent faults.

## Reproduce the examples

1. Select **PWM** in the toolbar and choose **Load PWM example** in **Analyze**. A0 has a 10 kHz carrier and 80 complete cycles on the first page. Apply 25%–75% limits to flag cycles near modulation peaks and troughs. Show violations only and select a row. The time cursors snap to the nearest samples at the two successive qualified crossings. The status bar retains the interpolated period. Return to PWM analysis to restore the selection.
2. Select **Integrity** and choose **Load PRBS7 example**. Automatic estimation should give about 25 kbit/s, 40 samples/UI, and 3.16 V eye height. Enter 25,000 bit/s to check or use samples per bit for untimed data. Open the edge overlay for rising and falling traces.
3. Widen the mask to 0.96 UI and raise its height to 90% to include some transitions. View violations and inspect the actual samples in each interval. Reset to 40% for the demo default.
4. In the **TIE trend**, locate the largest absolute deviation. The two cursors bracket the interpolated crossing at adjacent measured points. Return to integrity analysis to restore the trend and range.

Examples follow the [offline signal definitions](SignalDemo.md). For your data select an input channel or math channel M. The active channel supplies timebase, amplitude, range, and results. Untimed records retain sample and UI measures. Uncalibrated amplitudes keep their original units.

## PWM measurements

Active-high cycles run from one rising edge to the next and include both high and low times. Active-low cycles run between successive falling edges. Exclude partial cycles at both ends. If none remain, the count is 0 with an explanation. `highSamples` and `lowSamples` always indicate physical high and low durations. `dutyPercent` equals 100 times active duration divided by period.

- Estimate low and high from the two main plateaus in an amplitude histogram. The default threshold is their midpoint, with hysteresis ±5% of swing. Manual thresholds and hysteresis use input units. The transition must cross the hysteresis band. Its timestamp uses linear interpolation at the last center-threshold crossing before confirmation. See the [Keysight 54645A/D manual](https://www.keysight.com/no/en/assets/9018-01074/service-manuals/9018-01074.pdf#page=169).
- `frequencyHz.mean` averages instantaneous frequencies of complete cycles. `maxCycleToCycleSamples` is the largest absolute difference between successive periods, omitted for one cycle. `sigma` uses the population standard deviation over valid values.
- The trend groups cycles into equal-width bins by start position in the selection. Skip empty bins. The line shows means, vertical strokes show extrema, and orange indicates violations. Plot duty, frequency, period, high width, or low width. Filtering to violations leaves whole-range statistics and trends unchanged.
- Duty below or above limits sets `lowDuty` or `highDuty`. A high or low interval shorter than its sample limit sets `shortHigh` or `shortLow`. Exceeding the relative tolerance around nominal frequency sets `frequency`. Multiple flags on a cycle count as one anomaly. Pulses shorter than two samples can have large quantization errors. Pulses wholly between samples cannot be detected.

## Levels, edges, and noise

Automatic level estimation uses 256 uniform amplitude bins. On each side, find a dense 7-bin region and average its samples. To reduce the effect of isolated spikes, the estimator tries excluding sparse outer bins with up to `min(128, floor(sample count / 128))` samples per side. Rebin the candidate range only if the original span exceeds 1.5 times the candidate span, each outer eighth of the candidate contains more samples than the exclusion limit, and those two eighths contain at least 60% of all samples together. Crossings, extrema, overshoot, and mask measurements still use every original point.

Check thresholds on asymmetric, low-duty, or multilevel signals. You can set reference low L and high H manually. Their midpoint must lie within the observed amplitude range. Swing `A = H − L`.

| Reading | Calculation |
| --- | --- |
| Overshoot and undershoot | Excess of the maximum above H and of L above the minimum, each divided by A and expressed as a percentage, minimum 0. Noise spikes affect these extrema. |
| Rise and fall time | Difference of linearly interpolated crossing times at L + 0.1A and H − 0.1A, reversed for a falling edge. Edges under 2 sample intervals contribute only to counts. |
| Rising and falling slew | Absolute 0.8A divided by the resolved duration of each complete edge. Separate statistics by direction. Omit without timing. |
| High and low σ | Standard deviation of points whose two immediate neighbors and the point itself lie within ±0.1A of the relevant reference. This measures plateau variation. Eye-center readings use a separate time window. |
| Edge overlay | Align at 50% crossings and select roughly 512 evenly spaced complete display windows per direction for the mean and extrema envelope. Statistics still use all selected edges. |

## NRZ eye and time interval error

One unit interval (UI) is a symbol period. Specify bit rate or samples per UI. Automatic mode searches transition-interval quantiles for a large common period explaining at least 90% of intervals. It then fits a line between cumulative integer symbol numbers and crossing times. The circular mean of crossing phase sets the clock phase. The magnitude of the mean unit vector measures phase concentration. Automatic fitting removes constant frequency offset. Entering a nominal rate preserves that period.

Require at least 8 crossings, 16 UI, and 4 samples/UI. Concentration below 0.45 suppresses the eye. Automatic estimation also checks for two distinct levels. Repetitive patterns can be ambiguous by an integer factor, so enter a known rate when available. Below 10 samples/UI a resolution warning appears. The reference period is fixed, without a receiver-specific clock recovery loop.

- TIE is the signed error of each 50% crossing relative to the nearest reference boundary, about ±0.5 UI. Choosing the nearest boundary makes whole-UI slips ambiguous. The report gives mean, standard deviation, RMS, peak-to-peak, and a 64-bin distribution. The display shows the useful central part of the histogram.
- The **TIE trend** uses source time or index horizontally and UI of lateness vertically. Positive means late and negative early. Rising and falling edges have separate statistics. Up to 512 intervals show gray mean lines and vertical min-to-max strokes. Each nonempty interval marks its measured crossing with the largest absolute deviation, cyan for rising and blue for falling. An orange ring marks the largest absolute deviation overall. Click any marker to return to the waveform. Lines across empty intervals are visual guides only.
- Eye width is `max(0, 1 − 6σTIE)` UI using both directions together. For height, sample the central 40%…60% time window of each bit. Split high and low at the reference midpoint and require at least 8 points each. Height is `max(0, μhigh − μlow − 3σhigh − 3σlow)`. See [Keysight on eye width](https://helpfiles.keysight.com/scopes/FlexDCA-UG/Content/Topics/Eye-Mask-Mode/NRZ-Measurements/nrz_eye_width.htm), [eye height and sampling windows](https://helpfiles.keysight.com/csg/d9300a/Help/Infiniium-UG/Content/Topics/Measurements/NRZ_Eye_Measurements/nrz_eye_height.htm), and the [Tektronix eye measurement guide](https://download.tek.com/manual/071060600.pdf#page=61).
- The decision instant is at 0 UI with ideal crossings at ±0.5 UI. The density display allows limited interpolation between neighboring samples. MCP density matrices, statistics, and masks count measured samples only. A two-UI view repeats one folded cycle twice while counting each hit once.
- The rectangular mask is centered on the decision instant and reference midpoint. Width is a fraction of a UI, height a fraction of swing. Boundary points count. Read both total hits and contiguous hit intervals. Without samples in the mask time window, a violation cannot be assessed. Zero hits cannot prove zero bit errors or compliance.

These diagnostics depend on probe loading, link bandwidth, sampling clock, vertical resolution, and selection. They provide no probe de-embedding, random/deterministic jitter separation, BER extrapolation, or compliance certification.

## Reports and export

Measurement JSON includes settings, statistics, warnings, and the current page. `first` is frame-local and `sourceFirst` is in the source record. Event `first` includes the selection offset. Map it to the source with `sourceFirst + event.first − report.first`. Desktop table numbering starts at 1. JSON, CSV, and MCP indices start at 0.

PWM cycle CSV covers all matching cycles. The violations-only filter preserves original cycle numbers, which may have gaps. Mask CSV groups consecutive hits. Both use `first` and `count` for the sample window covering the event, and `duration_s` for count times interval. For precise PWM timing read `crossingSample`, `crossing_s`, and `period_s`. Physical time columns stay blank without timing. Export writes a temporary file sequentially, then verifies integrity and row count before replacing the destination.

Per-edge TIE CSV retains every crossing, direction, and reference clock position. Each row's `first` and `count` locate the two measured points. `tieSamples = crossingSample − referenceSample` and `tieUI = tieSamples / uiSamples`. Known clocks add `crossing_s`, `reference_s`, and `tie_s`. Use [MCP](MCP.md) `scope_integrity` to fetch only the worst deviation, trend, or a page of crossings.
