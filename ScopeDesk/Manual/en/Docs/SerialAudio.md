# Serial audio waveform decoding

Use three signals on the same timebase. SD carries data, BCLK is the bit clock, and WS or FS marks channel or frame boundaries. Choose the BCLK sampling edge first. Then match word length and slot width to the receiver configuration. A run of zeros can be padding or the audio data itself.

## Workbench workflow

Open **Examples > Digital Audio** to load a long I²S, LJ, RJ or TDM example. Choose **Bus** to assign SD, BCLK and WS / FS. In the decode settings select sampling edge, sync polarity and valid bits. TDM also accepts slot count, width and sync delay. Click an event to inspect its signed value and use **Locate in time** to verify the data bits.

Once the format is confirmed, choose **Extract PCM → Audio**. The default extracts all slots. For more than eight channels, select batches. Open the slot picker to set channel order and nominal sample rate. Use **Bus word** to trace a cursor or selection endpoint on the primary channel back to a bus event. See [Single-tone analysis and locating source events](Audio.md), [WAV export](WaveAudio.md) and [MCP batch extraction](MCP.md).

Detection provides reusable settings for each candidate. If a fixed number of leading or trailing bits is always zero and the remaining width matches a common precision, the decoder suggests that width with `widthSource=paddingCandidate`. This does not prove the device's effective precision. Check the original format for full-slot LJ or RJ and unpadded I²S. If a TDM frame can be partitioned several ways, the detector lists feasible layouts and prefers a preview with 4, 8, 16, 32 or 2 slots, in that order. For explicit TDM decoding any valid layout is available.

## Detection evidence

- The first 2048 SD transitions are compared with the nearest BCLK edges. A clear concentration near one edge suggests sampling on the opposite edge, marked `edgeSource=dataTransitions`. Insufficient evidence defaults to rising. A stereo WS duty cycle cannot identify left and right.
- TDM compares the median widths of complete high and low FS pulses. If the ratio is at least 3 to 1, the shorter pulse is tried first as active, with `polaritySource=shortPulse`. Check polarity manually when widths are close.
- For TDM previews the detector compares one-clock and zero-clock delays. Consistent trailing zeros supporting a common word length give `delaySource=paddingCandidate`. Otherwise the default is one clock. When multiple slot count and width combinations fit, `possibleLayouts` lists them. Verify the device settings even if the suggested decode has no timing errors. Explicit parameters are used directly.

## Offline checks

`LogicDecode.serialAudioExample` generates 1024 frames of sine waves at 48 kHz. A0 carries SD, A1 carries BCLK and B0 carries WS/FS. Each BCLK cycle spans four oscilloscope samples. The scope rates in the table restore the waveform timebase. Every decoded PCM channel is sampled at 48 kHz.

| Format | Scope rate | BCLK | Samples per input | `wordBits` | `slotBits` | `slots` | Events |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `i2s` long demo | 9.216 MS/s | 2.304 MHz | 196,608 | 16 | 24 | 2 | 2,048 |
| `lj` left-justified | 9.216 MS/s | 2.304 MHz | 196,608 | 16 | 24 | 2 | 2,048 |
| `rj` right-justified | 9.216 MS/s | 2.304 MHz | 196,608 | 16 | 24 | 2 | 2,048 |
| `tdm` time-division multiplexed | 12.288 MS/s | 3.072 MHz | 262,144 | 16 | 16 | 4 | 4,096 |

Slots 0 and 1 carry 750 and 1500 Hz with peaks of 24,000 and 20,000 two's-complement counts. TDM slots 2 and 3 carry 2250 and 3000 Hz with peaks of 16,000 and 12,000. TDM sync is high for one clock with `bitDelay=1`. All demos sample rising edges. The compatible short I²S demo from `peripheralExample` uses B1 for WS at 10 MS/s, with 16-bit slots and 16 sample events in eight frames.

## Frame sync and valid bits

Clock 0 is the first sampling edge observing WS or FS at its new level. One slot contains a signed sample and optional padding. Data is MSB-first two's complement.

| Format | Default active level | Valid data position |
| --- | --- | --- |
| I²S | WS low for left | Clock 1 after each WS transition is the new channel's MSB. Clock 0 still belongs to the preceding slot. |
| LJ | WS high for left | Clock 0 is the new channel's MSB. Padding follows the word. |
| RJ | WS high for left | Padding comes first. The MSB is at clock `slotBits − wordBits`. The LSB coincides with the final clock in the slot. |
| TDM | FS active high | After each transition to active, wait `bitDelay` clocks before slot 0. Slots are contiguous with left-justified words. |

