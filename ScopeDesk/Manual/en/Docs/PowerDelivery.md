# USB-C Power Delivery

Choose `usbpd` and supply a digital waveform from the active CC line. The shared layer applies thresholds and hysteresis first. Biphase mark coding (BMC) uses edge intervals, so inverting the entire waveform leaves decoding unchanged. This is passive analysis of PD messages. Analyze USB D+ and D− data, analog CC levels and actual VBUS voltage separately.

## Sampling and event boundaries

By default the decoder estimates each packet's rate from the last 32 preamble bits, allowing slight rate differences between transmitters. You can also set `baud`. The supported range is 270…330 kbit/s with a nominal rate of 300 kbit/s. At least four samples per bit are needed, so covering the full range requires at least 1.32 MS/s. Allow more headroom for real recordings. The selection limit is two million samples.

Events start at the 64-bit alternating preamble and end at the closing edge of the final EOP bit, excluding the subsequent hold time. If the starting level equals idle, the remaining 63 bits locate the inferred start and `inferredStart` is `true`. A clipped preamble, no discernible interpacket gap or glitches in the training sequence can cause missed packets. Ordinary and half-bit edges allow roughly a quarter of a symbol of timing deviation. See [USB-IF USB Power Delivery](https://www.usb.org/document-library/usb-power-delivery), chapter 5, for BMC, preamble, coding and termination timing, and [revision 3.1, pages 95…106](https://www.hwwiki.net/lib/exe/fetch.php?media=%E6%A0%87%E5%87%86%3Ausb%3Apd%3Ausb_pd_r3_1_v1.4_2022-04.pdf#page=95) for the bit tables.

## Offline example

`LogicDecode.powerDeliveryExample()` supplies 65,520 samples on A0 at 12 MS/s with 40 samples per bit. Each message below has a corresponding GoodCRC, giving eight packets. The intervals illustrate the sequence and do not validate protocol timeouts.

| Event index | First sample | Samples | Message | Meaning |
| ---: | ---: | ---: | --- | --- |
| 0 | 1200 | 10760 | Source_Capabilities | 5 V / 3 A, 9 V / 3 A, PPS 3.3…11 V / 3 A |
| 2 | 20480 | 7560 | Request | Select PDO 2 and request 9 V / 2 A |
| 4 | 36560 | 5960 | Accept | Source accepts the request |
| 6 | 51040 | 5960 | PS_RDY | Source reports ready |

## Fields and checks

- `kind` can be `control`, `data`, `extended`, `reset` or `partial`. Exact matching of four K-codes recognizes SOP, SOP', SOP'', both Debug start sequences, Hard_Reset and Cable_Reset. The two resets end after the fourth K-code without header, CRC or EOP.
- In `fields`, `sop`, `orderedSet` and `estimatedBaud` are the sequence name, four K-codes in hex and measured rate. `header`, `message`, `messageType`, `messageID`, `revision` and `objectCount` give the raw header, message name, type number, ID, revision field and object count. PD 3.x headers all display `3.0`. That field alone cannot distinguish minor versions. SOP shows `powerRole` and `dataRole`, while cable messages use `cablePlug`.
- `bytes` contains complete bytes in wire order between header and CRC. Ordinary data messages also show little-endian `object1`…`object7`. Extended messages include a two-byte extended header and possible padding, with `extendedHeader`, `chunked`, `chunkNumber`, `requestChunk` and `dataSize`. Limits are 26 bytes per chunk and 260 unchunked bytes. The decoder does no interpacket reassembly or vendor-specific interpretation.
- 4b5b symbols, nibbles and bytes all start at the low end. IEEE CRC-32 covers the header and actual data using reflected polynomial `0xEDB88320`, all-ones initialization and a complemented result. `crc`, `expectedCRC`, `crcOK` and `eop` report the received value, recomputed value, agreement and valid termination.
- In `errors`, `timing` and `truncated` indicate edge anomalies and premature capture end. `orderedSet`, `symbol`, `earlyEOP` and `eop` mark an unmatched K-code set, invalid data symbol, premature terminator or incorrect ending. `revision`, `reserved`, `length`, `chunk`, `objectCount` and `crc` flag revision, reserved-bit, length, chunking, object-count and CRC issues. Complete packets can still contain errors.

## Negotiation context

`Source_Capabilities` provides `pdo1`…`pdo7` for fixed, variable, battery and PPS supplies. Other APDOs retain raw values. A Request records `rdo`, `objectPosition`, `pdoKnown` and other fields. The matching PDO in the latest valid source capabilities determines current, voltage or power units. EPR_Request can use the PDO in its second object directly, including EPR AVS. See [USB PD 3.1, sections 6.2–6.4](https://www.hwwiki.net/lib/exe/fetch.php?media=%E6%A0%87%E5%87%86%3Ausb%3Apd%3Ausb_pd_r3_1_v1.4_2022-04.pdf#page=124).

`negotiation` progresses through `requested`, `accepted` and `ready`. A known supply type yields applicable `voltageMV`, `operatingCurrentMA` or `operatingPowerMW` in mV, mA and mW. Without a valid matching capabilities message, the raw RDO remains and current and voltage are left unknown. Only ordinary SOP exchanges are tracked. Hard reset, soft reset and power role swap clear the context. `completedNegotiations` counts observed Request, Accept, PS_RDY sequences. It does not verify the entire policy state machine, actual output power or electrical compliance.

`baud` is the supplied rate or the mean of detected packet rates. `details` includes `validPackets`, `crcMatched`, `resets`, `sourceCapabilities` and `requests`. `confidence` is a 0…1 heuristic. Pagination leaves whole-selection statistics and associations intact. `limit = 0` requests only statistics. A streaming consumer can receive every complete event individually.

## Offline verification

Tests use an independent symbol table in transmission order and an MSB-first CRC implementation. Using the message directions, revisions and IDs in [ST AN5164, measured trace on page 18](https://www.st.com/resource/en/application_note/an5164-stevalusbpd45c-45-w-usb-typec-power-delivery-adapter-stmicroelectronics.pdf#page=18), the reconstructed four GoodCRC packets and one PS_RDY produce matching CRCs. Reconstructing the three fixed profiles at 5, 9 and 15 V, each 3 A, also gives the displayed `0x969D77B4`. Both the reconstructed vectors and local demo use synthetic levels.

After `bash ScopeDesk/test.sh`, use `build/ScopeDesk/test-PowerDelivery --large` for an additional 601 sample-interval cases, two million samples of interference and long-record pagination.
