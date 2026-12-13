# I²C registers, SMBus and PMBus

All three views use `data` for SDA and `clock` for SCL, with the same [I²C edge and acknowledgment decoder](Synchronous.md). The examples use synthetic A0 and A1 waveforms at 10 MS/s with SCL at 400 kHz. Switch to `i2c` on the same selection to verify individual starts, addresses and acknowledgments.

## Inspect a result

Open the `pmbus` demo and request `offset=2`, `limit=1`. The page shows a single READ_VOUT while the decoder still reads the preceding PAGE and VOUT_MODE.

| Returned field | Expected value | Meaning |
| --- | --- | --- |
| `kind`, `bytes` | `readWord`, `[128, 2]` | Low byte first on the wire |
| `fields.address`, `fields.page` | `0x40`, `0` | Seven-bit address and current device page |
| `command`, `commandName` | `0x8B`, `READ_VOUT` | Command code and standard name |
| `pec`, `pecOK` | `0xF4`, `true` | Check covers both address directions and the complete body |
| `raw`, `number` | `0x0280`, `640` | Original word in hex and unsigned decimal |
| `format`, `formatSource` | `ULINEAR16`, `VOUT_MODE` | Voltage format observed for the same device and page |
| `mantissa`, `exponent` | `640`, `-9` | 640 × 2⁻⁹ |
| `engineeringValue`, `unit` | `1.25`, `V` | Converted value |

Starting with `address`, all table fields are strings inside `fields`. An event's `first` and `count` give the starting sample and span of the whole operation, including a linked preceding write. Beginning with the address byte, `acks` uses `A` and `N` per byte for ACK and NACK, with `|` between segments. `finalAck=NACK` is normal at read termination. A target rejecting an address or write data gives `targetNACK`.

`total`, `errorCount`, `firstErrorOffset` and confidence cover the entire selection. `limit=0` retains only statistics while a streaming export still receives every event. `details.transactions` comes from the underlying I²C decoder. Combining separate writes and reads can give fewer events than transactions. Changing the time window rebuilds context. Pointers, PAGE, QUERY and voltage modes outside the window are unavailable.

## I²C registers

`i2creg` interprets the initial write segment using the device layout you choose. `registerBytes` accepts 1…4, default 1. `registerLittleEndian` and `dataLittleEndian` control address and data byte order independently. Both default to big-endian. They leave the bit order within a wire byte unchanged. `register` and `registerNumber` give the pointer in hex and decimal. `bytes` preserves wire data order. For 1…8 complete data bytes, `raw` and `number` provide direct values. Longer data retains the byte sequence.

| Observed sequence | Interpretation |
| --- | --- |
| Write address, pointer, repeated START, read same address | `read` with `link=repeatedStart` |
| Write address, pointer, STOP, next transaction reads same address | `read` with `link=separateStop` and `ambiguity=separatePointer` |
| Write address, pointer, remaining data | `write` with remaining data as payload |
| Pointer write alone, no subsequent match | `pointer` with `pointerOnly`, also emitted at the selection end |
| Direct read or 10-bit read preamble with no pointer | `read` with `registerUnknown` |
| Write address only | `probe` with `noRegister` |

