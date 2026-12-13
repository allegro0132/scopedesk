# ISO CAN FD

Choose `canfd` and use one RXD waveform with high recessive and low dominant levels. The sample rate must be known. Invert the input in the shared logic settings for recordings with reversed polarity. The decoder handles standard and extended data frames and skips recognized Classical CAN headers. For Classical CAN data and remote frames, select [Classical CAN](CAN.md). Early non-ISO CAN FD, CAN XL and differential-voltage diagnostics are outside its scope.

## Offline example

`LogicDecode.canFDExample()` supplies 6265 samples on A0 at 10 MS/s. Both frames use 500 kbit/s arbitration and have ACK. The payload ranges below are ascending hexadecimal bytes.

| First sample | Samples | ID | BRS | ESI | DLC | Payload | Data rate | CRC |
| ---: | ---: | --- | ---: | ---: | ---: | --- | --- | --- |
| 320 | 3320 | Standard `0x123` | 0 | 0 | 9 | 00…0B | 500 kbit/s | CRC-17 `0x17058` |
| 3960 | 1985 | Extended `0x18DAF110` | 1 | 1 | 11 | 00…13 | 2 Mbit/s | CRC-21 `0x024649` |

## Rates and timing

- Set `baud` and `dataBaud` independently or let the decoder estimate either or both. Arbitration supports 1…1000000 bit/s. Data rate must be at least the arbitration rate. A bit period needs 4…2,000,000 samples. The selection is limited to two million samples.
- Automatic detection fits arbitration edge intervals and checks common rates. For each candidate the decoder tries up to 16 headers across the selection. It fits the high-speed section independently using post-switch edges. Preference goes to candidates with valid CRCs, correct structure and matching overall duration. Short frames, low sampling density, glitches or mixed rates may be ambiguous. Narrow the selection and enter the rates manually.
- With BRS 0, the entire frame uses the arbitration rate. With BRS 1, the rate switches at the sample points of BRS and the CRC delimiter. These two mixed-duration bits together span one full bit period at each rate. The decoder infers durations from the start of BRS and later falling edges, then checks stuffing, CRC and trailer structure to resolve ambiguity. The demo's sample points are 80% and 60%, producing mixed bits of 18 and 7 samples. See [Microchip bit timing](https://onlinedocs.microchip.com/oxy/GUID-BA964748-63AC-4D4B-AD5F-E96EAA995DF8-en-US-22/GUID-1D45D3A2-247B-4C23-ACD6-4131BDF1900C.html) and [NXP's timing example](https://community.nxp.com/pwmxy87654/attachments/pwmxy87654/tech-days/36/1/AMF-AUT-T3346.pdf#page=21).
- Phase is corrected on each edge, with 30% tolerance for ordinary bits. A complete event spans SOF through the seventh EOF bit, excluding intermission. The decoder counts from zero within the selection. A low first sample is tried as a start. With no subsequent edge, estimated bit duration locates the end. ACK delay or overlapping responses from multiple receivers can extend the CRC delimiter or ACK. The decoder allows a two-bit duration. See [Bosch on acknowledgment timing](https://www.can-cia.org/fileadmin/cia/documents/proceedings/2012_hartwich.pdf#page=3).

## Output

`baud` is the arbitration rate. `details.dataBaud` is the switched data rate. They agree if the only complete frames are single-rate. `baudSource` and `dataBaudSource` use `specified` for manual values, `crc` for estimates confirmed by CRC, `edges` for estimates based on edges and structure, and `nominal` when reusing the arbitration rate. Check `reason` if unavailable. `valid`, `complete`, `crcMatched`, `switched` and `classicHeaders` count error-free frames, complete frames, CRC matches, switched frames and skipped Classical CAN headers respectively.

`confidence` is a 0…1 heuristic, highest for complete error-free frames. The decoder pages events with `offset` and `limit`, up to 4096 per page. Use `limit = 0` for score and full-selection statistics only. Complete events have `kind` set to `data` and interrupted events use `partial`. `bytes` contains all payload read so far. `value` previews up to eight bytes.

| Event field | Meaning |
| --- | --- |
| `format`, `id` | `standard` is an 11-bit ID and `extended` is a 29-bit ID. |
| `brs`, `esi` | Rate switch and transmitter error state. ESI 0 is error-active and 1 error-passive. |
| `dlc`, `length` | Wire code and actual bytes. 0…8 map directly. 9…15 map to 12, 16, 20, 24, 32, 48, 64. |
| `dataBaud`, `brsSamples` | Actual data rate for this frame and estimated sample count of BRS |
| `wireBits`, `stuffBits`, `fixedStuffBits` | Wire bits read, validated dynamic stuff bits and fixed stuff bits read |
| `sbc`, `stuffCount` | Raw four-bit code including even parity and Gray-decoded modulo-8 count |
| `crcBits`, `crc`, `expectedCRC`, `crcOK` | Width, received CRC, recomputed CRC and comparison |
| `ack`, `ackBits`, `crcDelimiterBits` | Dominant acknowledgment observed and durations of ACK and CRC delimiter in bits |

Check `errors` even for events with complete trailers.

- `timing`, `truncated` and `dataBaudUnknown` indicate invalid edge timing, premature end of sampling or an unavailable switched rate.
- `rrs` and `reserved` flag the respective reserved bits. `stuff`, `fixedStuff`, `stuffCount` and `parity` flag dynamic stuffing, fixed stuffing, count and even-parity errors.
- `crc`, `crcDelimiter`, `noAck`, `ackDelimiter`, `eof` and `intermission` mark a checksum mismatch, bad CRC delimiter, missing acknowledgment, bad ACK delimiter, malformed trailer and premature next frame respectively.

## References and independent verification

[CiA's frame description](https://www.can-cia.org/can-knowledge/can-fd-the-basic-idea) covers fields and transmitter state. [Microchip's length table](https://onlinedocs.microchip.com/oxy/GUID-D6315DA4-4399-4D39-80F4-F1F66A173640-en-US-4/GUID-A706C28E-8EC4-4CB2-AC6F-D2F0B6233CE5.html) lists DLC encodings. Per [CiA on CRC](https://www.can-cia.org/can-knowledge/cyclic-redundancy-check-crc-in-can-frames), payloads up to 16 bytes use CRC-17 and 20…64 bytes use CRC-21. The polynomials without the leading term are `0x1685B` and `0x102899` respectively.

Both registers start with only their top bit set. CRC covers wire bits from SOF through the end of the payload, including dynamic stuff bits, then the four count and parity bits. It excludes fixed stuff bits. Even when the payload ends with exactly five identical bits, only one fixed complementary bit precedes the count. A fixed complementary bit then follows each group of four bits. Compare [Molinaro's independent simulator](https://github.com/pierremolinaro/canfd-plugin-for-saleae-logic-analyzer/blob/e74bb6b49885bb27f8741849553e73fefcefb11a/src/CANFDMolinaroSimulationDataGenerator.cpp#L276-L374) and [the Linux note on the stuffing boundary](https://github.com/torvalds/linux/commit/9fde4c557f78ee2f3626e92b4089ce9d54a2573a).

Tests construct an independent transmitter using GF(2) polynomial long division and check [two public WaveForms captures on the Digilent forum](https://forum.digilent.com/topic/23702-canbus-fd/). With the complete payloads shown there, extended ID `0x03EC0000` and `01…0B 00` yield SBC `0xA` and CRC-17 `0x060C8`. Standard ID `0x0FB` and `01…11 00 00 00` yield SBC `0x6` and CRC-21 `0x0FE16D`. These public examples do not establish hardware conformance.

After `bash ScopeDesk/test.sh`, run `build/ScopeDesk/test-CANFD --large` for an additional 1200 fractional-bit-duration cases, two million samples of noise and deep pagination through densely repeated frames.