- `fallingClock=true` samples falling edges. `frameActiveLow=true` selects low for left or active-low FS, and `false` selects high. Clock and frame polarity are independent.
- `wordBits` accepts 8, 16, 20, 24 or 32. A value of 0 interprets the full slot. `widthSource=slot` indicates that precision needs verification. Reading a left-justified 16-bit value as an entire 24-bit slot multiplies the value by 256. Leading zeros in right-justified data may cause negative samples to appear positive.
- `slotBits` can be 8…64 and must accommodate the valid word. For stereo, an omitted width is measured by counting BCLK cycles separately at each WS level. For unequal widths specify `wordBits` and check `leftSlotBits` and `rightSlotBits`. Automatic word length requires equal supported widths.
- Stereo always has two slots. TDM `slots` accepts 2…32. `bitDelay` defaults to 1, accepts 0…31 and must be less than the frame length in clocks. With either width or count given, a complete FS period determines the other. A 64-clock frame could be 2×32, 4×16 or 8×8. An ambiguous layout returns `reason=ambiguousTDMSlots` and `possibleLayouts` without inventing PCM. If two like FS edges are unavailable, provide both settings.

## Events and confidence

Each `sample` event has `fields` for zero-based `frame` and `slot`, plus `channel`, `bits`, `slotBits` and `sample`. Stereo uses `left` and `right`. TDM uses `slot0`, `slot1` and so on. The sample is a signed decimal value. `bytes` preserves valid bits in big-endian order. A 20-bit word occupies three bytes with four zero-padded high bits. The interval from `first` through `first + count - 1` spans the first and last payload sampling edges. A `partial` event with missing data omits the sample value and reports received `bits`.

`baud` and `details.bitClockHz` give BCLK. `details.sampleRateHz` and `frameRateHz` give the frame rate. Timing between like sync edges is preferred. With insufficient observations, the decoder divides BCLK by clocks per frame and reports `sampleRateSource=bitClock`. Adjacent quantized periods are averaged with weights. When repeated frames have identical clock counts consistent with an independent bit-clock estimate, complete frames correct short-record endpoint errors. Split records into sections for sustained changes of clock or configuration.

`details.frames` counts complete error-free frames only. A leading word matching a known full slot or frame width can be recovered with `startObserved=false`. Unaligned leading bits count toward `skippedPrefixBits`. `slotClosed=false` means no subsequent boundary was observed. Pagination preserves frame numbering. `limit=0` still counts the whole window and delivers all events to an attached streaming consumer.

| Diagnostic | Meaning |
| --- | --- |
| `clockTiming`, `dataChangedOnSample` | Abnormal BCLK interval or data transition at the sampling edge. Check rate and sampling edge. |
| `wsGlitch` | Multiple WS/FS transitions between sampling edges |
| `slotWidth`, `shortWord` | A closed slot is the wrong length or too short for the valid word. |
| `frameWidth` | Unexpected TDM frame length. The next valid sync edge restores slot 0 alignment. |
| `truncated`, `truncatedFrame` | Capture ends within a slot or TDM frame. Readable samples retain error flags. |
| `discardedNonzero=true` | Discarded padding contains a one. This is an alignment hint because the device may use sign extension or other content. |

Confidence reflects timing agreement with the chosen configuration. Full-slot LJ and RJ have identical bitstreams, reported as `ambiguity=lj,rj`. Equal-duty FS can also be stereo WS. Unknown payloads cannot prove the one-clock I²S phase, left and right labels, valid word length or TDM assignments. Check device settings especially for all-zero data. This implementation handles one SD line, contiguous equal-width TDM slots and a fixed sampling edge. It excludes multiple data lines, double-edge transfer and device-specific discontinuous layouts.

## Timing references

- [NXP UM11732, sections 3.1 and 3.2](https://www.nxp.com/docs/en/user-manual/UM11732.pdf#page=4) defines I²S two's complement, bit order, WS polarity and its one-clock lead.
- [Analog Devices ADAU1442/1445/1446 serial port timing and figures 22–24](https://www.analog.com/media/en/technical-documentation/data-sheets/ADAU1442_1445_1446.pdf#page=33) compare LJ, RJ and I²S. Check the actual device manual for polarity and word length.
- [Cirrus Logic WM8958, figures 61 and 62](https://statics.cirrus.com/pubs/proDatasheet/WM8958_v3.5.pdf#page=174) show one-clock and zero-clock delays for continuous TDM slots in DSP A and DSP B. Other delays are configurable software options.
