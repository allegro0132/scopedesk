# I²C and SPI synchronous bus decoding

Assign a separate channel to each pin. Use equal-length channels with the same timebase in a single acquisition page. Select a complete transaction from idle to idle where possible. Inspect clock and data amplitudes before adjusting logic thresholds and hysteresis. Manual inversion affects only the primary data line. If the recording lacks a timebase, enter a verified sample rate. ScopeDesk cannot infer the instrument's rate from the protocol.

| Parameter | I²C | SPI |
| --- | --- | --- |
| `data` | SDA | MOSI |
| `clock` | SCL | SCLK |
| `secondary` | Unused | Optional MISO |
| `select` | Unused | Optional CS, active low by default with `activeHigh` off |
| `spiMode`, `wordBits`, `lsbFirst` | Unused | Mode 0…3, 1…32 bits and LSB-first option. Defaults are mode 0, 8 bits and MSB first. |

## Check the demos

[Synchronous.swift](../../../Logic/Synchronous.swift) generates both demos at 10 MS/s. A0 is primary data and A1 is clock. SPI adds B0 for MISO and B1 for active-low CS. Channel names identify columns of the demo waveform only.

| Demo | Expected result |
| --- | --- |
| I²C | SCL about 400 kHz. Three transactions, five segments and 19 events. First, write `0x10` to `0x50`, then a repeated START and a read of `0x33 0x7E`. Next, write `0x01` to 10-bit address `0x2A5`, then a repeated START and a read of `0xC3`. The final probe of `0x68` receives a NACK. |
| SPI | SCLK about 1 MHz, mode 0, 8 bits, MSB first. Three selections, 12 words and 18 events. The first transaction has MOSI `8A 00 00 00` and MISO `00 41 40 17`. The last two MISO words are `A5` and `5A`. |

## Reading I²C

While SCL is high, a falling SDA edge marks `start` or `restart` and a rising one marks `stop`. Other clocks carry eight bits MSB first and a ninth acknowledgment bit. The decoder examines the entire SCL high interval to avoid counting preparation for STOP or a repeated START as an extra data bit. Each `address` or `data` event represents one wire byte, retained in `bytes`. Address bytes include the direction bit. The event spans the first bit's SCL rising edge through the end of the acknowledgment high interval. See [NXP UM10204, sections 3.1.3–3.1.6](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=9).

- `transaction` starts at 1. A repeated START increments `segment` within the same transaction. The first data byte in each segment has `index` 0.
- `address` is the hexadecimal target address. `addressBits` distinguishes 7 and 10 bits. For 10-bit addressing, the first byte yields `part=header` and `addressHigh`. While the low eight bits are unknown the address appears as, for example, `0x2??`. The full address appears with `part=low`. A 10-bit read header following a repeated START must match the previously acknowledged target. A STOP, a new target or a damaged address sequence invalidates that context. See [NXP UM10204, section 3.1.11](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=15).
- `direction` is `read` or `write`. `ackBy` identifies the responder. `ack` is `ACK` or `NACK`. NACK is normal on the final byte of a read. An address NACK during a probe is also shown separately. A NACK alone is not a framing error.
- `stretchCount` counts fully observed long SCL low intervals. At least four low intervals must be available. A suspected stretch must last at least twice the median low duration and at least two samples longer than that median. `stretchLowSamples` is the longest low interval in the byte, including normal low time. The demo's 78 samples represent 7.8 µs. A controller pause can produce the same waveform. The two lines alone cannot identify the driver. See [NXP UM10204, section 3.1.9](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=12).

`partial` indicates clipping. Common `errors` include missing boundaries or address (`missingSTART`, `missingSTOP`, `missingAddress`), incomplete bytes (`partialByte`, `missingACK`), an incomplete 10-bit address or unmatched read header (`missing10BitLow`, `unmatched10BitRead`), continued data after NACK (`dataAfterNACK`) and a missing NACK at normal read termination (`missingFinalNACK`). `dataChangedOnSample` means SDA changed on the same sample as the SCL rising edge. Check selection boundaries and sample rate. The decoder supports bidirectional acknowledged I²C and excludes unidirectional UFm.

## Reading SPI

Clock idle level and sampling phase define the mode, as shown in [Microchip's SPI timing table](https://onlinedocs.microchip.com/oxy/GUID-DE09DA5A-1CBB-49A8-9DA0-B2EB94E57E56-en-US-11/GUID-67490DA2-F73A-42D5-889A-2AF016ADDFE3.html).

| Mode | CPOL | CPHA | Clock idle | Sampling edge |
| --- | --- | --- | --- | --- |
| 0 | 0 | 0 | Low | First, rising |
| 1 | 0 | 1 | Low | Second, falling |
| 2 | 1 | 0 | High | First, falling |
| 3 | 1 | 1 | High | Second, rising |

With CS assigned, `select` and `deselect` identify observed chip-select boundaries. Sampling occurs only while selected. Word numbering restarts at 0 each time and deassertion ends the current word. Without CS, grouping starts at the first qualifying clock edge in the selection and continues through clock pauses without realignment. This gives `alignment=firstSampleEdge`. If the selection begins or ends with CS active, `alignment=clipped`. Expand the range to recheck word boundaries.

A `word` event spans its first through last sampling edge. `fields.mosi` and optional `fields.miso` give hexadecimal values in the chosen bit order. `bits` is the actual bit count. `bytes` contains only complete MOSI word values, high byte first with zero padding in unused upper bits. For example, 12-bit `0xABC` becomes `[10,188]`. A `partial` event has empty `bytes`, but you can inspect received bits in the values and `bits`.

`partialWord` means an incomplete word. `noSampleClock` means no sampling edge occurred during selection. `clockNotIdle` reports a clock level inconsistent with the selected mode just before CS changed. `selectAtClock`, `mosiChangedOnSample` and `misoChangedOnSample` flag critical transitions on the same sample. First check SPI mode and logic sample rate.

## Rate, confidence and pagination

`baud` comes from intervals between like sampling edges. SPI excludes intervals spanning separate selections. The decoder computes the median interval, retains periods within the greater of 25% of that median and one sample, then converts the mean retained period to a rate. Without a complete period the rate is absent. Long lows and other pauses never insert bits or trigger resampling.

`confidence` ranks candidates from 0 to 1. Complete addresses, acknowledgments, valid CS boundaries and repeatable clock periods raise the score. Sparse sampling, low data variation, noise and clipping lower it. Without a complete active CS interval the SPI score is capped at 0.55. `ambiguousModes` lists modes sharing the same sampling edge. Check bit order, word length and CS polarity against the device manual.

`offset` is a zero-based event index. `total` and `errorCount` cover the full selection. Multiple errors on one event count once. Only requested events have display fields generated, so later pages retain earlier address and word-boundary context. The standalone tests cover both CS polarities in all four modes, independent bitstreams, malformed frames and pagination of two million samples. Run them from the repository root.

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/LogicTypes.swift \
    ScopeDesk/Logic/Synchronous.swift ScopeDesk/Tests/SynchronousTests.swift -o "$out/test-Synchronous"
"$out/test-Synchronous"
BASH
```
