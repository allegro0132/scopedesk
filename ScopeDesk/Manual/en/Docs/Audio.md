# Single-tone audio analysis

Measure frequency, level, harmonics, and in-band residual for a stable sine wave sampled uniformly on one channel. Select a steady interval away from starts, stops, and switching. Record the actual sample rate, band, duration, and highest harmonic. Keep these conditions the same when comparing results.

## Measure in the workbench

1. Choose **Examples > Audio Test Tone · Harmonics and Noise**, or open a [WAV](WaveAudio.md) and select Audio. In the example, A0 is a noisy 1 kHz sine. H2 and H3 are about −40 and −46 dBc, with THD near 1.118%. A1 is a pure sine at the same frequency.
2. Click a channel name to make it primary. Select the record, time viewport, or interval between cursors. To skip leading silence, position both cursors in Time, then choose the cursor interval in Audio. Frequency analysis requires a timebase.
3. In **Analyze**, choose the highest harmonic, FFT limit, frequency band, and optional full scale. The fit appears above the harmonic table, which starts with the fundamental H1. Click a row to mark that frequency on the spectrum. Click it again to clear the marker.
4. Choose a linear or logarithmic frequency axis. Hover for the strongest FFT bin in the current column. Drag horizontally to zoom, then double-click or reset. Zoom changes the display only. Set a custom analysis band to change noise integration. With zero padding, Δf below the plot gives the record resolution. Exported spectrum rows use the padded bin spacing.
5. The vertical axis uses dBFS when a full scale is specified or the unit is FS. Otherwise voltages use sine RMS in dBV. Other units reference a peak of 1 input unit. The trace uses a windowed FFT. Fitted markers use continuous frequencies, so a marker can exceed the nearest bin for a noninteger number of cycles.

## Extract PCM from a digital audio bus

Open [I²S, LJ, RJ, or TDM](SerialAudio.md) under Examples > Digital Audio. In Bus, verify sync line, slot width, word length, delay, and sampling edge. Extract PCM → Audio uses the **entire measurement range** regardless of zoom or event page. Clear the slot buttons on the right, then choose 1…8 slots in order or just the current event's slot. Extract more than eight in batches. Return to the original bus or select Logic to restore the waveform, cursors, trigger, protocol settings, and event position. Acquiring again or opening another record exits the derived PCM view.

To investigate an anomaly, make the affected PCM channel primary and position a cursor on that sample in Time. In the **Bus word** menu, choose cursor A or B. The app returns to the bus, opens the corresponding event page, and zooms to that word. You can also select the first or last sample in the measurement range. For the full four-channel TDM example, sample 743 of `PCM3` maps to event #2976 and decodes to 4592. The menu requires the parent waveform to remain in the workbench.

- Each complete audio frame produces one synchronized sample per selected channel. The clock comes from frame sync. Time starts at the slot 0 MSB of the first retained frame, even when slot 0 is omitted. Divide each signed integer by `2^(valid bits − 1)` for FS.
- Incomplete boundary frames can be skipped. Missing interior frames, timing errors, or data errors abort extraction without zero filling or bridging gaps. Inspect the original events and adjust the range. Very short records may export successfully but be too short for a tone fit.
- Selecting slots 3 then 0 gives `PCM3`, `PCM0`. If the measured frame rate is fractional, you can specify a nominal rate within 5% of it before extraction. This sets a uniform timebase without interpolation. WAV needs an integer rate and renumbers channels from `PCM0` in file order on reload. Save a snapshot for original slot numbers, source indices, and the measured clock.

## Export and reproduce

Fundamental and harmonic CSV contains order, frequency, RMS, unit, and dBc relative to the fundamental. Zero amplitude leaves dBc blank. Spectrum CSV covers all one-sided FFT peak amplitudes from DC to Nyquist. Measurement JSON includes `audio` settings, readings, and warnings. After saving a snapshot or publishing the range, [MCP](MCP.md) can reuse the suggested `scope_audio` call. For a shared logic input, pass the pin and format arguments from `scope_decode` to `scope_pcm`, then analyze the returned frame.

## Select frequency and range

| Parameter | Effect |
| --- | --- |
| `fundamentalHz` | Defaults to the strongest in-band peak. If H2 is stronger, specify the nominal fundamental. The search radius is the larger of 1% of nominal and two resolution intervals. The fit refines the frequency. |
| `lowHz`, `highHz` | Defaults are 20 Hz and the smaller of 20 kHz or Nyquist. A lower bound of 0 is allowed. Integration always excludes DC. An explicit upper bound cannot exceed Nyquist. |
| `harmonics` | Highest order, default 10, range 2…32. Fit only resolvable integer multiples in the band. |
| `fullScale` | Positive peak in input units. Defaults to 1 for FS. Other units omit full-scale metrics unless specified. |
| `maxFFT` | 8…1048576, default 65536. Capacity is the largest power of two at or below this limit. Longer selections use the first samples up to capacity. All fits and statistics use that same record. |

