# FlexRay single-RXD waveform decoding

`flexray` reads a recorded digital RXD input, default A0. High indicates idle and low indicates the start of active transmission. The shared input layer handles threshold, hysteresis and manual inversion. Analysis is read-only and neither sends messages nor configures a controller. Use a transceiver's logic output. Analog BP and BM levels cannot serve as channels A and B.

## Offline example

Load the FlexRay example and analyze the full record. A0 contains 3608 samples at 80 MS/s and 10 Mbit/s, giving eight samples per bit. All three events have cycle count 8. Both header and full-frame CRCs should pass. To illustrate both checks, the synthetic waveform deliberately contains frames with both channel-specific initial values.

| First sample | Samples | Frame ID | Channel candidate | Payload (hex) | Header CRC | Frame CRC |
| ---: | ---: | ---: | --- | --- | --- | --- |
| 128 | 1,032 | 2 | A | `10 20 30 40` | `0x4A9` | `0xB0EF3E` |
| 1,288 | 1,192 | 86 | A | `53 63 6F 70 65 21` | `0x0FD` | `0x61E1B2` |
| 2,608 | 872 | 10 | B | `01 02` | `0x328` | `0xD835FE` |

## Rate and sampling

- Set `baud` to `2500000`, `5000000` or `10000000` for common [FlexRay analysis rates](https://www.teledynelecroy.com/options/productdetails.aspx?categoryid=12&groupid=88&modelid=1846). A known rate and at least four samples per bit are required. Eight or more are preferable. With `baud` omitted, the detector tries each available rate on the selection, favoring complete error-free frames and more CRC matches. Split mixed-rate recordings into separate selections.
- `details.baudSource` is `specified` for manual entry, `crc` for full-frame CRC evidence, `headerCRC` for header CRC evidence alone or `framing` for structure alone. `confidence` ranks candidates from 0 to 1. Structure alone leaves the score at zero even when a tentative rate can be reported. Very short, highly distorted or static waveforms may yield no rate.
- From a low transmission start sequence (TSS), the decoder identifies the high frame start sequence (FSS) and corrects phase at the high-low byte start sequence (BSS) before each byte. Bytes are MSB first. A low-high frame end sequence (FES) closes the frame. See [FlexRay Protocol Specification, chapter 3](https://www.plus.ac.at/wp-content/uploads/2021/02/FlexRayCommunicationSystem.pdf#page=56) and [Vector on encoding](https://certification.vector.com/mod/page/view.php?id=402). A transmitter normally uses 3…15 TSS bits. A receiver may see a shorter sequence. If a selection starts low, the decoder also tries sample 0 as a start.
- A majority vote near each bit center uses five samples at densities of eight or more samples per bit, otherwise three. `splitVotes` counts bits without unanimous votes. `votedChanges` counts decisions differing from the center sample. These describe local disagreement and cannot establish a transmission error count. Offline center voting does not simulate a particular controller's clock recovery or propagation delay.

## Events and checks

`kind=frame` indicates complete fields. Format or CRC issues still appear in `errors`. `kind=partial` means interruption or clipping. `first` and `count` cover the observed range from TSS through FES, ending at the available portion if clipped. `offset` and `limit` count frame events. Statistics and confidence describe the whole selection. A streaming consumer receives all events in order. `limit=0` without a consumer skips per-frame formatting.

| Field | Meaning |
| --- | --- |
| `headerHex`, `frameID`, `cycleCount` | Received header bytes, 11-bit frame ID and six-bit cycle count. Valid IDs are 1…2047. |
| `reserved`, `payloadPreamble`, `nullFrame`, `sync`, `startup` | Reserved bit, payload preamble indicator, null frame, synchronization and startup flags. A zero null-frame indicator on the wire gives `nullFrame=true`. Disregard its payload. |
| `payloadWords`, `payloadBytes`, `actualPayloadBytes`, `bytes` | Declared two-byte words and equivalent byte count, observed payload length and payload in wire order. Maximum 254 bytes, excluding header, CRC and line markers. |
| `tssBits`, `validBSS`, `fes` | Observed TSS duration in bits, confirmed byte start markers and valid end marker detected |
| `headerCRC`, `expectedHeaderCRC`, `headerCRCValid` | Received header CRC, recomputed value and comparison |
| `frameCRC`, `expectedFrameCRCA`, `expectedFrameCRCB`, `frameCRCValid` | Received frame CRC, values recomputed with both initial states and agreement. Omitted if the CRC field is incomplete. |
| `channel` | Frame CRC candidate `A`, `B` or `unknown`. A single RXD input cannot confirm the physical wiring. |

The header check covers 20 bits comprising the sync and startup flags, frame ID and declared length. CRC-11 uses polynomial low bits `0x385` and initial value `0x01A`. CRC-24 starts at the reserved bit and covers the five-byte header and entire payload, including the wire header CRC. The polynomial low bits are `0x5D6DCB`. A and B use `0xFEDCBA` and `0xABCDEF` respectively. Both checks are MSB first with no reflection or final XOR. See [FlexRay Protocol Specification, chapter 4](https://www.plus.ac.at/wp-content/uploads/2021/02/FlexRayCommunicationSystem.pdf#page=93) and [Vector on headers](https://certification.vector.com/mod/page/view.php?id=400).

`details.validFrames` counts error-free frames. `headerCRCMatched` and `crcMatched` are independent counters. A full-frame match also increments `channelA` or `channelB`. A frame CRC can pass even with a bad header CRC. Inspect both checks and `errors`.

## Errors and recovery

- `tss`, `fss`, `bss` and `fes` flag the corresponding markers. After one damaged BSS the decoder can try to resynchronize at the next byte. A long high interruption restarts the search for a frame. An unreliable start and two failed CRCs cause the candidate to be ignored.
- `truncated` means an incomplete frame. `length` means the declared length disagrees with the observed end. `headerCRC` and `frameCRC` mark failed checks. `frameID`, `startupWithoutSync` and `nullPayload` indicate ID zero, startup without sync and nonzero data in a null frame. The reserved bit participates in the frame CRC. Setting it alone causes no error.
- After a failed full-frame CRC the decoder uses the CRC difference to search for a single-bit candidate. It returns `singleBitIndex`, `singleBitField` and `singleBitChannel` only if exactly one flip would satisfy the header CRC, actual payload length and one channel's frame CRC. Index 0 is the reserved bit. Count header, payload and frame CRC in wire order, excluding line markers. Multiple errors can produce the same difference. The diagnostic retains the original bytes and all errors. Hypothetical corrections are never reported as observations.
- The decoder leaves static or dynamic slot assignment, cluster scheduling, network management vector length and message ID unspecified. It excludes dynamic trailing sequences (DTS), wakeup and collision avoidance symbols. Electrical compliance and controller acceptance rules are outside this offline analysis.

[FlexRayTests](../../../Tests/FlexRayTests.swift) cross-checks public [CRC-11](https://reveng.sourceforge.io/crc-catalogue/1-15.htm#crc.cat.crc-11-flexray) and [CRC-24 A/B](https://reveng.sourceforge.io/crc-catalogue/17plus.htm#crc.cat.crc-24-flexray-a) vectors. Independent tests cover all three rates, fractional sampling clocks, maximum payload, individual bit flips, recovery after clipping, square waves, streaming and deep pagination over two million samples. Add `--extended` for 1000 deterministic random-signal tests.
