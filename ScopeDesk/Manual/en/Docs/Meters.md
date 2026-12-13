# Digital multimeter and frequency counter

Both instruments calculate readings in windows of the current record. Switch modes on the same simulated, imported, replayed, or cached data. Front-end bandwidth, sample rate, trigger, timebase, and input calibration affect the result. Display digits indicate presentation precision only. They convey no calibration, accuracy class, or measurement safety rating.

## Go from a reading to its waveform

1. Open the supply ripple or sweep example. Inspect the large readout, auxiliary values, and table. The large readout always shows the last complete window. Paging affects only the table.
2. Select the record, time viewport, or interval between cursors. Integration or gating can cover that entire range or use windows defined in samples or seconds. Time rounds to the nearest sampling interval. Read the actual duration in the result. Incomplete trailing points or intervals are flagged and excluded without padding.
3. In the window trend, the line shows means, vertical strokes span group minima and maxima, and orange flags anomalies. Hover for values. Stop acquisition and release HOLD, then click the table or trend to locate the source samples. Select the instrument at the top to return.
4. The frame trend appends the final window once per analyzed page. The plot keeps the latest 256 frames. Statistics cover valid final windows since reset. Changing the channel, source, range, timebase, or meter settings restarts the series. Frame number does not imply continuous physical time.
5. HOLD freezes the display, log, and manual export. Acquisition and automatic sharing continue. REL sets the current absolute final-window DMM reading as the reference. Press it again to clear. Overrange readings retain their values, and statistics include computable limit violations. Windows with no reading keep their status and are excluded from the mean and population standard deviation.

## Multimeter

The supply example has 3.3 V DC, 1 kHz ripple, and a little noise. It samples 24,000 points at 200 kS/s, with 200 points per window and 120 windows. True AC RMS reads about 141 mV. Vary integration time to see how partial cycles bias the mean.

| Modes | Calculation and requirements |
| --- | --- |
| `dc`, `ac`, `rms`, `peakToPeak` | Mean, RMS after subtracting the mean, total RMS including DC, and maximum minus minimum. Preserve input units. |
| `currentDC`, `currentAC`, `currentRMS` | Divide the corresponding voltage reading by the known `shuntOhms`. |
| `resistance`, `continuity` | Divide DC drop by the known external `testCurrentA` and subtract `leadOhms`. The `continuityOhms` threshold defaults to 50 Ω. |
| `diode` | Forward DC drop at the specified external test current. Negative drop or excessive compensation produces a status indication. |
| `dBV`, `dBm` | dBV uses a 1 V AC RMS reference. dBm converts AC mean-square voltage across the specified resistive `loadOhms` to a level relative to 1 mW. |

The last four rows require voltage input. Software supplies no excitation, hardware range switching, wiring verification, or input protection. Use records with known units and measurement conditions. No implicit load, test current, or shunt is assumed. Manual `fullScale` defines a symmetric display range. Range checks, `lowerLimit`, and `upperLimit` apply after subtracting `relative`. Differences between decibel levels are in dB.

## Frequency counter

The example sweeps from 9.8 to 10.2 kHz every 25 ms. At 1 MS/s the display shows 100 readings with a 1 ms gate. For a nominal 10 kHz, ±15,000 ppm means ±150 Hz. Switch to direct counting to see the 1 kHz step of a 1 ms gate.

- Frequency, RPM, deviation, and ratio support reciprocal and direct counting. Reciprocal mode divides the number of complete periods between like edges by the interpolated time from first to last edge. Direct mode divides the selected edge count by actual gate duration, with zero count if no edge occurs.
- A gate spanning N intervals uses N+1 points. Adjacent windows share one boundary sample. Counting excludes the left endpoint and includes the right so each edge counts once. Starts are frame-local. Acquisition dead time is left unfilled. Totalized edges cover only the current complete window.
- Choose automatic level or a manual threshold, ±hysteresis, minimum pulse width, and rising or falling edge. Period jitter is the population standard deviation of complete periods. Widths average complete positive and negative pulses. Duty is mean high time divided by the sum of mean high and low times.
- `totalize` counts edges in the selected direction. `rpm` uses pulses per revolution, default 1. `deviation` reports parts per million relative to nominal frequency. `ratio` divides the primary frequency by the second channel frequency in the same frame. `interval` measures from the first primary edge in the window to the next matching reference edge, with independent reference threshold and polarity.
- Untimed records retain quantities such as cycles/sample, interval counts, ratios, and edge counts. RPM, Hz, and deviation from a nominal Hz value require a clock. Insufficient edges or a missing reference cannot yield a valid reciprocal result. Direct count granularity does not establish accuracy.

## MCP and export

`scope_dmm` and `scope_counter` return the last window and statistics by default. Choose one of `gateSamples` and `gateS`. Use `bins` for up to 256 trend groups and `limit` from 0…128 with `next` to continue. `fields` filters reading columns while preserving location, main reading, and status. `index` starts at 0 and the UI starts at 1. Pass `first` and `count` directly to `scope_samples`. Meter CSV includes every complete window in the selected range with source indices, time if known, and auxiliary readings.

```json
{"name":"scope_dmm","arguments":{"frameId":"f1","channel":"A0","mode":"ac","gateS":0.001,"bins":32}}
{"name":"scope_counter","arguments":{"frameId":"f1","channel":"A0","nominalHz":10000,"tolerancePPM":15000,"gateSamples":1000,"limit":4,"fields":["edges","deviationPPM"]}}
```

See the [MCP guide](MCP.md). For terminology see the [Keysight 34405A manual](https://www.keysight.com/us/en/assets/9018-05456/service-manuals/9018-05456.pdf#page=56) and [53200A counter data sheet](https://www.keysight.com/content/dam/keysight/en/doc/ungate/data-sheets/5990-6283.pdf#page=7).

## Independent verification

The [meter reference test](../../../Tests/meter_reference.py) generates voltage with DC, drift, and ripple in Python, plus two independent piecewise-linear clocks. It specifies crossing times, samples at 192 kS/s, and sends CSV to a separate MCP process. Each mode uses 313 windows to check RMS, conversions, edge timing, jitter, direct and reciprocal counts, grouped trends, and statistics. Tests include nonzero file and selection offsets, incomplete tails, and paging. After building, run `python3 ScopeDesk/Tests/meter_reference.py`.