`samplesUsed` gives the actual count N. `resolutionHz` is sample rate divided by N. Short records are zero-padded to the next power of two for plotting. Padding reduces bin spacing. Acquisition duration and the window still limit resolution. `settings` preserves the requested parameters. The report's band and full-scale fields give the effective values.

## Readings and conversions

| Field | Definition |
| --- | --- |
| `dc`, `rms`, `peak`, `crestFactor` | Original record mean, total RMS including DC, absolute peak, and peak/RMS. Independent of the analysis band. |
| `clippedSamples` | Samples whose absolute value reaches or exceeds full scale. A full-scale sine touching its peak also counts. Inspect the waveform for actual clipping. |
| `fundamentalHz`, `fundamentalRMS` | Refined fundamental frequency and RMS S. |
| `harmonics`, `harmonicRMS` | The array starts at H2. Entries give order, frequency, RMS Hₖ, and `20 log₁₀(Hₖ / S)` dBc. Combined harmonic RMS is `H = √ΣHₖ²`. |
| `noiseRMS` | In-band RMS Nᵣ after removing DC, the fundamental, and fitted harmonics. Includes nonharmonic spurs, modulation sidebands, and in-band harmonics above the chosen order. |
| `residualRMS`, `bandRMS` | Distortion plus noise `R = √(H² + Nᵣ²)` and total in-band RMS `B = √(S² + R²)`. If the fundamental is missing, integrate the band directly for B. |
| `thdPercent`, `thdDB` | `100 H / S` and `20 log₁₀(H / S)`. |
| `thdnPercent`, `thdnDB` | `100 R / B` and `20 log₁₀(R / B)`. |
| `snrDB`, `sinadDB` | `20 log₁₀(S / Nᵣ)` and `20 log₁₀(S / R)`. |
| `dBFS`, `dBV` | Fundamental relative to a full-scale sine, `20 log₁₀(S √2 / fullScale)`. Voltage input also gives `20 log₁₀(S / 1 V)`. |

The THD+N denominator is total in-band RMS as in [Audio Precision, Portable One Operator’s Manual §5.10.1.5](https://www.ap.com/fileadmin-ap/technical-library/P1_User_Man_fw1-50.pdf?force=#page=23). SNR and SINAD use the fundamental as the signal, following [Analog Devices MT-003](https://www.analog.com/media/en/training-seminars/tutorials/MT-003.pdf), within the selected band. With high distortion the magnitudes of SINAD and THD+N in decibels differ. If R = S, SINAD is 0 dB and THD+N is 70.71% or −3.01 dB.

## Algorithm and limits

1. Compute the mean using a local reference and compensated summation. Scale by amplitude span. Search the DC-removed Blackman spectrum for local peaks above six times the median surrounding background. This reduces false detections in noise. Narrowband noise can still resemble a stable sine.
2. Center time on the record midpoint. Fit a constant, in-phase, and quadrature terms by least squares weighted by the fourth power of a Hann window. Refine frequency with up to 10 Gauss–Newton iterations. Subtract the fitted fundamental and harmonics in turn to handle noninteger cycle counts.
3. Window the residual with Blackman, correct for equivalent noise bandwidth, and integrate by bin center. A fitted line at a band edge contributes all its power. Other components may leak across the boundary. Integration uses neither A-weighting nor an instrument-specific analog filter model.
4. A fit needs at least 64 samples, 6 fundamental cycles, and two resolution intervals between the fundamental and Nyquist. Below 12 cycles watch for nearby interference. Harmonics less than one resolution interval from Nyquist are omitted from separate fitting. Orders above Nyquist are never folded back. Aliasing already present cannot be reversed.
5. Without a reliable fundamental, basic statistics, band RMS, and warnings remain. Without resolvable harmonics, THD is absent but THD+N may still be available. An individual harmonic or residual noise at or below `max(10⁻¹², 16 × ulp(fundamental cycle count))` times the fundamental is treated as zero. Here ulp is the local spacing of double-precision values. This numerical floor says nothing about the acquisition hardware, clock, or signal-to-noise ratio.
6. Harmonic fitting absorbs some random noise near each harmonic. Tiny harmonics may fall below the noise floor. Multiple tones, sweeps, drift, modulation, and transients can increase the residual. JSON omits undefined ratios, dB values for zero amplitudes, and metrics lacking references. Long spectrum arrays stay local.

[Independent tests](../../../Tests/AudioTests.swift) cover integer and fractional cycles, synthetic −120 dB distortion, known in-band and out-of-band signals, repeatable broadband noise, DC offset, extreme amplitudes, and band edges. `--large` tests truncating 2 million samples to 1048576 and measuring through H32. Synthetic vectors validate the algorithm. Instrument calibration remains separate.
