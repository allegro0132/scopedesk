# Classical CAN waveform decoding

Select an RXD logic waveform containing complete messages. Recessive is high and dominant is low. The shared logic input layer handles threshold, hysteresis and inversion. The decoder uses one input with a known sample rate. It cannot directly interpret CAN_H and CAN_L differential voltages. All decoding is offline.

## Quick check

`LogicDecode.canExample()` provides 4540 synthetic samples on A0. At 10 MS/s and 500 kbit/s there are 20 samples per bit. Each of the three idle intervals before, between and after the frames lasts 16 recessive bits. Automatic detection on the full selection should yield two error-free data frames.

| Format | ID | Payload (hex) | CRC-15 | ACK | Stuff bits | First sample | Samples |
| --- | --- | --- | --- | --- | ---: | ---: | ---: |
| Standard | `0x123` | `11 22 00 FF` | `0x691F` | Yes | 5 | 320 | 1620 |
| Extended | `0x18DAF110` | `DE AD BE EF` | `0x0E92` | Yes | 2 | 2260 | 1960 |

In the first frame, the final stuff bit immediately follows the last CRC sequence bit. The demo stores a fixed wire bitstream. The tests independently generate a reference using GF(2) polynomial long division and compare sample by sample.

## Settings and detection

- Set `baud` to a known rate from 1 to 1000000 bit/s. Each bit needs 4…2,000,000 samples. For sparse sampling or substantial edge jitter, check the rate and zoom in to verify the waveform.
- If `baud` is omitted, up to 2048 edge intervals distributed across the selection are fitted to runs of 1…5 bits. Common rates are also tested. For each candidate, the detector tries up to 24 frame starts distributed through the selection. A matching CRC takes priority over an interval fit. Once the rate is chosen, decoding scans the entire selection.
- Each transition corrects phase, with a tolerance of 30% of nominal bit duration. This offline tolerance does not model a particular CAN controller's sample point, synchronization jump width or error counters.
- `details.baudSource` is `specified` for manual entry, `crc` for estimates with CRC support or `edges` for waveform and framing evidence alone. If the rate is unavailable, the result omits it and gives a `reason`. Very short, noisy or mixed-rate captures can defeat detection. Narrow the selection and set the rate manually.
- `confidence` is a heuristic from 0 to 1. Complete valid frames rank highly. Edges alone or partial structures score lower. Scores, `total` and `errorCount` cover the entire selection. Pagination affects only returned events. Internal detection uses `limit = 0` to skip event formatting.

## Frames and errors

A complete event spans the SOF falling edge through the seventh EOF bit, excluding intermission. If the selection starts low, sample 0 is also tried as a start. Check the CRC to rule out a mid-frame start. With no later edge, the bit period determines the estimated end. Interrupted and malformed events cover only the part examined.

| Field | Meaning |
| --- | --- |
| `kind` | `data` for a data frame, `remote` for a remote frame, `partial` for an incomplete or interrupted frame, `unsupported` for formats beyond Classical CAN |
| `fields.format`, `id`, `rtr` | `standard` uses an 11-bit ID and `extended` a 29-bit ID. RTR 1 requests data. |
| `fields.dlc`, `bytes` | DLC retains the raw four-bit code. A Classical CAN data frame carries up to eight bytes. A remote frame retains the requested DLC and has an empty payload. |
| `fields.crc`, `expectedCRC`, `crcOK` | Received CRC, recomputed CRC and agreement |
| `fields.ack` | `true` when a dominant bit is observed in the ACK slot. This cannot identify the acknowledging node. |
| `fields.wireBits`, `stuffBits` | Completed wire bits and the number of validated stuff bits among them |

Inspect `errors` for each event. Even a frame read through EOF can contain errors.

- `timing` marks an edge away from the expected bit boundary. `truncated` means sampling ended before the message did.
- `stuff` marks a missing complementary bit after five identical bits. An error flag can also trigger this check. The decoder does not separately classify error frames, overload frames or reasons for retransmission.
- `srr` and `reserved` flag an invalid extended-frame SRR or reserved bit. `crc` marks a failed check and `noAck` an unobserved acknowledgment.
- `crcDelimiter`, `ackDelimiter` and `eof` flag a dominant bit in a fixed-format field. All seven EOF bits are checked strictly. `intermission` indicates the next frame began too early.
- `unsupportedFD` marks a recessive bit at the FDF position of a data frame. Decoding stops there, leaving CAN FD's switched section, longer payload and CRC uninterpreted. A single bit error can also cause this indication.

## References and tests

[NI-XNET frame formats](https://www.ni.com/docs/en-US/bundle/ni-xnet/page/can-frames.html) and [TI SPRA890A, section 2](https://www.ti.com/lit/an/spra890a/spra890a.pdf) give the standard and extended bit layouts. [CiA on Classical CAN](https://www.can-cia.org/can-knowledge/can-cc) covers ACK, the three-bit intermission and bit stuffing. DLC 9…15 maps to eight bytes per [Microchip's encoding table](https://onlinedocs.microchip.com/oxy/GUID-D6315DA4-4399-4D39-80F4-F1F66A173640-en-US-4/GUID-A706C28E-8EC4-4CB2-AC6F-D2F0B6233CE5.html).

Destuffing runs from SOF through the end of the CRC sequence. The CRC delimiter and later fields are left intact. Per [CiA's CRC polynomial](https://www.can-cia.org/can-knowledge/cyclic-redundancy-check-crc-in-can-frames), use the lower 15 bits `0x4599`, an initial register of zero and the destuffed SOF, arbitration, control and actual data bits in wire order. See [CiA on CAN FD](https://www.can-cia.org/can-knowledge/can-fd-the-basic-idea) for FDF placement and format differences.

Run `bash ScopeDesk/test.sh` from the repository root. Then `build/ScopeDesk/test-CAN --large` adds two million samples of noise, dense repeated frames, deep pagination and 240 fractional-bit-duration cases. No test accesses hardware.
