# Spectrum, zero span, adjacent channels, and waterfall

`RFReport` estimates a Welch spectrum from uniformly sampled data. Supply one real signal or strictly synchronized I and Q channels with matching units and scale definitions. Interchannel skew, gain imbalance, and DC offsets can create images or a line at zero frequency.

## Inspect a signal

1. Choose **Examples > RF and Vector > Three carriers and a sweep** to open **Analyzer**. The main carrier is at 1 MHz. With voltage units and a 50 Ω load, the line reads about 3.98 dBm. Adjacent channels are 125 kHz away and read about −20 and −30 dBc. Verify voltage calibration and the load on measured signals.
2. Place A and B on the spectrum or in the peak table to read frequency and level differences. Drag horizontally to zoom and double-click to reset. Alternatively, enter baseband center and span directly. Markers snap to the nearest bin. With a known tuning center, switch to absolute frequency. In very narrow views, ticks marked Δ show offsets from the tuning center.
3. Zoom affects only the frequency view. Use the A–B or visible-band measurement action to change the analysis range. Set main-channel center, width, and spacing separately for channel power. Choose **Tone** for a single line, **Density** for noise per hertz, and **Bin** for summing linear power. AVG always shows the current page. MAX and MIN also restart on a new page unless HOLD is enabled.
4. Open Waterfall. The earliest time is at the top. Hover for the highest single-bin power inside a cell. Click a cell and locate it in Time to inspect the samples. If a row combines several FFT segments, the selection covers all their windows.
5. Choose **Zero span** and set 350000…410000 Hz. The sweep enters this band twice on the first page. Switch between dB and RMS. Click a segment and locate it in Time to inspect its raw samples. Drag horizontally to zoom in time. The table numbers segments from 0. CSV includes each segment's integrated power, sample range, center time, and source stride.

