# 1-Wire and I²S

Both examples use synthetic data at 10 MS/s. Event sample indices start at zero. `total`, `errorCount` and `confidence` cover the full selection. Only the requested event page is formatted. The error count is the number of events containing errors. Confidence ranks candidates.

## 1-Wire

Select a high-idle DQ line as `data`. The demo uses A0. Invert the primary data line for reversed polarity. Keep the idle period before reset and the entire response when possible. The decoder requires at least 200 kS/s for standard speed and 1 MS/s for Overdrive. Use a substantially higher sample rate to examine low pulses as short as 1 µs.

| Mode | Reset low | Wait after release | Presence low | Decision point |
| --- | --- | --- | --- | --- |
| Standard | At least 480 µs | 15…60 µs | 60…240 µs | 15 µs after falling edge |
| Overdrive | 48…80 µs | 2…6 µs | 8…24 µs | 2 µs after falling edge |

Timing is based on [Analog Devices DS2431, pages 2–4](https://www.analog.com/media/en/technical-documentation/data-sheets/ds2431.pdf#page=2) and [software timing recommendations](https://www.analog.com/en/resources/technical-articles/1wire-communication-through-software.html). The decoder allows about one sample of edge quantization error. Device requirements vary. The table gives the decision points used offline. A single DQ waveform cannot directly identify which end is pulling low.

By default, reset, presence and adjacent slot intervals determine the speed. Set the initial nominal `baud` to 8000…17000 bit/s for standard speed or 60000…143000 bit/s for Overdrive. Estimation uses adjacent slots about 60…125 µs apart at standard speed or 7…17 µs apart in Overdrive. Intervals differing from the mode by both more than 25% and more than one sample are rejected. Extended idle does not insert extra bits. `standardBaud` and `overdriveBaud` report estimated rates separately. If manual Overdrive starts with a long standard reset, `modeOverride=standardReset` marks the return to standard speed. After `0x3C` or `0x69`, decoding uses Overdrive until a long standard reset. Mixed rates yield `speed=mixed`.

- `reset` and `presence` report the measured low duration `lowUS`. Presence adds the wait `delayUS`. With no reset, grouping starts at the first observable slot with `alignment=firstSlot` and ROM commands are left uninterpreted.
- Eight slots form an LSB-first byte. `wireBits` lists bits in time order. `slotOffsets` and `lowSamples` are comma-separated sample counts. Offsets are relative to the first sample of the event. If a read-zero shows a brief release by the host before the line is pulled low again, `splitRead=true` and the duration includes the brief intervening gap.
- Only the first byte after each reset is a `command`. Recognized commands include Read ROM, Match ROM, Skip ROM, Resume, Overdrive Skip/Match ROM, Search ROM and Conditional Search. During search, three slots encode one bit as data, complement and branch choice. Each `rom` event spans 24 slots. `conflictMask` marks disagreements and the result describes only the selected path. See the [1-Wire search algorithm](https://www.analog.com/en/resources/app-notes/1wire-search-algorithm.html) and [DS2431 command flow](https://www.analog.com/media/en/technical-documentation/data-sheets/ds2431.pdf#page=14).
- The last byte of a 64-bit ROM checks the first seven. A nine-byte DS18B20-compatible scratchpad is checked only when a Match path selects a CRC-valid family `0x28` ROM immediately followed by `0xBE`. Skip ROM leaves device type unknown. `crcExpected`, `crcReceived` and `crcOK` give the computed value, received value and comparison. Dallas CRC-8 uses `x⁸ + x⁵ + x⁴ + 1`, initial value 0 and LSB-first feedback `0x8C`. See [Dallas CRC](https://www.analog.com/en/resources/design-notes/simple-software-validates-the-hardware-crc-and-detects-errors.html) and the [DS18B20 data sheet](https://www.analog.com/media/en/technical-documentation/data-sheets/ds18b20.pdf#page=8).

For `missingPresence`, `slotTiming`, `truncatedROM`, `truncatedScratchpad` or `crc8`, first check selection boundaries, sample rate and threshold. `undersampledOverdrive` means the rate is too low after a speed change and subsequent slot interpretation stops. Unknown device function codes remain as `function` with raw data. A trailing group of fewer than eight slots may appear as `bits`.

The demo contains two resets with presence pulses, 224 slots and 32 events. Bit spacing is 70 µs. Read ROM and Match ROM both give `2811223344556656` in wire byte order. The subsequent scratchpad CRC is `0x70`. All three checks should pass.

## I²S

Map SD, SCK and WS to `data`, `clock` and `select`. The short example uses A0, A1 and B1. The workbench loads a [1024-frame audio demo](SerialAudio.md) with WS on B0. Sampling is on the rising SCK edge. Low WS selects left and high selects right. When a new WS level is detected, the current bit still belongs to the previous word. The next clock carries the new MSB. Samples are MSB-first two's complement. See [NXP UM11732, section 3](https://www.nxp.com/docs/en/user-manual/UM11732.pdf#page=4).

Set `wordBits` to 8, 16, 20, 24 or 32. Automatic mode uses the common left and right slot width. Choose manually if widths differ or do not match a supported word length. For 24 valid bits in 32-bit slots, select 24 explicitly. Trailing zeros cannot establish audio precision. Left and right slots may differ in length. If the data before the first WS boundary exactly matches the configured or measured width, the word can be recovered with `startObserved=false`. Other partial prefixes are skipped. Standard I²S uses a one-clock delay. For other layouts, see [LJ, RJ and multichannel TDM](SerialAudio.md).

`baud` and `bitClockHz` give the bit clock. `frameRateHz` is estimated between like WS transitions. A `sample` event includes `channel`, zero-based `frame`, signed integer `sample` and `slotBits`. `bytes` stores the valid word high byte first. `discardedNonzero` indicates nonzero discarded low bits. `frames` counts only error-free stereo pairs. Inspect `wsGlitch`, `dataChangedOnSample`, `slotWidth`, `shortWord` and `truncated`. Missing samples are never zero-filled.

One short demo cycle spans 2560 samples at 1 MHz SCK, 31.25 kHz frame rate and 16 bits per channel. Expect eight stereo frames and 16 sample events, including −32768 and 32767.

## Independent verification

Run these offline tests from the repository root. They cover independent bit patterns, both speeds and switching, search branches and CRC failures, audio bit order and boundaries, pagination and two-million-sample records.

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/LogicTypes.swift \
    ScopeDesk/Logic/{Peripheral,SerialAudio}.swift ScopeDesk/Tests/PeripheralTests.swift -o "$out/test-Peripheral"
"$out/test-Peripheral"
BASH
```
