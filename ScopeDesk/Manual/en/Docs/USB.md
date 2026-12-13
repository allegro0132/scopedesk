# USB 2.0 low-speed and full-speed decoding

Select two simultaneously captured digitized waveforms. Assign D+ to `data` and D− to `secondary`. The demos use A0 and A1. When configuring manually, check channel order, sample rate and thresholds. Include idle before the packet, SYNC and the end of the packet where possible. The selected bus sets the rate. At least four samples per bit are required. Use eight or more when possible.

| Bus | Data rate | Idle J | Minimum sample rate | Demo at 96 MS/s |
| --- | --- | --- | --- | --- |
| `usbls` | 1.5 Mbit/s | D+ low, D− high | 6 MS/s | 64 samples/bit, 41,216 samples |
| `usbfs` | 12 Mbit/s | D+ high, D− low | 48 MS/s | 8 samples/bit, 5408 samples |

This decoder examines captured LS/FS levels. It does not assess USB electrical compliance or decode 480 Mbit/s high speed, SuperSpeed or Power Delivery messages on the USB-C CC line.

## Reading results

Events appear in time order. `first` is the starting sample index and `count` is the length in samples. A regular packet covers SYNC, PID, body and EOP. `bytes` begins with the PID and retains complete destuffed bytes, including the received CRC. `fields.pid` is the name and `fields.pidHex` the raw PID. Checksum and address fields are strings.

| `kind` | Meaning and common fields |
| --- | --- |
| `token` | `address` and `endpoint` for OUT, IN and SETUP. For full-speed SOF, `frame` is the 11-bit frame number. |
| `data` | DATA0 or DATA1. The payload is `payloadLength` bytes starting at index 1 of `bytes`. Zero length is valid. |
| `handshake` | ACK, NAK or STALL. Both NAK and STALL are valid handshakes. |
| `preamble` | Full-speed PRE followed by at least four idle bits. Only the preamble is marked. For mixed-rate records, separately select the low-speed interval and polarity. |
| `keepAlive` | An isolated valid EOP during low-speed idle. |
| `resetCandidate`, `reset` | Continuous SE0 longer than 2.5 µs is a candidate. At 10 ms it is marked reset. `durationUS` measures the visible duration. Both lines held low can also mean disconnect, and the capture can clip the signal. |
| `error` | Unknown packet type, invalid PID, isolated SE1 or unexpected SE0. Other event types can also carry `errors`. |

A data or handshake packet inherits `token`, `address` and `endpoint` only if the immediately preceding packet was an error-free IN, OUT or SETUP and the gap is at most 32 bits. This observation window is a decoder heuristic. It never crosses another event, tracks no endpoint state and does no full-transfer reassembly. Paging preserves context from preceding events.

A valid eight-byte DATA0 after SETUP gives `bmRequestType`, `bRequest`, `wValue`, `wIndex`, decimal `wLength`, `type`, `recipient` and data-stage `direction`. A zero length yields `none` for direction. Only standard requests receive known `request` names. Class and vendor requests retain raw parameters. See the [USB-IF USB 2.0 specification](https://www.usb.org/document-library/usb-20-specification), chapter 8 and section 9.3, table 9-2.

## Waveform and checks

K has differential polarity opposite to J. Both lines low is SE0 and both high is SE1. The decoder merges edges in time order, re-estimating elapsed bits after each differential transition and allowing fractional samples per bit. A single-ended interval of at most 0.30 bit between opposite differential states is treated as a crossover timed at its midpoint. A bit-duration deviation greater than both about 0.35 bit and one sample yields `timing`. These are offline decoding tolerances.

Expected SYNC is `KJKJKJKK`. In NRZI a transition is zero and a hold is one. The last SYNC bit counts toward the run of ones. After six consecutive ones the stuffed zero is removed. EOP is normally two bits of SE0 then one of J. The decoder accepts approximately 1.4…2.6 bits of SE0 and at least 0.65 bit of J. A hub-induced final-bit extension shorter than a byte before EOP can appear as `dribbleBits`. See the [USB-IF USB 2.0 specification](https://www.usb.org/document-library/usb-20-specification), sections 7.1.7–7.1.10, 7.1.13.2, 8.6.5 and 11.8.4.1.

The upper and lower PID nibbles must be complements. Token CRC-5 covers the 11 address and endpoint bits or frame number and uses `x⁵ + x² + 1`. Data CRC-16 covers only the payload and uses `x¹⁶ + x¹⁵ + x² + 1`. Both start with all ones and complement the result. The LSB-first feedback constants are `0x14` and `0xA001` respectively. `crc`, `expectedCRC` and `crcOK` give the received value, calculated value and comparison. Independent vectors come from [USB-IF, Cyclic Redundancy Checks in USB, pages 5–6](https://www.usb.org/sites/default/files/crcdes.pdf#page=5).

- For `sync`, `bitStuff`, `pidComplement`, `bitAlignment`, `crc5` or `crc16`, first check polarity, sample timebase and waveform crossovers.
- `eop`, `missingEOP`, `se1` and `truncated` point to invalid states or selection clipping. When a variable-length data packet lacks a reliable end, complete bytes remain and no payload length or CRC is inferred.
- Payload limits are 8 bytes at low speed and a general 1023 bytes at full speed. `dataLength` or `packetTooLong` marks an overrun. At most 1026 bytes are retained per packet including PID and CRC. High-speed-only and other unsupported PIDs yield `unsupportedPID`.

`validPackets` and `crcMatched` count only error-free packets. `payloadBytes`, `stuffBits`, `crossovers`, `keepAlive` and `resets` count payload bytes, removed stuff bits, crossovers, low-speed keepalives and long resets. `total`, `errorCount`, `firstErrorOffset` and `confidence` cover the full selection. `limit=0` returns statistics without retaining events. A keepalive, reset or line anomaly alone produces no positive protocol confidence.

## Offline examples and checks

Both 96 MS/s demos show short transactions. Looping them does not reproduce real interframe timing. Low speed starts with a keepalive and full speed with SOF. Each then shows a control read, zero-length status packet, a poll with stuffed bits and a NAK. Each selection has 15 events and 20 payload bytes, with nine matching CRCs at low speed and ten at full speed. Request `offset=2` and `limit=1` to inspect `GET_DESCRIPTOR` for address 5, endpoint 0, with `wValue=0x0100` and `wLength=8`.

Run these commands from the repository root to independently test seven USB-IF vectors, clock deviation, skewed threshold crossings, corruption and clipping, maximum packets, two-million-sample pagination and noise.

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/LogicTypes.swift \
    ScopeDesk/Logic/USB.swift ScopeDesk/Tests/USBTests.swift -o "$out/test-USB"
"$out/test-USB"
BASH
```