Both 7- and 10-bit addresses are supported. Only an acknowledged preceding write exactly as long as the configured pointer width qualifies. Another address or operation, a NACK or a damaged prefix clears the association. A STOP between consecutive transactions leaves uncertainty because pointer retention depends on the device. The decoder does not infer automatic increment, page wrap or vendor register names. See [NXP UM10204, section 3.1.10](https://www.nxp.com/docs/en/user-guide/UM10204.pdf#page=13) and the persistent pointer in the [TI TMP102 data sheet, page 11](https://www.ti.com/lit/ds/symlink/tmp102.pdf#page=11).

## SMBus

`smbus` uses seven-bit addresses and decodes common operations per [SMBus 3.3.1, sections 6.4 and 6.5](https://www.smbus.org/specs/SMBus_3_3_1_20241020.pdf#page=36). A command read requires a command write, repeated START and read from the same address. An intervening STOP splits the operations.

- `quick` uses the address read/write bit. `sendByte` and `receiveByte` transfer one byte. A Host Notify write to host address `0x08` gives `sourceAddress` and a status word.
- `readByte`, `writeByte`, `readWord`, `writeWord` and 32- or 64-bit reads and writes assemble unsigned values low byte first. `processCall` reports the written `writeRaw` and `writeNumber` separately from the returned `raw` and `number`.
- `blockWrite`, `blockRead` and `blockProcessCall` check the count bytes. A one-way block contains 0…255 bytes. Both payloads of a block process call together may contain up to 255 bytes. `bytes` concatenates the write then read payloads. `writeCount` and `readCount` identify the boundary. Commands, counts, addresses and PEC are excluded.
- Several interpretations may fit the same bytes. A two-byte reply starting with 1 could be a word read or a one-byte block read. Without additional device command constraints, short fixed lengths favor byte, word or Process Call. When length coincides with 32- or 64-bit operations and the count fits, a block takes priority. `ambiguity` retains other possible interpretations.

PEC uses MSB-first CRC-8 with `x⁸ + x² + x + 1` and initial value 0. It covers the initial address, direction bit, command, count, body and the address after a repeated START. START, STOP, acknowledgments and PEC itself are excluded. Quick Command and Host Notify carry no PEC. Check the Read Word vector `16 0E 17 8C 86` against [TI, SMBus Made Simple, page 12](https://www.ti.com/lit/an/slua475/slua475.pdf#page=12). The result is `D8`.

| `pec` option | Behavior |
| --- | --- |
| `auto` | Compare possible frame layouts with and without PEC. If only the PEC length fits, a mismatch still reports `pec`. If both fit, a match extracts PEC and notes the alternative. A mismatch preserves the last byte and marks `possibleBadPEC`. |
| `required` | Check the last byte as PEC. Missing or mismatched checks yield `missingPEC` or `pec` except on operations ineligible for PEC. |
| `off` | Retain the final byte without checking it. |

One CRC match can be coincidental. Select the device policy explicitly when known. When present, `pec`, `expectedPEC` and `pecOK` are the received value, calculated value and comparison. `details.crcMatched` counts only successful checks with no other errors.

## PMBus

`pmbus` refines SMBus interpretation using the protocol type, direction and width of known commands. Supported standard commands include PAGE, CLEAR_FAULTS, QUERY and common VOUT, STATUS, READ and MFR commands. See the [PMBus public archive](https://pmbus.org/specification-archives/) and [Part II 1.3.1, chapters 7, 8, 11, 17 and 18 and command tables](https://pmbusprod.wpenginepowered.com/wp-content/uploads/2022/01/PMBus-Specification-Rev-1-3-1-Part-II-20150313.pdf). Unknown commands retain their raw values and `unknownCommand`.

- Ordinary measurement words require a confirmed numeric format. A QUERY result for the same address, PAGE and command takes priority. Set `pmbusLinear=true` only if the device manual confirms LINEAR11 for general measurement words. Otherwise missing evidence gives `needNumericFormat`. LINEAR11 uses a two's-complement mantissa in the low 11 bits and a two's-complement exponent in the high five. Multiply the mantissa by two raised to that exponent.
- Voltage format follows VOUT_MODE for the same address and PAGE. In absolute linear mode, READ_VOUT and VOUT_COMMAND use unsigned 16-bit mantissas. VOUT_TRIM and VOUT_CAL_OFFSET use signed 16-bit mantissas. The low five bits of VOUT_MODE give a two's-complement exponent. If the setting was outside the capture, supply `pmbusVoutExponent` from the manual in −16…15. Missing exponent yields `needVoutMode`.
- If PAGE is unseen, settings are tracked under an unspecified page per device with no assumption of page 0. No speculative engineering values are returned for PAGE `0xFF`, relative mode, VID, DIRECT, IEEE floating point, vendor formats, unsupported queries or failed checks. Restores, nested page writes and damaged configuration transactions can invalidate previous settings.
- STATUS_BYTE, STATUS_WORD and common detailed statuses list set bits in `flags`. `statusAction` distinguishes status readback from a write mask. A manufacturer string block yields `text` only for entirely printable ASCII.

Only visible operations are interpreted. The decoder does not emulate device state machines or group commands. Errors such as `shortRegister`, `protocolLength`, `commandShape`, `unsupportedRestart`, `missingACK` and `missingSTOP` remain on the relevant events. If payload separation is unreliable, `rawData=true` indicates retained raw data bytes from complete acknowledgment cycles. Each I²C segment buffers up to 1024 data bytes. Excess data yields `dataClipped` and `wireDataCount`. Switch to raw I²C for byte-level inspection.

## Examples and independent tests

| Demo | Samples | Expected results |
| --- | ---: | --- |
| `i2creg` | 4521 | Four operations including two repeated-START reads and one separate read |
| `smbus` | 12529 | Nine operations, eight matching PECs, beginning with Quick Command |
| `pmbus` | 17148 | Eleven operations and eleven matching PECs. Offsets 2, 4, 6 and 8 give 1.25 V, 3.25 A, 25.5 °C and 12 V respectively. |

Run the following from the repository root. The tests cover four pointer widths, both byte orders, 10-bit addressing, PEC ambiguity and errors, the 255-byte boundary, PAGE isolation, format invalidation, pagination, streaming export and two-million-sample records.

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/{LogicTypes,Synchronous,Management}.swift \
    ScopeDesk/Tests/ManagementTests.swift -o "$out/test-Management"
"$out/test-Management"
BASH
```
