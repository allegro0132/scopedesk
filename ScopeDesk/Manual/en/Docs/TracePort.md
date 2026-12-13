# SWO and ITM trace decoding

`swo` reads one digital waveform in the selection, default A0. It handles a single ITM/DWT source routed directly to SWO. A known sample rate supplies wire timing. Analysis is fully offline and neither connects to nor configures a target board.

## Line encoding and rate

`swoEncoding` selects the physical encoding. Set `baud` in data bits per second or leave it blank for estimation. Both encodings transmit each byte LSB first. See [Arm CoreSight Components TRM, SWO physical protocol table](https://support.arm.com/documentation/ddi0314/h/Serial-Wire-Output/SWO-trace-port/Physical-pin-protocol) for levels.

| Encoding | Idle and framing | Minimum samples per bit | Estimation |
| --- | --- | --- | --- |
| `nrz` (default) | High idle, UART 8N1 | 4 | Prefer the total duration of the 50 bits in the first five consecutive zero bytes of a sync packet. Otherwise fit edge intervals. |
| `manchester` | Low idle, high-low start, 1…8 bytes, low-low stop. High-low is 1 and low-high is 0. | 8 | Fit half-bit and full-bit durations to edge intervals. Correct the sampling position at each mid-bit transition. |

`details.baudSource` is `specified`, `sync` or `edges`. `samplesPerBit` gives sampling density. Manchester `groups` counts only complete valid groups. Their boundaries need not align with ITM packets. Clipping, long idle or highly repetitive data can prevent rate estimation or cause a harmonic estimate. Specify the known rate when available. `confidence` weighs line quality, sync, valid source packets, port 0 text and the error fraction for candidate ranking.

## Events and fields

Packet formats follow the [Armv7-M Architecture Reference Manual DDI 0403E.e, appendix D4.2](https://www.pjrc.com/teensy/DDI0403Ee_arm_v7m_ref_manual.pdf#page=782) and [DWT definitions in D4.3](https://www.pjrc.com/teensy/DDI0403Ee_arm_v7m_ref_manual.pdf#page=790). See also [Arm's architecture reference manual](https://documentation-service.arm.com/static/5f8fedcbf86e16515cdbf30f#page=934). Event `first` and `count` locate the corresponding wire samples in the selection. `bytes` retains the payload in transmission order, excluding `fields.header`. `offset` and `limit` are event counts. Pagination preserves earlier synchronization and port state. Statistics cover the entire selection.

| Event | Interpretation |
| --- | --- |
| `sync` | At least five `00` bytes followed by `80`. `zeroBytes` gives the count. Sync resets the port page to zero. |
| `stimulus` | Software stimulus packet. `port` equals the page number times 32 plus the source number. `value` is a one-, two- or four-byte little-endian value. `text` appears if the entire packet is printable. |
| `extension` | Short software-source extension sets `page`. Other extensions retain numeric `source` and `extension`. |
| `hardware` | DWT `sourceID`, `type` and `value`. Supported information includes event-counter flags, exception numbers and entry/exit actions, PC samples, sleep, comparator number, PC, low address bits and data read/write values. |
| `localTimestamp` | `deltaTicks` is the local timestamp increment for `LTS1` or `LTS2`. `tc` values 0, 1, 2 and 3 mean synchronous, delayed timestamp, delayed data and both delayed. |
| `globalTimestamp` | `GTS1` supplies `lowBits`, `bitCount`, `clockChanged` and `wrap`. `GTS2` supplies `highBits` and total `timestampWidth` of 48 or 64 bits. |
| `overflow` | ITM reports lost trace information. This counts as an error, with the exact number of lost packets unknown. |
| `partial`, `reserved`, `transport` | Incomplete packet, reserved header or line error. Inspect `errors` for `truncated`, `framing`, `break`, `manchester`, `missingStop` and other details. |

`details.ports` lists observed software ports numerically. `text0` previews up to 256 bytes of port 0 ASCII including tabs and line breaks. `text0Bytes` counts all eligible bytes. `text0Truncated` marks a clipped preview. A packet failing the text check contributes its full byte count to `binary0Bytes`. The preview skips other ports, binary packets and errors. Inspect events and raw payloads for packet-level analysis.

## Interpretation limits

- Decoding can start without synchronization. The initial port page is 0. `fields.synchronized=false` means there has been no prior valid sync or a decoding error has occurred since the latest sync. If the selection begins mid-packet, prefer events after the next sync.
- The decoder recognizes byte-aligned ITM synchronization. It excludes non-byte-aligned realignment, TPIU multisource demultiplexing, ETM instruction streams and symbol-table mapping. Partial DWT addresses retain only the observed low bits.
- The capture sample clock is independent of the target trace clock. Timestamps remain raw counts and partial fields. The decoder does not infer target clock frequency, absolute time or missing global upper bits.

The offline demo generates 1 Mbit/s NRZ at 10 MS/s. Its 20 events include sync, `ScopeDesk SWO\r\n` on port 0, a local timestamp, `0x1234` on port 2, exception 15 entry and a timestamp increment of 201. [TracePortTests](../../../Tests/TracePortTests.swift) covers both encodings, all group lengths, noninteger sample ratios, clipping and error recovery, pagination, streaming and two million samples. Add `--extended` for 2000 deterministic noise tests.
