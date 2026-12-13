# Sources, acquisition, and export

The app and MCP use the same [ScopeFrame](../../../Acquisition/ScopeFrame.swift). A frame contains one page from a single record. Its channels share a sample count, units, horizontal axis, and source. If timing is unknown, ScopeDesk keeps the original sample order and disables operations that require time, including frequency measurements and integration in seconds. Neither FIFO lanes nor the DMA word stream have a confirmed BNC mapping.

## Sources and units

| Input | Default unit | Raw option | Axis and constraints |
| --- | --- | --- | --- |
| Simulation | V | No hardware codes | Simulated rate. Resume at a specified sample. |
| [WAV audio](WaveAudio.md) | FS | Voltage and ADC codes cannot be recovered | 1…8 channels, paged together. Integer PCM at 8/16/24/32 bits, floating point at 32/64 bits, and their extensible variants. |
| [SigMF](SigMF.md) | FS or a declared unit for floating point | Decoded according to metadata | One real stream or interleaved I/Q. Pages stay within each capture and retain absolute sample numbers, sample rate, and tuning center when known. |
| Voltage CSV | V | ADC codes cannot be recovered | UTF-8, first column `time_s`, then any nonempty subset of A0, A1, B0, B1. Up to 128 MiB. |
| [I/Q CSV](SigMF.md#csv-and-wav) | V, FS, code, or word | Read from column suffixes | Two columns on one time axis, e.g. `time_s,I,Q` or `time_s,I_FS,Q_FS`. I is real, Q imaginary. |
| Binary16 JSON | V | Signed 16-bit codes | `startS`, `intervalS`, and per-channel `gain`, `offset`, `codes`. Up to 32 MiB. |
| [PXCAP](../../../../CaptureArchive.swift) | V if calibrated, otherwise signed 16-bit codes | Original codes always available | Recorded sampling clock and trigger origin. Supports segments and pages across block boundaries. |
| Code CSV | code or word | As stored | `sample` gives the index, `time_s` a known clock. Channel names and unit suffixes are retained. |
| 96-word FIFO CSV, host JSON, or cache | code | Unsigned 32-bit words | Word number. Supports legacy internal patterns, numbered normal and pattern records, and seven-frame offset-response CSV. |
| DMA RAW, internal pattern report, or cache | word | Unsigned 16-bit words | 1024, 4096, or 16640 bytes give 512, 2048, or 8320 little-endian words. A bare file establishes length and word order only. |
| Normal ADC DMA report or cache | code | Unsigned 16-bit words | After transport and format checks, interpret left-aligned 10-bit two's complement, −512…511. |
| Math CSV | From header | Inputs cannot be recovered | `M` means volts. Suffixes such as `M_V/s` carry the result unit. |

Each page holds up to 2 million samples per channel. The same limit applies to voltage CSV and Binary16 input. A timed CSV needs at least two rows of strictly increasing, evenly spaced timestamps. Voltage is `code × gain + offset`. An uncalibrated PXCAP keeps its declared clock. The input range alone cannot supply voltage calibration. ScopeDesk validates every block, pairing, trigger, and SHA-256 digest, including data outside the requested range. Metadata carries the declared source, `digitizer` or `fixture`. A matching digest cannot establish device identity.

### Indices and pages

- `record` starts at 1 and `first` at 0. `limit` caps the page length. The last page can be shorter. Starting past the last point produces an error.
- The returned frame's `first` is the page's starting position in its source record. Its time is `startS`. Local sample `i` occurs at `startS + i × intervalS`. Slicing preserves the source position.
- Suppose `archive-raw` exports `sample,A0_code` with indices 1050, 1051, 1052. Opening with `first=1` selects the second row and returns `first=1051`. In metadata, `details.firstSample` is 1050, `availableSamples` is 3, and `totalSamples` is the last known index plus one, 1053. The file contains no earlier samples.
- Timed CSV preserves the start time but numbers rows from zero. Use a `.scope` snapshot to retain provenance, record number, offsets, units, and the interval even for a single sample.

### Separate four lanes

Open a single-stream FIFO or DMA file, enable splitting at stride 4, and read the selected page. The hardware cache and manual single-shot controls have the same option. Start on a complete four-word group. The starting index, requested length, and total length must all be multiples of 4. The lanes are L0, L1, L2, L3. For example, 96 FIFO words give 24 samples per lane and 4096 DMA bytes give 512. Lane `k` at grouped index `s` comes from word `4 × s + k`. Measure, compare, crop, export, or share each separately. Grouping by word order leaves the physical inputs and sampling interval unknown.

## Simulated acquisition

[ScopeSimulation](../../../Acquisition/ScopeSimulation.swift) generates each sample directly from its channel settings and index. A fixed configuration and seed give the same result at the same position. Adjacent pages join sample for sample. Enabling other channels leaves this channel's noise unchanged. Defaults are 1 MS/s, 8192 samples per channel, seed 5160.

| Channel | Waveform | Frequency | Amplitude and phase |
| --- | --- | --- | --- |
| A0 | Sine | 1 kHz | 1 V peak, 0° |
| A1 | Sine | 1 kHz | 0.7 V peak, +60° |
| B0 | Pulse | 500 Hz | −0.3 to +0.3 V, 25% duty |
| B1 | Triangle | 250 Hz | 0.5 V peak |

`amplitudeV` is the peak amplitude. Sine, square, triangle, and sawtooth range from −1 to 1 before scaling. Pulse switches between 0 and 1, with `duty` a fraction between 0 and 1. A linear sweep runs from `frequencyHz` to `endHz` in `sweepS` seconds and repeats with continuous phase. Oscillation frequencies must be strictly below half the sample rate. Ideal sampled waveforms such as square waves can alias at higher harmonics. `dc` outputs `offsetV`. `noise` is uniform pseudorandom noise with peak `amplitudeV`. Every waveform can add an independent uniform component of peak `noiseV`.

## Hardware diagnostics and limits

`ScopeFrame.cached` reads only the current binding's cache through the installed `/Applications/PXIeHost.app/Contents/MacOS/PXIeHost`. The fixed commands are `fifo A normal`, `fifo A pattern`, and `dma-wave A`. Substitute `B` for the second card. A missing host, empty cache, failure status, short read, or pattern mismatch fails the call. It never triggers a new capture or falls back to simulation. Refreshing may return the same frame. MCP cannot pass arbitrary host commands.

FIFO checks cover the card, source, frame number, word count, and `code = (word & 1023) XOR 512` for each word. Different lanes may have different baselines. Periodicity in an interleaved stream need not come from an external signal. Host DMA pattern checks cover complete four-lane periods and the remainder. The display keeps raw words. The full driver workspace documents the experiments in `docs/fifo.md` and `docs/finite.md`.

Normal DMA requires an explicit `normalADC` label from the host, valid transfer and word count, zero in the six low bits, a matching count of distinct codes with at least two values, and exclusion of internal patterns. The default conversion is `Int16(bitPattern: word) >> 6`. Raw-word mode applies the same checks. Bare RAW has unknown provenance and always uses word units. Signed-code CSV headers include `DMA_signed10` or `L0_signed10`. Averages use the `mean-signed10` suffix. These records lack verified voltage calibration, physical channels, and sampling intervals.

Saved host waveform JSON is limited to 1 MiB. The same checks apply as for the cache, with the source marked as a file. Each DMA report covers one slot. `dmaRecord` identifies the hardware record and `slotStartBytes` its start. A single report still opens as file record 1. The app shows card, slot, and source above the plot. The read-only `dma-wave` command reads the first slot. Open the corresponding JSON to review the second.

A 16640-byte DMA report retains the full transfer window, or 2080 points per lane. The app checks both 65536-byte buffer length fields, 2080 returned 64-bit words, and the slot and window boundaries. `slotOffsetBytes` is a 128-byte-aligned offset within the slot. `windowStartBytes` is the slot start plus that offset. For slot 2 starting at 262144 with offset 1920, the window starts at byte 264064. All sample indices stay relative to this transfer. One report lacks the event timestamps needed to locate the trigger, so the app preserves the entire window.

The dual-card status check reads registry information saved by the host. It shows internal patterns, offset response, normal FIFO, and DMA readback separately. The single 96-word action appears only after identity, alignment, pattern, offset-response, and existing normal short-record checks pass on both cards and the target's sequence in this binding is below 64. Disconnect all inputs for this experiment. Each action needs local confirmation and replaces the corresponding normal-record cache. The app checks identity and sequence again, and the host checks the device independently. Failure or timeout never causes an automatic retry. MCP offers cache queries only.

## Offline verification

Run `bash ScopeDesk/test.sh` at the repository root. Acquisition tests use synthetic archives, stand-in host processes, and temporary CSV files. They cover input validation, errors, consistency across pages, damaged digests, index offsets, export and reload, and process timeouts. If historical files from v12…v14, v28, v31, and v35…v45 are present, tests check their formats and compare each raw DMA word to the host report. No physical card is opened.

## Running and recording

After choosing a mode in **Acquire**, click Single (⇧⌘R) or Run (⌘R). Press ⌘R again to stop and retain the last complete frame. Interrupting a single averaged capture discards any incomplete group. Hardware runs require explicit read-only cache monitoring. The app polls every 0.5 s, skips duplicates in history, and stops if the card identity changes or the host reports an error. Hardware offers Sample and Peak only.

| Mode | Behavior and limits |
| --- | --- |
| Sample | Use every input sample on the page. |
| Peak (peak detection) | Group 2…2 million samples and shade the span from minimum to maximum in time. Zooming out can combine whole groups. Hover to inspect extrema and times on the primary channel. Measurements and raw CSV use all samples. Primary-channel peak CSV regroups from the measurement start, retaining source indices and the actual final group length. Peaks missed before sampling cannot be recovered. |
| Average | Average matching channels and page-local indices across 2…256 frames on the first frame's axis. Simulation fixes phase and changes the noise seed. Segmented files use the same offset in each segment. A single segment supplies consecutive equal-length pages. Follow uses new versions only. Verify phase alignment. Raw-code mean CSV keeps fractions with `mean-code` or `mean-word` suffixes. |
| Roll | Keep the most recent 16…2 million points and bypass trigger search. Simulation and ordinary playback append up to 1/8 of the window at a time. Follow appends whole pages. A clock, index, or segment discontinuity clears the old window and increments the reset count. |

AutoScale (⌘U) clears manual gain and offset, restores separate lanes, fits about three primary-channel cycles, and repositions the cursors. With high period jitter it tries wider hysteresis. Without a stable period it shows the full record. For an original input it also sets the software trigger source and midpoint level. The card configuration is unchanged.

Snapshots record peak width, average count, or roll depth. Recording counts input pages before processing. Each average consumes several pages. History and live sharing use the processed display frame.

Ordinary playback reads ahead by segment, up to 2 million samples per channel. It slices small pages from validated data and stops if the source changes before the next batch. Follow checks for updates separately. You can change selections or analysis views while waiting.

When following DMA reports, a change in card, slot, slot offset, or transfer length restarts Roll and stops the current average group. Hover over the window start above the plot for the offset within the slot.

**RF averaging can check only recorded settings.** Average, MCP `scope_average`, and Roll share a frequency-band check. Centers must match. If only one is known, the frames cannot combine. SigMF also requires the same data type. For DDC, checks include inputs and I/Q order, LO and phase, bandwidth, filter settings, original stride, and current decimation. A conflicting frame raises an error before entering the mean. If both centers are unknown, index-based averaging remains available. Verify band and phase alignment yourself, especially for unknown tuning or complex phase lost during math projection.

Average uses local indices and the first frame's time axis and source coordinates. Page starts, absolute times, and parent indices may differ. Ordinary playback can average different segments of the same band. Following a filename also requires stable source, format, and record number. For example, two captures of record 1 can start at different positions, but retuning from 91 to 92 MHz stops the group.

When replaying a [DDC](DDC.md) or projected `M` snapshot in Roll, `sourceFirst` and `inputFirst` point to the first retained sample. `rangeFirst` and `rangeCount` describe the equivalent parent selection covering the whole window. Filter overlap at a page boundary counts once. If a page exceeds capacity, the window retains its tail and updates the starting sample and time.

Roll checks RF continuity using both the rounded start and `startCorrection.residualS`. At 2³² seconds and 1 MS/s, rounding alone can make adjacent pages appear almost a sample apart. Keeping the low part avoids false gaps and preserves phase for later mixing. Roll resets on a changed or lost center, incompatible DDC source strides or parent coordinates, or a different SigMF capture or data type. Separate captures stay separate even with consecutive indices.

For segmented PXCAP playback, CaptureArchive validates the entire archive on first access. On the second cross-segment read, ScopeDesk checks the whole digest and builds a SHA-256 index with one entry per MiB. Subsequent reads check file identity and block digests before retrieving channels and trigger times by segment. Restarting playback repeats validation. Initial verification may temporarily use memory comparable to the entire archive.

- In simulation, Single acquires a page. Run generates successive source indices. The refresh rate caps display updates, while the sample rate defines simulated time. After stopping, recall up to 20 frames in History, subject to 8 million input samples in total.
- In file mode set record number, offset within the record, and page limit. Ordinary playback reads sequentially through the last segment. To follow whole pages from another program, enable following the latest version at that filename and click Follow. The writer should complete and close the new file before atomically replacing the target in the same directory. Keep format and selection settings stable. Missing files, validation failures, or incomplete pages stop the run. Updates between polls may be skipped. Keep a source archive if every version matters.
- In simulation or file mode, enable continuous recording and choose a frame limit and parent folder. ScopeDesk creates a private folder and writes raw input pages as `000001.scope`, `000002.scope`, and so on, retaining all input channels before viewport cropping or derived channels. It refuses to overwrite collisions and stops if free space falls below one frame plus 128 MiB. Each frame has `8 × channels × samples per channel` payload bytes. Open individual snapshots or pass the recording directory to MCP as `--root`.
- Raw CSV retains source time. Triggered records can also use a trigger-relative time CSV. A selection's JSON report includes units, measurements, trigger, cursors, enabled comparisons, and spectral peaks or histogram. FFT can export full-band linear amplitudes to CSV. A snapshot keeps the true interval of one point. A single-row timed CSV cannot recover the sample rate.
- The Analyzer view exports bins, waterfall cells, or zero-span powers by segment. I/Q and VSA export sample readings and symbol errors respectively. Use [SigMF](SigMF.md) for two raw I/Q channels in the current measurement range. Use `.scope` for cascaded DDC metadata and mapping to the original input.
