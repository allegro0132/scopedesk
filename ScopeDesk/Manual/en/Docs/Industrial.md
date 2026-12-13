# Modbus RTU and DMX512

The [decoder](../../../Logic/Industrial.swift) reads one logic-side waveform from a transceiver. It expects high idle, LSB first and a known sample rate of at least four samples per bit. Use the shared `inverted` option if needed. Both protocols use [UART center sampling and clock fitting](Serial.md), analyze only the current selection and send nothing to the bus.

Each event's `first` is the first sample and `count` the span in samples. The decoder counts from the selection start. The shared logic layer converts to full-frame coordinates. `offset` and `limit` count events. Pagination and score-only `limit=0` both scan the full selection. `total`, `errorCount` and `confidence` are independent of page position. `errorCount` counts events with errors. The score weighs valid frames or packets, the proportion of valid slots, edge timing and glitches to rank candidates.

## Modbus RTU

`bus=modbus` uses eight data bits, `none`, `even` or `odd` parity, and one or two stop bits. If `baud` is omitted, edges supply the estimate. Match parity and stop bits to the recording. The demo uses 8N1 for compatibility. The [Modbus serial line guide V1.02, section 2.5.1](https://www.modbus.org/file/secure/modbusoverserial.pdf#page=12) specifies 11-bit characters, defaulting to 8E1 with 8O1 and 8N2 alternatives.

| Baud rate | Maximum intercharacter silence t1.5 | Minimum interframe silence t3.5 |
| --- | --- | --- |
| Up to 19200 | 1.5 configured character times | 3.5 configured character times |
| Above 19200 | 750 µs | 1750 µs |

Silence is measured from the end of the preceding stop bit to the next start bit. Boundaries allow one sample of quantization error. A gap above t1.5 but below t3.5 yields `interCharacterGap`. The pieces are never accepted as separate valid frames. `details` includes `timing`, `t15Samples`, `t35Samples` and `validFrames`. Insufficient silence at the selection edges produces `silenceBefore=false` or `silenceAfter=false`. The visible message is still checked. See [framing and CRC rules](https://www.modbus.org/file/secure/modbusoverserial.pdf#page=13).

Each `frame` spans the first start bit through the last stop bit. `bytes` retains the full application data unit including address, function code and CRC-16/MODBUS with the low byte first. `fields.length` counts complete bytes. A length outside 4…256 yields `length`. At most the first 256 bytes are retained. The decoder skips CRC on prefixes of truncated, break-interrupted or oversized frames. Ordinary frames report `crc` and `crcOK`. A mismatch adds `expectedCRC` and the `crc` error. Stop-bit, parity and incomplete-word errors are `framing`, `parity` and `truncated`.

`address` is decimal. Address 0 is broadcast and 1…247 are individual stations. `function` is hexadecimal. The following functions follow [Modbus Application Protocol V1.1b3, chapter 6](https://www.modbus.org/docs/Modbus_Application_Protocol_V1_1b3.pdf#page=15). The [Modbus Organization specification index](https://www.modbus.org/modbus-specifications) also lists the source documents.

| Function | Decoded information |
| --- | --- |
| `01`, `02`, `03`, `04` | Read coils, discrete inputs, holding registers or input registers. Requests list `startAddress` and `quantity`. Replies list `byteCount` and, for registers, quantity and `registers`. |
| `05`, `06` | Write one coil or register. Address and `value` are shown. A unicast request and its normal echo are identical, giving `direction=requestOrEcho`. |
| `0F`, `10` | Write multiple coils or registers. Both include address and quantity. Requests add byte count. A `10` request includes a register preview. |
| High bit set | Exception replies include `requestFunction` and `exception`. A well-formed exception does not count as a physical decode error. |

`startAddress` is zero-based. Registers are unsigned 16-bit values, high byte first. `registers` previews up to eight values separated by commas. Read remaining data in `bytes`. One line cannot always reveal direction. A bit-read reply containing three data bytes can resemble a request, so `direction=ambiguous`. Other functions retain raw data and CRC with `direction=unknown`. The decoder neither pairs requests with replies nor infers device-specific register maps. `quantity`, `addressRange`, `byteCount`, `broadcast` and `coilValue` flag the corresponding invalid quantities, address ranges, byte counts, broadcasts or coil values.

## DMX512-A

`bus=dmx512` is fixed at 250000 baud, 8N2, with a minimum rate of 1 MS/s. The decoder looks for a low lasting roughly 11 bits or more as a break candidate, then checks the break and high Mark After Break (MAB). Isolated bytes before the first candidate lack slot context and are skipped. No candidate gives `reason=noBreak`. If the record starts partway through a low, `startObserved=false` indicates that only the visible break duration is known.

Timing follows [ANSI E1.11-2024, tables 6 and 7 and section 9.1](https://tsp.esta.org/tsp/documents/docs/ANSI%20E1.11%20-%202024.pdf#page=30). Lower limits are converted to samples and rounded down. `timing=receiverOnly` marks a duration within receiver limits but outside the transmitter range.

| Interval | Receiver criteria | Transmitter range |
| --- | --- | --- |
| Break | At least 88 µs, below 1 s | At least 92 µs, below 1 s |
| MAB | At least 8 µs, below 1 s | At least 12 µs, below 1 s |
| Between two observed break starts | 1196 µs to 1.25 s | 1204 µs to 1 s |

Per the [slot format](https://tsp.esta.org/tsp/documents/docs/ANSI%20E1.11%20-%202024.pdf#page=26) and [packet length rules](https://tsp.esta.org/tsp/documents/docs/ANSI%20E1.11%20-%202024.pdf#page=28), a packet contains one `startCode` event and 0…512 `slot` events. Each covers the corresponding 11-bit word with one observed value in `bytes`. `packet` starts at 1. `slot` starts at 0 for the start code. `startCode` is hexadecimal. Nonzero start codes are retained without interpreting their higher-level protocols. Each break resets slot counting. `details.packets` counts candidates and `validPackets` counts packets with all visible slots passing checks.

A start code also carries `breakSamples`, `mabSamples`, `breakUS` and `mabUS`. A visible preceding packet can supply `breakToBreakUS` and the idle time `mbbUS` from its last word to this break. A missing start code produces a separate `break` event with `missingStartCode`. Timing errors include `shortBreak`, `shortMAB`, `breakToBreak` and `timeout`. A missing stop bit in either position gives `framing`. After a bad startup sequence or slot, later slots in that packet are marked `discarded` and retain their observed values for inspection. Slots above 512 get `slotOverflow`. Incomplete slots get `truncated` with empty `bytes`. Very short breaks, lows merged with a start bit and clipping at exact word boundaries can be ambiguous.

## Offline checks

Both demos use A0 at 10 MS/s. Modbus uses 19200 8N1. At station 1 a `03` request reads two holding registers starting at address 0. The reply contains 10 and 20. The DMX512 demo has a 100 µs break, 12 µs MAB, zero start code and 512 slot values rising from 0 to 255 and falling from 255 to 0. For one packet, `offset=511` and `limit=2` return slots 511 and 512 with values 1 and 0.

Run these Bash commands at the repository root. Independent synthetic waveforms test character settings, boundary gaps, CRC, damaged frames, long-packet pagination, two million samples and 2000 random-noise cases.

```bash
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" -O -whole-module-optimization \
  ScopeDesk/Logic/{LogicTypes,Serial,Industrial}.swift \
  ScopeDesk/Tests/IndustrialTests.swift -o "$out/test-Industrial"
"$out/test-Industrial" --extended
```
