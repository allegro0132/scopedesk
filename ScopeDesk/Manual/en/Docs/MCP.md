# ScopeDesk MCP

Run `bash ScopeDesk/build.sh --mcp-only` to build `build/ScopeDesk/scopedesk-mcp`. The server implements [MCP stdio](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) and [tools](https://modelcontextprotocol.io/specification/2025-11-25/server/tools). It reads one JSON-RPC message per line from standard input and writes only protocol responses to standard output. No HTTP server or graphical session is required. Starting without arguments enables simulated data only.

## Connect a client

On the workbench's MCP tab, choose **Copy Codex TOML** or **Copy JSON** to get the actual path to the bundled executable. Update the path if you move the app. Both configurations use `--shared`, giving the client access to the latest page you explicitly published. ScopeDesk leaves the client's settings untouched.

With **System Default**, copied configurations keep `["--shared"]` as shown below. Selecting a desktop language manually appends `"--language"` and `"en"` or `"zh-Hans"` after `"--shared"`. Copy the new configuration and restart the client's server process to apply a change. For example, `args = ["--shared", "--language", "zh-Hans"]` shows the agent Simplified Chinese descriptions.

For Codex, merge this entry into `config.toml`, replacing the executable path with your own. Update the existing section if the name is already in use. See [Codex MCP configuration](https://developers.openai.com/codex/mcp/).

```toml
[mcp_servers.scopedesk]
command = "/absolute/path/to/pxie-driver/build/ScopeDesk/scopedesk-mcp"
args = ["--shared"]
```

Clients that accept an `mcpServers` JSON object can use this configuration.

```json
{
  "mcpServers": {
    "scopedesk": {
      "command": "/absolute/path/to/pxie-driver/build/ScopeDesk/scopedesk-mcp",
      "args": ["--shared"]
    }
  }
}
```

| Optional argument | Scope and behavior |
| --- | --- |
| `--shared` | Read `~/Library/Application Support/ScopeDesk/latest.scope`. After publishing a new snapshot, call `scope_open` again for a new ID. Already opened frames retain their original contents. |
| `--root /absolute/path` | List and read CSV, JSON, PXCAP, RAW, WAV, SCOPE and SigMF files directly in the specified directory. Open SigMF by its `.sigmf-meta` name, with the matching data file alongside it. Use a dedicated waveform directory since the client can see file names. Hidden files, path separators, subdirectories and symbolic links are rejected. The server prefers APFS clones. Each fallback copy is limited to 512 MiB. Temporary copies are removed after the call. |
| `--cache` | Read validated FIFO and DMA caches on either card at least 500 ms apart. No configuration, register writes or single triggers are exposed. |
| `--mirror-text` | Mirror large results in full for text-only clients. Otherwise prefer `structuredContent`. |
| `--language` | Use `system` (default), `en` or `zh-Hans`. Command-line help, tool descriptions, warnings and errors can be localized. Tool names, identifiers, arguments, data fields, units and sample values stay the same. |

With `--cache`, pass `{"includeStatus":true}` to `scope_list`. For each card, `status.cards` lists `reportedCaches`, the normal record's `fifoSequence` and the DMA buffer's `dmaBytes` when available. Use them to select `card` and `kind` in `scope_open`. Status reflects the last check. Opening a page validates the actual data. Status refreshes and waveform reads have separate limits of one every 500 ms. An ordinary `scope_list` does not call the host.

## Recommended call sequence

After initialization, use `tools/list` to discover the arguments allowed in this session. The following example uses an 8192-sample demo page. Send each line in order as the `params` of a `tools/call` request. Replace `f1` with the returned `frameId`.

```jsonl
{"name":"scope_list","arguments":{}}
{"name":"scope_open","arguments":{"source":"demo","frequencyHz":15625}}
{"name":"scope_measure","arguments":{"frameId":"f1","channels":["A0"],"fields":["rms","frequencyHz"]}}
{"name":"scope_spectrum","arguments":{"frameId":"f1","channel":"A0","peakCount":3}}
{"name":"scope_histogram","arguments":{"frameId":"f1","channel":"A0","bins":32}}
{"name":"scope_events","arguments":{"frameId":"f1","channel":"A0","level":0,"length":32,"pretrigger":8,"limit":1}}
{"name":"scope_samples","arguments":{"frameId":"f1","channels":["A0"],"mode":"raw","first":56,"count":32}}
{"name":"scope_math","arguments":{"frameId":"f1","op":"subtract","channel":"A0","other":"A1"}}
{"name":"scope_close","arguments":{"frameId":"f1"}}
```

- Other sources include `{"source":"shared"}`, `{"source":"file","file":"run.pxcap","record":2,"first":0,"count":65536}` and `{"source":"cache","card":"A","kind":"normal"}`. Cache kinds are `normal`, `pattern` and `dma`. Use `raw:true` for raw codes where supported. Demo waveform parameters apply to A0. The sample rate `rateHz` applies to all channels. Lowering it scales the default frequencies down proportionally.
- Each `scope_open` creates an immutable page. Record numbers start at 1. After opening, `first`, event sample indices and envelope indices are zero-based within the page. Ranges include the start and exclude the end. Add the page's `sourceFirst` to a local index for the original record index. Each query's `sourceFirst` and `startS` already refer to the start of its selection.
- Read synchronized [WAV](WaveAudio.md) channels by sample position with `{"source":"file","file":"stereo.wav","first":48000,"count":9600}`. Channels are `PCM0` through `PCM7` in `FS` units. WAV does not support `raw:true`. Choose one to eight `channels` in `scope_samples` or `scope_measure`. Logic detection searches the first four by default.
- For a single FIFO or DMA stream from a file, shared snapshot or read-only cache, add `"lanes":true` when opening. For example, `{"source":"file","file":"wave.raw","first":400,"count":800,"lanes":true}` returns 200 samples each on L0…L3 with `sourceFirst` equal to 100. The original word index is `4 × (sourceFirst + local index) + lane`. Physical channels and timebase remain unknown. Open an already split snapshot directly.
- Validated normal ADC DMA host reports default to signed 10-bit codes with `metadata.details.encoding` set to `signed10`. Pass `"raw":true` to `scope_open` to retain the 16-bit words. Internal patterns and bare RAW files always use raw words. In `scope_samples`, `mode:"raw"` reads individual values using the encoding already chosen. See [Acquisition and input formats](Acquisition.md).
- A 16,640-byte DMA report includes `metadata.details.windowStartBytes`, the offset of the first byte of the transfer window in card memory. Open the entire report and split it into four lanes of 2080 samples each. In `scope_samples` with `mode:"raw"`, read all four lanes together in three pages of 1024, 1024 and 32 samples per lane. Reuse `next` directly with no slot offset.
- Save the `revision` returned for a shared snapshot. Next time, pass `{"source":"shared","ifChanged":"previous revision"}` with that value. If unchanged, the response contains only `unchanged:true` and the revision. The server creates no frame and reads no samples. Omit `ifChanged` to request a different page. Revisions detect file replacement. Every fresh read still verifies the full SHA-256 digest.
- Limit `scope_measure.fields` to the metrics you need, for example `["rms","frequencyHz"]`. Each frame caches channel measurements for the latest selection and the latest FFT. Spectrum pagination reuses the FFT. Changing the channel, window function, selection or other transform parameters recomputes it.
- Supply both `lowHz` and `highHz` to `scope_spectrum` to measure a band directly, for example `{"frameId":"f1","channel":"A0","lowHz":15400,"highHz":15800}`. Results include `band.rms`, the strongest bin and the actual included endpoints. Changing the band reuses the FFT. Omit `binCount` to skip the amplitude array. The window's equivalent noise bandwidth is `noiseBandwidthHz`. See [Band measurements](Analysis.md#band-measurements).
- By default `scope_samples` returns extrema and their positions in 128 equal-width intervals per channel, up to 1024 intervals. Locate a region using the envelope or events, then read full-precision samples with `mode:"raw"`. A page holds up to 4096 values across all channels. Continue with `first:next` and `count:remaining`.
- `scope_measure`, `scope_histogram`, `scope_compare`, `scope_spectrum` and `scope_math` use the full-precision selection. See [Measurement definitions](Analysis.md). FFT results default to peaks only. Use `firstBin` and `binCount` for amplitudes. Math creates a new frame with channel `M`. With an unknown timebase, `clockKnown` is false, time and frequency fields are absent, and clock-dependent operations report errors.
- `scope_events` returns the total number of complete records and a page of matches. Level and hysteresis use channel units. Other parameters are sample counts. A rising or falling edge occurs at the first sample to reach the threshold. Pulse width is the difference in sample indices between opposite crossings. A record starts at the event index plus delay minus the pretrigger position. Only complete, nonoverlapping records that satisfy holdoff are kept. Continue with `offset:next`.

## Peak detection and averaging

Set `mode:"peaks"` on `scope_samples` to group a fixed number of samples starting at `first`. The group width defaults to the snapshot's peak window or 16 samples for other waveforms. Override it with `width`. The final group may be shorter. Each page returns up to 256 groups per channel. A group contains the minimum's actual sample index and value followed by the maximum's actual index and value. Request the next page with `first:next`, `count:remaining` and the same width.

`scope_average` takes 2…8 distinct frames from the same session and returns a new frame ID. It averages each channel by sample index, using the first frame's horizontal axis. Channel order, units, sample count and sample interval must match. RF frames must also match in tuning center, SigMF data format and DDC settings. If both centers are unknown, averaging by index is still possible. Choose phase-aligned acquisitions of the same band. There is no automatic timestamp alignment. Vary `seed` in the demo to generate the same phase with different noise.

```jsonl
{"name":"scope_samples","arguments":{"frameId":"f1","channels":["A0"],"mode":"peaks","width":64,"count":512}}
{"name":"scope_average","arguments":{"frameIds":["f1","f2","f3","f4"]}}
```

## Logic analysis and on-demand reads

Run `scope_detect` on an existing frame or select `protocol` directly. In this CAN FD example the second bus frame starts at sample 3960 of the page.

```jsonl
{"name":"scope_open","arguments":{"source":"demo","protocol":"canfd"}}
{"name":"scope_detect","arguments":{"frameId":"f1","channels":["A0"]}}
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"canfd","data":"A0","limit":0}}
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"canfd","data":"A0","offset":1,"limit":1}}
{"name":"scope_samples","arguments":{"frameId":"f1","first":3960,"count":1985,"channels":["A0"],"bins":128}}
```

- Built-in protocol demos return `decode` arguments ready for `scope_decode`. Adjust `first` and `count` to change the simulated selection. Longer selections repeat the sequence. Demo clocks are fixed.
- `scope_detect` tries pin assignments on up to four inputs by default. Specify a subset with `channels`. Candidates are ranked by score and each has a `decode` object. A missing top-level `protocol` means evidence is weak or candidates are close. Check `scanFirst` and `scanCount` for the actual detection range. Long, dense records are scanned around the first active region. Explicit decoding uses the full requested range.
- Full-duplex SPI candidates include `evidence.ambiguity="spiDataDirection"`. Timing confirms the shared sampling edge but cannot determine which data line transmits. Send `decode` and `alternativeDecode` separately to `scope_decode` and use known commands or wiring to identify MOSI and MISO.
- Both tools accept page-relative `first` and `count`, level `threshold`, half-width `hysteresis` and main data inversion `inverted`. For an unknown timebase supply a verified `rateHz` for this digitization only. A known rate cannot be overridden.
- `scope_decode` returns 16 events by default, up to 128. Use `limit:0` for `total`, `errorCount`, `details`, rates and `firstErrorOffset`. Pass this index or `next` to `offset` for a targeted read. Use each event's `first` and `count` directly in `scope_samples`, even if decoding started at a nonzero index. The source sample is `sourceFirst + event.first - first` from the response.
- Supported values include `uart`, `rs232`, `lin`, `modbus`, `dmx512`, `spi`, `i2c`, `i2s`, `can`, `canfd`, `onewire`, `nec` and `ws2812`. Single-wire input `data` defaults to the first channel. Synchronous `clock` defaults to the second. SPI accepts `secondary` (MISO), `select` (CS), `activeHigh`, `spiMode`, `lsbFirst` and `wordBits`. Serial settings include `baud`, `parity`, `dataBits` and `stopBits`. For CAN FD, `baud` is the arbitration rate and `dataBaud` is the switched rate. Omitted rates are estimated.
- [Digital audio](SerialAudio.md) uses `i2s`, `lj`, `rj` or `tdm` with `data` for SD, `clock` for BCLK and `select` for WS or FS. Set `wordBits` (8, 16, 20, 24 or 32), `slotBits`, `slots`, `fallingClock` and `frameActiveLow` as needed. Only TDM accepts `bitDelay`. Specify its slot count or width. For the long I²S demo use `{"source":"demo","protocol":"i2s","tone":true}`. Omit `tone` for the short one. LJ, RJ and TDM open as long examples. Reuse `decode` from `scope_open` for the correct valid word length.
- [FlexRay](FlexRay.md) uses `flexray` on a single RXD line. Set `baud` to 2500000, 5000000 or 10000000. Inspect `details.crcMatched`, `channelA` and `channelB` for CRC checks and channel candidates.
- [MIL-STD-1553](MIL1553.md) and [ARINC 429](ARINC429.md) use `mil1553` and `arinc429`. For two pulse flags, use `data` for positive and `secondary` for negative. They default to the first two channels. Explicit `data` with no `secondary` selects a single three-level waveform. Set its zero level with `threshold`. Use `inverted` to swap polarities. ARINC 429 detection reports `evidence.ambiguity=polarity` and the reverse `alternativeDecode`. Verify polarity against known words.
- [USB low speed and full speed](USB.md) use `usbls` and `usbfs`. Assign simultaneously captured D+ and D− to `data` and `secondary`, defaulting to the first two channels. For [USB-C PD](PowerDelivery.md), select `usbpd` and assign `data` to the active CC line. The preamble provides a rate estimate by default. When reading Request, Accept or PS_RDY in a later event page, the decoder still searches the full requested selection for earlier negotiation context.

### Debug ports and higher-level transactions

| `protocol` | Pins and arguments |
| --- | --- |
| [`swd`](DebugPort.md) | `data` is SWDIO and `clock` is SWCLK. Set `turnaround` to 1…4, default 1. |
| [`jtag`](DebugPort.md) | `data`, `clock`, `secondary` and `select` are TDI, TCK, TDO and TMS. All four are required. |
| [`swo`](TracePort.md) | `data` is SWO. Choose `nrz` or `manchester` with `swoEncoding`. Optional `baud` is data bits per second. |
| [`spiflash`](SPIFlash.md) | `data`, `clock` and `select` are MOSI, SCK and CS. `secondary` can carry MISO. To omit MISO, explicitly select CS alone. Use `spiMode` 0 or 3. `activeHigh` defaults to false. `addressBytes` defaults to 3 and can be 4. |
| [`i2creg`](Management.md) | `data` is SDA and `clock` is SCL. `registerBytes` accepts 1…4, default 1. `registerLittleEndian` and `dataLittleEndian` set the byte order for pointers and payloads independently. |
| [`smbus`, `pmbus`](Management.md) | Same SDA and SCL assignments. Set `pec` to `auto`, `required` or `off`. For PMBus use the device manual to set `pmbusLinear` and `pmbusVoutExponent` (−16…15). |

In a fresh session these calls open a demo, read a 1.25 V result and check the underlying I²C. Substitute the actual `frameId` for `f1`. Keep `first` and `count` fixed and paginate with `offset` to preserve PAGE, QUERY, VOUT_MODE and address modes decoded before the page.

```json
{"name":"scope_open","arguments":{"source":"demo","protocol":"pmbus"}}
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"pmbus","offset":2,"limit":1}}
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"i2c","limit":0}}
```

## Digital audio and single-tone analysis

`scope_pcm` accepts I²S, LJ, RJ and TDM decode settings and uses the entire selection without reading event pages first. Confirm bit order, word length, slot count, polarity and sync delay. In `scope_detect`, `evidence` includes `edgeSource`, `polaritySource`, `widthSource` and for TDM `delaySource`. These may reflect defaults, waveform timing or padding candidates. When `possibleLayouts` appears, verify slot assignments against the device format before reusing `decode`. Remove pagination arguments `offset` and `limit` from `decode` returned by `scope_open` or `scope_detect`. Replace `f1` and `f2` below with the IDs returned by the first two calls.

```json
{"name":"scope_open","arguments":{"source":"demo","protocol":"tdm"}}
{"name":"scope_pcm","arguments":{"frameId":"f1","protocol":"tdm","data":"A0","clock":"A1","select":"B0","wordBits":16,"slots":4,"slotIndices":[3,0]}}
{"name":"scope_audio","arguments":{"frameId":"f2","channel":"PCM3","fields":["fundamentalHz","dBFS","thdPercent","thdnPercent","snrDB","sinadDB"]}}
{"name":"scope_samples","arguments":{"frameId":"f2","channels":["PCM0"],"mode":"raw","first":0,"count":8}}
```

To look up the bus word for PCM sample `i`, apply the same decoding settings to the parent frame with `parentFirst` and `parentCount` as the selection. In `scope_decode`, set `offset` to `eventMap.offsets[channel name] + i * eventMap.stride` and `limit` to 1. Samples and offsets are zero-based. `stride` is the bus slot count. The offsets account for decodable events in a partial leading frame. Keep the parent open until you finish. The PCM frame alone contains no raw bus waveform.

The example extracts two channels from a four-slot bus. Sample 743 of `PCM3` maps to offset `3 + 743 × 4 = 2975`, event #2976 on the desktop.

```json
{"name":"scope_decode","arguments":{"frameId":"f1","protocol":"tdm","data":"A0","clock":"A1","select":"B0","wordBits":16,"slots":4,"offset":2975,"limit":1}}
```

- `slotIndices` starts at zero and preserves the requested order and original slot numbers. The default selects all slots. For more than eight, request batches of 1…8. Stereo slots 0 and 1 are left and right. Divide each two's-complement sample by 2 raised to the number of valid bits minus one to obtain FS.
- The returned `frameId` identifies a separate PCM frame. `parentFrameId`, `parentFirst` and `parentCount` identify the input page and range. `metadata.details.inputFirst` locates the first frame's first valid MSB in slot 0. `inputLast` locates the last valid LSB in the final slot of the last frame. Both indices are relative to the parent. `sourceFirst` and `sourceLast` are the absolute source indices. PCM channels are treated as simultaneous, with slot 0 as their time reference. PCM indexing restarts at zero.
- The sync signal gives an estimated sample rate. Supply a known `nominalRateHz` within 5% of the measured rate to retain both values. This changes only the PCM sample interval. There is no resampling or bus timebase change. Partial frames at either end are discarded. Interior frame gaps, timing errors or sampling errors block extraction.
- `scope_audio` also analyzes voltage, WAV, raw codes with a known timebase and math channels. Use `fields` to filter metrics. The response retains `warnings` and the actual selection and omits long spectrum arrays. To match the displayed bins, call `scope_spectrum` with the same channel, range and FFT limit, `window:"blackman"` and `removeDC:true`. See [Single-tone parameters and definitions](Audio.md).
- A demo with `{"source":"demo","shape":"audio"}` defaults to 48 kHz and 32,768 samples. A0 has a 1 kHz fundamental at 1 V peak, 1% second harmonic, 0.5% third harmonic and uniform noise at 100 µV peak. At `noiseV:0` the theoretical THD is about 1.118034%.

## RF spectrum and vector analysis

Set `source:"demo"` in `scope_open` and choose `rf`. The simulated selection accepts `first`, `count`, `noiseV` and `seed`. The sample rate is fixed and `first` is an absolute source index. Identical seeds, noise peaks and absolute indices yield identical samples. Use `rf` separately from `protocol` and standard waveform settings.

| `rf` | Input | Suggested first step |
| --- | --- | --- |
| `multitone` | A0, 4 MS/s, three carriers and a sweep | `scope_rf` with a 1 MHz main channel, 80 kHz width, 125 kHz spacing and 50 Ω |
| `iq` | I and Q, 1 MS/s, amplitude and frequency modulation with imbalance | `scope_iq` with DC removal for envelope and phase |
| `qamIF` | A0, 4 MS/s, 1 MHz IF | `scope_ddc`, then `scope_vsa` on the new frame |
| `bpsk`, `qpsk`, `psk8`, `qam16`, `qam64`, `qam256` | I and Q, 1 MS/s, 100 ksymbol/s | `scope_vsa` with the demo's modulation |

A full demo returns `analysis` ready to use as the next `tools/call` parameters. With at least 16 samples it also returns `rf` arguments for `scope_rf`. If the IF selection is too short for the downconversion filter, the suggested analysis is the spectrum. This example assumes the returned IDs are `f1` and `f2`.

```jsonl
{"name":"scope_open","arguments":{"source":"demo","rf":"qamIF","seed":5160}}
{"name":"scope_ddc","arguments":{"frameId":"f1","channel":"A0","centerHz":1000000,"bandwidthHz":300000,"decimation":4}}
{"name":"scope_vsa","arguments":{"frameId":"f2","channel":"I","quadrature":"Q","modulation":"qam16","symbolRateHz":100000,"rrcRollOff":0.35,"rrcSpan":12,"fields":["evmRMSPercent","merDB","frequencyOffsetHz","peakEVM"]}}
{"name":"scope_iq","arguments":{"frameId":"f2","channel":"I","quadrature":"Q","limit":8,"columns":["sample","parentSample","sourceSample","magnitude","frequencyHz"]}}
```

For all four tools `first` and `count` specify the input frame's analysis window. Set `channel` to the primary channel. Adding a distinct `quadrature` channel selects `channel + j × quadrature`. Both `scope_iq` and `scope_vsa` require two channels. Use `fields` to filter the `rf`, `iq`, `vsa` or `ddc` summary. Where applicable `warnings` and `reliable` are retained. Undefined summary metrics are omitted and missing table cells are `null`.

### Spectrum, hold traces, zero span and waterfall

`scope_rf` requires a known timebase. Real inputs retain DC and the positive half of the spectrum. Complex inputs retain signed two-sided frequencies. Values such as `rf.peak.frequencyHz` are baseband frequencies. If the tuning center is known, add the top-level `centerHz` to obtain absolute frequency. Without a physical tuning center, DDC accumulates frequency shifts relative to the original reference.

```jsonl
{"name":"scope_open","arguments":{"source":"demo","rf":"multitone","noiseV":0}}
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","impedanceOhms":50,"channelCenterHz":1000000,"channelWidthHz":80000,"channelSpacingHz":125000,"fields":["peak","band","occupied","channel"]}}
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","firstBin":1020,"binCount":9,"traces":["meanPower","maxPower","minPower","psd"],"fields":["binHz","rbwHz"]}}
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","waterfallRows":64,"waterfallColumns":128,"firstRow":0,"rowCount":8,"fields":["waterfall"]}}
```

- Defaults are a 4096-point periodic Hann window, 0.5 overlap and DC retained. Set `fftSize` to a power of two from 16 to 262144. A target equivalent noise bandwidth `rbwHz` takes precedence over `fftSize`. Read actual bandwidth from `rf.rbwHz` and bin spacing from `rf.binHz`. Select the peak and integration band with `lowHz` and `highHz`. The default `occupiedPercent` is 99. Set `fullScale` for the overload threshold of each component. Adjacent-to-main channel power ratios appear in `rf.channel.lowerDBc` and `upperDBc`.
- `power` is in squared input units. Total mean square for a complex envelope uses `mean(I²+Q²)/2`. Only V inputs with an explicit positive `impedanceOhms` yield dBm. Single-bin `power` differs from `tonePower`, an estimate for an isolated bin-centered tone. See [RF spectrum analysis](RFSpectrum.md) for integration, window gain and bandwidth.
- The default returns a summary. Supply `binCount` for a top-level `traces` dictionary. It defaults to `meanPower` and can include `maxPower`, `minPower`, `psd`, `maxPSD` and `minPSD`. A page holds at most 4096 numbers in total. The frequency of value `j` is `firstHz + j × binHz`. When `nextBin` is present, keep the settings and supply `firstBin:nextBin`.
- `waterfallRows` and `waterfallColumns` define a full-band grid, default 128×512. Set rows to 0 to disable it. Request the top-level `waterfall` with `rowCount`. Its `power` array is flattened in row-major order, earliest time and lowest frequency first. Each cell takes the maximum single-bin mean square across its FFT segments and bins. `rows` and `columns` describe the full grid. `rowCount` and `columnCount` describe this tile, at most 4096 cells. Use `firstColumn` and `columnCount` for horizontal tiling. Continue with `nextColumn` and `nextRow`, resetting the column start for each new row block.
- Each `sampleRanges[j]` is an input-frame `[first,count]` pair for that row, suitable for `scope_samples`. Column `k` covers bins `[floor(k·B/C),floor((k+1)·B/C))` where `B=binCount`, `C=columns` and `k=firstColumn+local column`. Bin `b` is centered at `minHz+b·binHz`. Spectrum and waterfall pagination always use the full frequency axis.

#### Zero-span pagination

To locate the strongest burst in a fixed band, read just the summary using `fields:["trend"]`. Then set `firstSegment` to `rf.trend.highIndex` for that segment and the ones that follow. These two requests show statistics and the first eight segments as a sweep crosses 390…410 kHz.

```jsonl
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","first":100,"lowHz":390000,"highHz":410000,"fields":["trend"]}}
{"name":"scope_rf","arguments":{"frameId":"f1","channel":"A0","first":100,"lowHz":390000,"highHz":410000,"fields":["trend"],"segmentCount":8}}
```

- `rf.trend` summarizes all complete FFT segments in the selection. `count` is the total segment count. `first`, `last`, `minimum`, `maximum` and `mean` give linear power in the selected inclusive band in squared input units. `lowIndex` and `highIndex` are the first segments attaining the minimum and maximum. Peak-to-average segment power ratio `paprDB` is in dB and omitted for all zeros. Zero span is available even with `waterfallRows:0`.
- Request `segmentCount` (1…4096) for the additional top-level `trend`. `firstSegment` defaults to 0, must be below the total, and requires `segmentCount` when supplied. You can also request bins and waterfall tiles. `fields` filters only the summary. Keep analysis settings fixed and pass `firstSegment:trend.nextSegment` to continue. The last page omits `nextSegment`.
- `trend.power` contains one value per returned segment in time order. Its length equals the actual `segmentCount`. `totalSegments` is the full count. Page entry `j` represents segment `firstSegment+j` of the selection, both zero-based. Its first sample in the input frame is `firstSample+j×hopSamples` and its length is `fftSize`. Use these as `first` and `count` for `scope_samples`. The segment center is `firstTimeS+j×stepS` seconds from the **selection start**.
- The first segment above starts at input sample 100. Its center is `2047.5/4000000` seconds from the selection start and consecutive segments are `2048/4000000` seconds apart. Overlapping segments share samples. Window length affects short pulses. See [Zero-span definitions](RFSpectrum.md).

### Power hold across frames

In `scope_rf`, list 1…7 additional open frame IDs in `holdFrameIds`. Each ID must be unique and distinct from the primary frame. Frames may differ in source and acquisition time. Each is segmented independently, so FFT windows never straddle frame boundaries. This lets you compare asynchronous spectra or capture intermittent signals without phase alignment.

The example captures two 62.5 kHz sinusoids at 1 V and 3 V peak. Using nonoverlapping 32-point rectangular windows gives two segments from the first frame and four from the second.

```jsonl
{"name":"scope_open","arguments":{"source":"demo","frequencyHz":62500,"amplitudeV":1,"count":64}}
{"name":"scope_open","arguments":{"source":"demo","frequencyHz":62500,"amplitudeV":3,"first":9001,"count":128}}
{"name":"scope_rf","arguments":{"frameId":"f1","holdFrameIds":["f2"],"channel":"A0","fftSize":32,"window":"rectangular","overlap":0,"firstBin":2,"binCount":1,"traces":["meanPower","minPower","maxPower"],"fields":["peak"]}}
```

The primary frame's `traces.meanPower[0]` is about 0.5 V². Across frames, `hold.traces.meanPower[0]` is approximately `(2×0.5 + 4×4.5)/6 = 3.1667` V². Minimum and maximum hold are 0.5 V² and 4.5 V².

- Each frame uses the same `channel`, optional `quadrature`, page-relative `first` and analysis settings. If `count` is supplied, every frame must have enough samples. Otherwise each runs to its own end. Match timebase, unit, actual FFT length, tuning center and any applicable SigMF format and DDC settings. Reduce `fftSize` explicitly if shorter frames would change the actual length. If neither center is recorded, verify the bands yourself.
- Top-level `rf`, `traces`, `waterfall`, `trend` and sample mappings describe the primary frame. `hold.frameIds` starts with that frame and then lists additional frames in request order. `frames` is the number of frames. `segmentsPerFrame` gives the complete FFT segment counts and `segments` their total.
- `hold.peakBin` is the first bin attaining the maximum hold peak in the analysis band. `peakHz` is its baseband frequency and `peakPower` the bin's mean square. Voltage inputs with a specified impedance also return `peakDBm`. An all-zero band omits peak fields.
- Only `binCount` requests `hold.traces`. Both trace tables use the top-level bin coordinates, `nextBin` and column selection, with at most 4096 numbers per table. `meanPower` and `psd` are weighted by complete segment counts. Maximum and minimum hold take binwise extrema across all segments. `fields` filters only the primary summary.
- Hold applies to this request alone. Repeat the same IDs for each page. Omit `holdFrameIds` to return to a single frame. An incompatible, closed or evicted frame fails the entire hold request so no frame is silently skipped.

### I/Q trajectories, symbols and error locations

`scope_iq` reports component DC, estimated AC balance, envelope, PAPR, CCDF and phase increments. `removeDC` and `conjugate` default to off. `phaseFloorDB` is relative to peak and defaults to −60 within −300…0. Phase is unavailable at or below this threshold and instantaneous frequency never bridges gaps. Without a known timebase, `cyclesPerSample` remains available and statistics in Hz are omitted. See [I/Q analysis](IQ.md).

`scope_vsa` performs decision-directed analysis on timed I and Q. `modulation` defaults to `qpsk` and `symbolRateHz` to 100000, with 2…4096 samples per symbol. You can override `timingOffsetSamples`, `frequencyOffsetHz`, `phaseOffsetDeg` and `gain`. Specify `rrcRollOff` for matched filtering, with even `rrcSpan` from 4 to 32. `maxSymbols` defaults to 65536 within 16…262144. Check `reliable` and `warnings` first. Blind decision errors cannot establish correct recovery of transmitted bits. See [Vector signal analysis](VSA.md).

For either tool, omit `limit` or set it to 0 for a summary and `total`. A positive limit returns arrays of rows arranged by `order`, up to 512 `points` or 256 `symbols` per page. Select `columns` and continue with `offset:next`. `sample` is the position in the current frame and can be fractional for symbols. `timeS`, `sourceSample` and `parentSample` give the original time, original record index and direct parent frame position. Missing mappings produce null cells.

`vsa.peakEVM`, `peakMagnitudeError` and `peakPhaseError` give the full symbols and coordinates at the three largest absolute errors. Use the corresponding `index` as `offset` while preserving the fit and selection to inspect that symbol. For the raw waveform, choose an integer range around `sample` or `parentSample` in the target frame.

### Downconversion and source mapping

In `scope_ddc`, `centerHz` is the signed local oscillator frequency relative to the input center. It must be nonzero for real input. `bandwidthHz` is the total two-sided passband width. Leave room for the filter transition band. `decimation` is an integer from 1 to 65536. `phaseDegrees` sets the oscillator phase at time zero. The result is an independent I/Q frame. Settings matching the `qamIF` demo suggest `scope_vsa` next. Other outputs suggest `scope_rf`, or `scope_iq` for fewer than 16 samples.

`parentFrameId`, `parentFirst` and `parentCount` identify the input window. `ddc.inputFirst` is the first parent sample retained after trimming filter edges and aligning the decimation grid. The new frame's top-level `sourceFirst` is an index on that grid. `sourceMap` always uses sample 0 of the new frame as its origin, even for later analysis starting mid-frame. Map sample `j` as follows.

- In the direct parent frame, use `inputFirst + j × inputStride`.
- In the original record, use `sourceFirst + j × sourceStride` with the fields inside `sourceMap`. `sourceDelaySamples` is the cumulative filter half-width in original samples.

A child remains usable after the parent closes. Reopened snapshots do not reference parent IDs from an earlier process. See [DDC](DDC.md) for mapping and boundaries. Import [SigMF](SigMF.md) with `{"source":"file","file":"capture.sigmf-meta"}`. Complex samples are counted by sampling instant. Without a timebase only rate-independent analysis is available.

## Digital multimeter and frequency counter

`scope_dmm` and `scope_counter` require `frameId` and `channel`. Use `first` and `count` for the selection, then `gateS` or `gateSamples` for the windows. The counter measures sample intervals, so N intervals span N+1 points. The `dmm` or `counter` object includes `plan`, `latest`, `statistics` and warnings. Individual windows are omitted by default. Supply `bins`, `fields`, `offset` and `limit` for trends and selected readings. See [Meter modes, examples and external parameters](Meters.md).

## PWM and signal integrity

Run these calls in sequence in a new session. Substitute the actual IDs returned by the open calls. [Demo signal](SignalDemo.md) parameters affect A0. `first` and `count` always select input samples in the frame, while `offset` indexes results.

```json
{"name":"scope_open","arguments":{"source":"demo","shape":"pwm"}}
{"name":"scope_pwm","arguments":{"frameId":"f1","channel":"A0","minDutyPercent":25,"maxDutyPercent":75,"fields":["dutyPercent","frequencyHz"]}}
{"name":"scope_pwm","arguments":{"frameId":"f1","channel":"A0","minDutyPercent":25,"maxDutyPercent":75,"issuesOnly":true,"limit":4,"bins":32}}
{"name":"scope_open","arguments":{"source":"demo","shape":"nrz"}}
{"name":"scope_integrity","arguments":{"frameId":"f2","channel":"A0","fields":["overshootPercent","undershootPercent","rising","falling"]}}
{"name":"scope_integrity","arguments":{"frameId":"f2","channel":"A0","bitRateHz":25000,"side":16,"limit":4}}
{"name":"scope_integrity","arguments":{"frameId":"f2","channel":"A0","bitRateHz":25000,"fields":["timing"]}}
{"name":"scope_integrity","arguments":{"frameId":"f2","channel":"A0","bitRateHz":25000,"eventType":"tie","fields":["timing"],"bins":16,"limit":4}}
```

Both tools default to `limit=0` for statistics. Request 1…128 events and use the corresponding `next` as the next page's `offset`. Filter measurements with `fields`. Counts and warnings remain available. An unknown timebase omits seconds, Hz and slew rate per second. Use `first` and `count` from a cycle, crossing or mask violation directly in `scope_samples`. The cache distinguishes frame, channel, selection, settings, event type and grid size. Each frame retains a block of 256 cycles and a separate block of 128 violations or crossings.

- `scope_pwm` returns complete-cycle statistics in `pwm`. Use `activeLow` for active-low operation. `threshold` and `hysteresis` use signal units. `minDutyPercent` and `maxDutyPercent` are 0…100 percentages. `minHighSamples` and `minLowSamples` are sample counts. Use `nominalHz` with `tolerancePercent` (default 5). `total`, `issueCount` and `firstIssue` always cover all complete cycles. `issuesOnly` changes only `matches`, `cycles` and pagination. Set `bins` to 1…256. `trend` contains only bins with cycle starts.
- `scope_integrity` returns levels, abnormal edges, overshoot, undershoot and noise in `integrity`. Set `low` and `high` to override the two estimated levels. `eye` gives bit rate, TIE, eye height and width, and mask hits. Optionally supply either `bitRateHz` or `uiSamples`. If the waveform cannot be folded into an eye, the result omits `eye` and gives `warnings`. Edge and level measurements remain available.
- `maskWidthUI` is in UI and `maskHeight` is a fraction of level swing. Both default to 0.4. `eye.maskHits` counts samples, `eye.maskEvents` counts contiguous runs and `eye.violations` gives their details. `eye.maskWindowSamples=0` indicates no coverage. `eye.tieHistogram` spans −0.5 to +0.5 UI in 64 bins. Set `side` to 8…64 for `integrity.eyeDensity` with `2 × side` cells per row, lowest level first. Over two UIs the total equals twice the selected sample count. If you filter `fields` when requesting the grid or violation intervals, include `eye`.
- The default `eventType:"mask"` pages through mask violations. With `eventType:"tie"` or just `fields:["timing"]`, `integrity.timing` reports rising and falling TIE separately and the crossing `worst` with the largest absolute error. Positive is late and negative early. `first` and `count` locate the two measured samples around a crossing. `crossingSample` and `referenceSample` are the potentially fractional frame positions of the interpolated crossing and nearest reference boundary. `limit` and `offset` control `timing.events`. Follow `timing.next` to continue. Use `bins` (1…256) for a trend with empty bins omitted. If no reference clock can be established, `timing` is omitted and the reason is retained.

## Reusing workbench analysis settings

When you use **Open** on the desktop to read an entire RF `.scope` snapshot, the workbench checks saved channels, measurement range, timebase and algorithm settings before restoring the spectrum analyzer, I/Q or VSA. The snapshot also restores the zero-span, waterfall, I/Q trend or error vector view. Valid DDC settings populate the editor only. A partial read, continuous playback, history navigation or failed parameter check prevents automatic application.

After analysis, publish the selection or save it as `.scope`. Opening a full snapshot with the required channels can return an `analysis` object in `scope_open`. Use its `name` and `arguments` directly in the next `tools/call`. The example uses A0, a manual 25 kbit/s clock and the TIE trend.

```json
{"name":"scope_integrity","arguments":{"frameId":"f1","channel":"A0","bitRateHz":25000,"maskWidthUI":0.4,"maskHeight":0.4,"eventType":"tie"}}
```

Suggestions describe analysis of the current frame only. Options include measurements, histograms, XY, spectrum, protocol decoding, single-tone audio, RF spectrum, I/Q, digital downconversion, modulation analysis, digital multimeter, frequency counter, PWM and integrity. The server binds the new frame ID and validates tool arguments and channels. It leaves execution to the client. Protocol settings preserve pins, thresholds, polarity, rates and format. An agent can change returned fields, bins or event page size. Unspecified automatic measurement parameters are estimated again from the published data.

A manually published frame contains only the selection. Sharing while running includes the entire input page and the suggestion's `first` and `count` identify the original measurement range. A suggestion may be absent when analysis is pending, required channels were excluded, only part of the snapshot was opened or the layout changed. You can still select tools yourself, such as `scope_detect` to examine a bus. Older snapshots remain readable.

## Comparing frames

Use `scope_xy` for [Lissajous figures and phase](XY.md) between two channels of one frame. The default is a 32 × 32 grid summary. Specify `side` (2…64) to return density and axis ranges. Each row runs in increasing X order, bottom row first. Counts sum to the selected sample count. `phaseDegrees` is available only for a valid same-frequency sine fit. A positive value means `other` leads `channel`.

```json
{"name":"scope_xy","arguments":{"frameId":"f1","channel":"A0","other":"A1","side":16}}
```

Keep two `scope_open` results to compare them in the server and analyze their difference. Take `f1` as baseline and `f2` as the current page. This example pairs sample 40 in `f2` with sample 20 in `f1` and compares 512 samples starting there. Use the actual ID returned by the second call below in the final call.

```jsonl
{"name":"scope_compare","arguments":{"frameId":"f2","channel":"A0","first":40,"count":512,"otherFrameId":"f1","other":"A0","otherFirst":20,"maxLag":32}}
{"name":"scope_math","arguments":{"frameId":"f2","channel":"A0","first":40,"count":512,"op":"subtract","otherFrameId":"f1","other":"A0","otherFirst":20}}
{"name":"scope_measure","arguments":{"frameId":"f3","fields":["mean","rms","peakToPeak"]}}
```

`otherFrameId` defaults to the current frame and `otherFirst` defaults to `first`. Inputs must have matching units and sample intervals and enough samples. If both lack timebases, comparison uses indices only. Pairing does no automatic shifts or interpolation and assumes no cross-card synchronization. Check the returned source indices on both sides. The math channel uses the first frame's time axis. Matching indices can represent different physical instants.

## Capacity and compatibility

Each frame caches its latest `scope_rf`, `scope_iq` or `scope_vsa` report. Keep inputs and analysis settings unchanged to reuse results when changing `fields`, output columns or pagination. Spectrum, waterfall, zero-span and symbol arrays share a 32 MiB cache budget. Multi-frame power hold merges existing spectra one frame at a time. For uncached frames only the primary generates the requested waterfall. Eviction of these recomputable arrays leaves frame IDs valid. Each `scope_ddc` creates a new independent frame. Reuse its returned ID for subsequent analysis.

Each process handles requests serially. The cache holds up to eight recent frames and 16 million scalar values. Exceeding either limit evicts the least recently used frames and reports `evicted`. A request line may contain up to 64 KiB and a tool's result JSON up to 1 MiB. Supported revisions are 2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05. For results over 1024 bytes the first two provide a full structured object and brief text. Older revisions return complete compact JSON text. Tool errors set `isError` and the session continues.

A `.scope` file is a lossless single-page snapshot containing source, sample interval, offset, IEEE 754 double-precision values and SHA-256. Publication uses a temporary file with mode 0600 and atomic replacement. Integrity checks cannot authenticate the publisher. Sources such as `fixture` or `simulation` represent synthetic data. Withdrawing a share leaves results already read into other processes or saved elsewhere intact.

After `bash ScopeDesk/test.sh` and `bash ScopeDesk/build.sh --mcp-only`, run `python3 ScopeDesk/Tests/mcp_session.py --large`. This script uses four simulated channels of two million points each. It measures actual pipe round-trip times and bytes for frame creation, field filtering, FFT pagination and local reads. These timings exclude hardware bandwidth.

With Codex CLI installed, `python3 ScopeDesk/Tests/codex_config.py` uses `codex mcp get` in a temporary home to parse workbench-generated TOML. The test client starts the server directly from that configuration and verifies tools and a known frequency. It makes no model requests or changes to your existing configuration.