To analyze a real IF, set the local oscillator from a marker or select the A–B band. See [digital downconversion](DDC.md). An agent can fetch the `scope_rf` summary first, then page bins, waterfall cells, or segment powers. See the [MCP examples](MCP.md#rf-spectrum-and-vector-analysis).

## Catch intermittent peaks with HOLD

Enable HOLD in **Spectrum** or **Both**. Click Run or press Single repeatedly. MAX and MIN retain per-bin extrema across all complete FFT segments on the analyzed pages. The side panel gives page count, segment count, and the highest held power in the measurement band. Choose **Mark held peak** to move A to that bin. Hover to compare the current page, held maximum, and cross-page mean.

- The green line and marker levels refer to the current page. Enable **Overlay multi-page mean** to add a purple trace. Each segment has equal weight. Pages with 10 and 30 segments contribute in a 1∶3 ratio. Averaging uses linear powers. Pages stay separate. Overlapping Roll windows can count the same samples more than once.
- Only pages processed in the **Analyzer** view contribute. Recomputing a page does not count it twice. Choose **Restart hold** to begin with the current page. Changing the input, measurement range, tuning center, channels, spectral grid, or analysis parameters restarts the hold. Frequency zoom, markers, and waterfall resolution can change without losing it.
- Spectrum CSV adds held page and segment counts, mean and extreme powers, and mean PSD. The report's `hold` gives page count, segment count, and the in-band held peak. Waterfall, zero span, OBW, adjacent channels, and snapshots refer to the current page. A `.scope` file excludes hold history. Agents can supply `holdFrameIds` to `scope_rf` for multiple open frames.

## Check units with a known signal

Use a 3 kHz real sine, 1 V peak, sampled at 48 kS/s with a 1024-point Hann FFT. The bin spacing is 46.875 Hz, equivalent noise bandwidth is 70.3125 Hz, and the main peak is at bin 64.

| Quantity | Result | Interpretation |
| --- | ---: | --- |
| `peak.power` | 1/3 V² | Mean square in the peak bin alone. |
| `peak.psd` | 0.007111 V²/Hz | Bin power divided by bin spacing. |
| `peak.tonePower` | 0.5 V² | Window-gain-corrected estimate for an isolated bin-centered tone. |
| `totalPower` | 0.5 V² | Sum over the full spectrum, including energy spread to neighboring bins by the window. |
| `band.rms` | 0.707107 V | RMS in the default full band. |
| `band.dBm` | 10 dBm | Valid for voltage actually measured across an explicitly specified 50 Ω load. |

`power` is always in squared input units, such as A² for amperes. `psd` is in squared units per hertz. With input in V and positive finite `impedanceOhms=R`, dBm is `10 log₁₀(power/R) + 30`. Missing impedance or zero power leaves dBm absent. Applying this conversion to V²/Hz gives dBm/Hz. Full scale does not rescale the input.

## Frequency, segmentation, and bandwidth

| Setting | Default and bounds |
| --- | --- |
| `fftSize` | 4096. Powers of two from 16 to 262144. For short records, use the largest allowed size that fits. |
| `window` | Periodic `hann` by default. Also `rectangular`, `hamming`, and `blackman`. |
| `rbwHz` | Optional positive target overriding `fftSize`. Choose the shortest available FFT whose equivalent noise bandwidth is at most the target. If impossible, use the largest available FFT and warn. |
| `overlap` | Default 0.5, range 0…0.875. Round the hop to whole samples. The report gives the actual `overlap`. |
| `removeDC` | Off by default. When enabled, subtract each segment's arithmetic mean independently for I and Q before windowing. Very low frequencies can also be affected. |
| `fullScale` | Optional positive peak. `clippedSamples` counts each instant where either component reaches the threshold in absolute value. Counts the entire selection, including unused trailing samples. |

Let `Fs=1/intervalS` and `N=fftSize` for the actual transform. Complete segments begin at `0, H, 2H, …`, with hop `H=round(N·(1−overlap))`. The segment count is `M=1+floor((sampleCount−N)/H)`, and `samplesUsed=(M−1)H+N`. There is no zero padding. A warning gives the unused tail length. Shorter FFTs provide more averages and coarser frequency resolution.

Bin spacing is `binHz=Δf=Fs/N`. For weights `w[n]`, equivalent noise bandwidth is `enbwBins=N·Σw²/(Σw)²` and `rbwHz=Δf·enbwBins`. Here RBW uses ENBW. Instruments reporting a −3 dB filter bandwidth use a different definition. Rectangular, Hann, Hamming, and Blackman yield approximately 1, 1.5, 1.363, and 1.727 bins respectively.

## Mean-square normalization and frequency direction

For the unnormalized forward FFT `X[k]` of a windowed segment, begin with `|X[k]|²/(N·Σw²)`.

- For real input retain `0…Fs/2`. Double interior bins and count DC and Nyquist once each. Full-band power equals `Σ(w²·x²)/Σw²` for the segment.
- Complex input uses the peak envelope `z=I+jQ` for passband `Re{z·exp(j2πf₀t)}`. Multiply all two-sided bins by 1/2. Full-band power equals `Σ(w²·(I²+Q²))/(2·Σw²)`. Check scaling for RMS-calibrated I/Q to avoid a 3.01 dB error. `I=cos(2πft)` with `Q=sin(2πft)` gives positive frequency. Negating Q reverses the spectrum.
- Complex frequencies run from `−Fs/2` inclusive to `Fs/2` exclusive. DC is at index `N/2`. The last bin is `Fs/2−Δf`. `minHz` and `maxHz` are first and last bin centers. Integrations use baseband frequencies.

`meanPower` is the linear mean square per bin across segments. `minPower` and `maxPower` retain segment extrema within the selection. Divide any trace by `binHz` for its density. `totalPower` sums the entire mean trace. Overlap weights times differently, so a nonstationary record can differ from the squared time-domain RMS of the selection. Integrals exclude hold traces and waterfall maxima.

## Peaks, occupied bandwidth, and adjacent channels

Peaks use the displayed one- or two-sided average powers. Near DC or Nyquist of a real signal, positive and negative window main lobes can overlap and change the apparent tone amplitude with phase and window. Increase observation time and FFT size to separate the tone from the endpoints.

- `lowHz` and `highHz` default to the full band. `band` and `integrate(lowHz:highHz:)` sum bins centered inside the closed interval. Equal limits select a single bin. A complex upper bound of `Fs/2` still counts the last bin once. `firstBin` and `lastBin` are the actual included indices.
- `peak` is the strongest local peak in the band. `peakCount` defaults to 8, range 0…64. Zero preserves the main peak and leaves the table empty. Frequency is the bin center. `tonePower=power·enbwBins` estimates an isolated bin-centered tone. Prefer integration for off-bin tones, strong sidelobes, broadband modulation, or noise.
- `occupiedPercent` defaults to 99 and must lie strictly between 0 and 100. Accumulate mean powers from each end of the analysis band until each tail reaches `(100−occupiedPercent)/200` of the band power. `occupied.widthHz` is the difference between the two marker centers. A single-bin concentration can give 0 Hz, the limit of the grid. Zero power yields no OBW. This method applies no noise-floor subtraction or radio-standard compliance test.
- Set both `channelCenterHz` and `channelWidthHz` to enable channel measurements. Adjacent channels use the main width. `channelSpacingHz` is center spacing, defaulting to the width and at least that wide. Channel ranges are independent of the ordinary analysis band. Include the left endpoint and exclude the right to avoid shared bins, except for real Nyquist at the far end.
- `lowerDBc` and `upperDBc` use `10 log₁₀(Padjacent/Pmain)`. The main channel must fit. An out-of-range or empty adjacent channel is omitted. A zero numerator or denominator leaves the log ratio absent. No standard-specific channel filter is applied.

## Zero span and band power over time

Use `trend` to inspect bursts, dropouts, and power changes in a fixed band. Each complete Welch segment reuses its FFT. Sum uncorrected linear bin powers with centers in `lowHz…highHz` to get `trend.power[j]`. The default covers the full axis. Set both limits to a bin center for one bin. Folding, envelope scaling, window, and DC settings match the averaged spectrum. Channel settings and waterfall resolution or visibility have no effect.

Segment `j` starts at 0. `trend.sampleRange(j)` returns `[jH, jH+N)` relative to the selection. `trend.timeS(j)` is the midpoint of the first and last samples, `(jH+(N−1)/2)/Fs` seconds. At 6400 S/s with N = 64 and H = 32, the first center is 4.921875 ms. Subsequent updates are 5 ms apart. Each reading spans 64 samples. Windows smooth brief pulses and overlapping segments share samples. Shorten the FFT for shorter bursts and check that the wider RBW still separates nearby signals.

| Summary field | Meaning |
| --- | --- |
| `count`, `first`, `last` | Complete segment count and the first and last band powers. |
| `minimum`, `maximum` | Extremes of segment band power. |
| `lowIndex`, `highIndex` | Zero-based first occurrences of the extrema. |
| `mean` | Arithmetic mean of linear powers. Equals `band.power` within floating-point error. |
| `paprDB` | `10 log₁₀(maximum/mean)`, omitted for all zeros. |

The peak here is segment band power. Use the raw time waveform for instantaneous amplitude peaks. Power retains squared units. For a known voltage load, convert with `RFReport.dBm(_:)`. Four segments at 0, 1, 3, 0 V² have mean 1 V² and peak-to-average ratio about 4.77 dB.

## Waterfall and data access

`waterfallRows` defaults to 128, range 0…512. Zero disables it. `waterfallColumns` defaults to 512, range 1…2048. Actual rows and columns are bounded by complete segment count and full-axis bin count, for at most 1,048,576 cells. `power[row * columns + column]` is the highest single-bin mean square among all covered bins and segments. This preserves brief peaks. Aggregation size also affects the displayed noise floor.

Row 0 is earliest and column 0 is lowest in frequency. For a source length `L` divided into `K` groups, group `j` covers `[floor(jL/K), floor((j+1)L/K))`. `segmentRange` and `binRange` return the corresponding intervals. `sampleRange` is the union of covered windows. Neighboring rows may share samples. `timeS` gives the first-to-last midpoint relative to the selection start. `frequencyHz` maps an index to frequency and `nearestBin` clamps to the closest valid bin.

Report JSON contains summaries, peaks, settings, and grid dimensions. Three spectral traces, waterfall power, and zero-span powers remain separate for paging. The FFT workspace is reused. Zero span stores one Double per segment. At 2 million samples, FFT length 16, and 87.5% overlap, 999,993 segments occupy about 7.63 MiB.

## Sources and verification

- [SciPy Welch documentation](https://docs.scipy.org/doc/scipy/reference/generated/scipy.signal.welch.html) describes overlapping periodogram averages, one-sided folding, and spectrum-to-density scaling.
- [Montana State University on complex envelopes and power](https://www.montana.edu/aolson/eele445/lecture_notes/EELE44514_L25-27prelim.pdf#page=5) explains the factor of one half between passband mean square and mean squared peak envelope.
- [ITU-R SM.443, Annex 1](https://www.itu.int/dms_pubrec/itu-r/rec/sm/R-REC-SM.443-5-202610-I%21%21PDF-E.pdf#page=5) defines occupied bandwidth by cumulative power at both ends. ScopeDesk applies the marker method to the selected Welch mean trace.
- [MathWorks ACPR](https://www.mathworks.com/help/comm/ref/comm.acpr-system-object.html) uses main-channel power as the dBc reference.

`ScopeDesk/Tests/RFSpectrumTests.swift` checks four windows, both axes, and DC treatment against independent DFTs and weighted time-domain energy. Zero-span tests compare full and limited bands for every segment, then verify peak-to-average ratio, index, and time with a gated tone of known amplitude. `--large` adds 2 million samples, large FFTs, and nearly a million short segments.
