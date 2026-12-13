# UART, RS-232 and LIN decoding

The [serial decoder](../../../Logic/Serial.swift) operates on a single logic waveform with a known sample rate. It reads only the selection. Each event's `first` is the first sample and `count` is its length, covering `[first, first + count)`. The decoder counts from sample 0 of the selection. The shared logic layer converts indices to the full frame. Pagination uses `offset` and `limit` in events. `total`, `errorCount` and `confidence` always describe the whole selection. `errorCount` counts events with errors, even when one frame has several diagnostics.

## Line levels and timing

| Protocol | Raw idle | Data bits | Parity | Stop bits |
| --- | --- | --- | --- | --- |
| UART | High | 5…8 | `none`, `odd`, `even` | 1 or 2 |
| RS-232 | Low | 5…8 | `none`, `odd`, `even` | 1 or 2 |
| LIN | High | 8 | None | 1 |

All three are LSB first. At the electrical RS-232 line, a negative level represents logic 1, so the decoder inverts polarity internally. Select UART for a recording taken on the logic side of a transceiver. Manual inversion in the shared logic layer applies independently. See [Microchip USART frame formats](https://onlinedocs.microchip.com/oxy/GUID-2BBF0A73-A043-4A40-A6CA-0FF154E4BFFE-en-US-11/GUID-7BA3A2AA-EFBF-4C3A-BB96-17B8A413DE69.html) and [TI RS-232 FAQ, section 1](https://www.ti.com/lit/an/slla544/slla544.pdf#page=2).

Capture at least four samples per bit. Set `baud` when known. Otherwise LIN first estimates bit duration from alternating edges of `0x55` after the break. Other cases use edge intervals. The decoder fits integer multiples of bit duration to up to 2048 intervals and tests candidates using stop bits and parity. Within sample quantization uncertainty, estimates may snap to a standard baud rate with at most 0.8% tolerance. A fractional bit duration locates samples within each frame. Each start bit resynchronizes the decoder and a majority vote uses the center sample and its two neighbors. See [ADI on UART clock accuracy](https://www.analog.com/en/resources/technical-articles/determining-clock-accuracy-requirements-for-uart-communications.html).

`baudSource` is `specified`, `sync` or `edges`. `samplesPerBit` gives the sample density. Check `details.reason` for missing transitions, unavailable rates, absent start bits or a missing LIN break. `ignoredGlitches` counts rejected narrow start pulses. `offGridEdges` counts transitions away from expected bit boundaries within frames. `confidence` is a heuristic from 0 to 1. Valid byte or frame ratios, misaligned edges, repeated symbols and sample size affect it. A clock can look like repeated `0x55` bytes. Verify short or repetitive captures with a known rate. A score cannot establish the physical interface type.

## UART and RS-232 events

- `byte` contains one numeric byte. `value` shows it in hex and `fields.ascii` shows printable characters. With parity enabled, `fields.parityBit` contains the observed bit. The `errors` entries `parity` and `framing` flag parity and stop-bit errors respectively. The observed data remains available.
- `break` indicates a logical low spanning a complete word. `fields.bits` gives the observed duration. Each break counts separately without generating a stream of bad bytes. See [Microchip Receive Break](https://onlinedocs.microchip.com/oxy/GUID-FE7C04FE-3F77-40DF-9EBC-0B59D367E555-en-US-4/GUID-786D5D95-C285-4A05-AF2D-BBF3684E9933.html).
- `truncated` means the end of the selection or a subsequent break cut off a word. Missing data is never zero-filled. If the first selected sample is already logically low, the first event carries `startObserved=false` because the start edge may precede the selection.

## LIN events

Each observed break produces a `frame`, from the start of the break through the final byte's stop bit, including interbyte idle. Receive detection starts at 11 low bits. A transmitter should send at least 13 low bits and a high delimiter of at least one bit. The sync byte is `0x55`. The lower six bits of the protected identifier (PID) are the ID. Both protection bits are checked independently. See [LIN 2.2A, section 2.3.1](https://www.lin-cia.org/fileadmin/microsites/lin-cia.org/resources/documents/LIN_2.2A.pdf#page=29).

`bytes` contains only the 1…8 payload bytes. `fields` also lists `sync`, `id`, `pid`, `breakBits`, `delimiterBits`, `checksum` and `checksumModel`. The `classic` checksum complements the data sum with end-around carry. The `enhanced` checksum includes the PID in the sum. IDs `0x3C` and `0x3D` require the classic checksum and eight data bytes. See [LIN 2.2A checksums](https://www.lin-cia.org/fileadmin/microsites/lin-cia.org/resources/documents/LIN_2.2A.pdf#page=32) and [diagnostic frames](https://www.lin-cia.org/fileadmin/microsites/lin-cia.org/resources/documents/LIN_2.2A.pdf#page=37).

The decoder does not load a network LDF. A new break or the end of the selection bounds a response. The last byte of a complete response is treated as the checksum. Ordinary IDs are checked against both models. The decoder never searches a longer response for a coincidentally valid short prefix. Clipping exactly at a byte boundary can present as a checksum error or even look like a valid shorter payload. `lengthSource=observed` means length was inferred from the recording. Higher-level diagnostic messages are not reassembled.

| Error | Check |
| --- | --- |
| `shortBreak`, `delimiter` | Break or delimiter too short |
| `sync`, `pidParity`, `reservedId` | Incorrect sync, protection bits or reserved ID |
| `framing`, `truncated` | Invalid byte stop bit or incomplete recording |
| `length`, `diagnosticLength` | Payload over eight bytes or wrong diagnostic length |
| `checksum` | Checksum mismatch. Inspect `expectedClassic` and, where applicable, `expectedEnhanced`. |

## Offline checks

The demos use A0 at 10 MS/s. UART and RS-232 both use 115200 8N1. They read `ScopeDesk UART` and `ScopeDesk RS232` respectively, with a trailing CR/LF. LIN runs at 19200. The first frame has ID `0x12`, payload `34 56 78 9A` and enhanced checksum `CF`. The second has ID `0x31`, payload `4A 55 93 E5` and classic checksum `E6`.

From the repository root, run these Bash commands to verify 24 serial configurations, both physical polarities, valid and damaged LIN frames, two-million-sample pagination and 5000 reproducible combinations of bit duration and payload. The tests use synthetic bitstreams only.

```bash
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" -O -whole-module-optimization \
  ScopeDesk/Logic/LogicTypes.swift ScopeDesk/Logic/Serial.swift \
  ScopeDesk/Tests/SerialTests.swift -o "$out/test-Serial"
"$out/test-Serial" --extended
```
