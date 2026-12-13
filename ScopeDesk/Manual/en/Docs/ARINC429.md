# ARINC 429 civil avionics waveform decoding

`arinc429` passively reads recorded bipolar return-to-zero (BPRZ) waveforms. The decoder uses two pulse flags on a shared timebase. `data` is high during positive pulses and `secondary` is high during negative pulses. Alternatively, upper and lower thresholds on a single three-level waveform can provide these flags. Verify polarity and timebase against the recording source first.

| Positive flag | Negative flag | Interpretation |
| --- | --- | --- |
| 0 | 0 | NULL, return to zero within a bit or idle between words |
| 1 | 0 | Logic 1 |
| 0 | 1 | Logic 0 |
| 1 | 1 | Invalid, marked `bothActive` |

**Odd parity cannot resolve polarity.** Swapping the flags complements all 32 bits. A word with an odd count of ones still has an odd count after inversion. Both polarities can have identical timing and parity results. The decoder therefore reports `details.ambiguity=polarity`. Even at high confidence, verify channel order using a known word or the capture source. In the demo a swap changes the first label from `012` to `365`.

## Offline example

A0 marks positive pulses and A1 negative pulses. At 2 MS/s and 100 kbit/s each bit spans 20 samples. The first ten represent the bit value and the last ten return to zero. The 2960-sample record contains four words of 640 samples each with 80 idle samples between words. All four pass odd parity.

| First sample | Octal label | SDI | Data field | SSM | `word` |
| ---: | --- | ---: | --- | ---: | --- |
| 80 | `012` | 1 | `0x12345` | 3 | `0xE48D150A` |
| 800 | `203` | 2 | `0x00056` | 0 | `0x80015A83` |
| 1520 | `275` | 3 | `0x40000` | 2 | `0xD00003BD` |
| 2240 | `005` | 0 | `0x1FFFF` | 1 | `0xA7FFFC05` |

Read the first word using `offset=0` and `limit=1`. Verify `bytes=[10,21,141,228]` and `fields.wireBits=00001010101010001011000100100111`. Locate the waveform using the event's `first` and `count`. `limit=0` retains only statistics. Pagination and streaming export use the same decoding logic.

## Bit order and fields

The common 8+2+19+2+1 layout sends the label MSB first and subsequent fields LSB first. In standard field numbering the wire order is 8 down to 1, then 9 through 32. See the [UEI DNx-429-516 manual, page 13](https://www.ueidaq.com/uploads/dnx-429-516-manual.pdf#page=13) and [Teledyne LeCroy avionics protocol decoding manual, page 18](https://cdn.teledynelecroy.com/files/manuals/avionics-tdme-im.pdf#page=18).

- `wireBits` records bits in time order, marking uncertain bits `?`. `word` places the numeric label in the low byte and bit 32 in the highest position. `bytes` stores this integer in little-endian byte order. The first byte is already the numeric label. Do not reverse its bits again.
- `label` is a three-digit octal string with leading zeros. `labelDecimal` is the same value in decimal. `sdi` covers bits 9…10, `data` and `dataUnsigned` bits 11…29, and `ssm` bits 30…31. `parity` is bit 32. `parityOK` checks for an odd count of ones in the full word.
- Error-free words give several interpretations to compare. `signed19` treats the 19 data bits as two's complement. If the upper three bits and four lower nibbles all fit decimal digits, `bcdDigits` gives five candidate digits. `ssmBNR` and `ssmBCD` interpret the same status bits using common binary and decimal conventions. SSM 3, for example, means normal operation in the former and can indicate a negative sign or corresponding direction in the latter.
- These candidates cannot determine the actual encoding, precision, scale, direction or units. Some formats also reuse the SDI bits. Consult the device label definitions and interface documentation. See the [SAE ARINC 429 Part 1 specification listing](https://saemobilus.sae.org/standards/arinc429p1-19-429p1-19-digital-information-transfer-system-dits-part-1-functional-description-electrical-interfaces-label-assignments-word-formats).

## Rate, word gaps and diagnostics

Omit `baud` for estimation or set low speed to 12000…14500 bit/s or high speed to 99000…101000 bit/s. At least six samples per bit are required. Automatic mode compares intervals between adjacent pulse starts against both ranges, excluding idle and obviously malformed pulses. It needs at least three usable intervals and estimates one rate per selection. `baudSource` is `edges` or `specified`. `noTiming` means insufficient reliable timing. For a short selection, retry with a known rate.

Each word transmits 32 consecutive bits. Words should be separated by NULL lasting at least four bit periods. See [Alta's ARINC 429 technical overview, pages 5–9](https://www.altadt.com/download/arinc-tutorial-and-reference/#page=5) for rates, return to zero, spacing and odd parity. An event starts with the first pulse and includes the final bit's return to zero, excluding interword idle. `gapBeforeBits` measures from the start of the preceding word's last bit to this word's first bit, minus one bit period. `meanPulseSamples` is the average active pulse width and `meanDuty` its ratio to the bit period.

| Diagnostic | Meaning |
| --- | --- |
| `pulseWidth`, `bitTiming` | Active width differs from half a bit or adjacent starts differ from one bit period. Tolerances are 0.15 and 0.10 bit respectively, each at least 1.1 samples. |
| `bothActive`, `missingReturn` | Flags overlap, polarity changes without a return to zero, a pulse occupies a full bit or the final return is missing. |
| `missingPulse`, `wordLength` | A pulse appears missing inside a word or fewer than 32 consecutive bits were seen. Missing bits are never supplied. |
| `shortGap` | Idle before this word is under four bits, allowing about 0.10 bit or 1.1 samples of quantization uncertainty. |
| `partialStart`, `truncated` | Selection may start inside a word or end before its completion. |
| `parity` | Bit values are known but fail odd parity. |

`kind=word` means 32 determinate bits were obtained. Still inspect `errors`. A `partial` event retains visible bits and omits unreliable fields. `details.words` counts complete determinate words. `validWords` counts only error-free words. `parityErrors` and `shortGaps` are separate counts. A single valid word has a confidence cap of 0.68. High scores require successive words passing timing, gap and parity checks. Sampling tolerances and scores serve offline screening only and cannot establish electrical compliance.

## Independent verification

Run the following from the repository root. Tests cover independent word vectors, both speeds and rate boundaries, fractional sampling, edge offsets, swapped polarity, errors and clipping, unrelated waveforms, streaming export and pagination of two million samples.

```bash
bash <<'BASH'
source ScopeDesk/swift.sh
"${compiler[@]}" "${base[@]}" ScopeDesk/Logic/{LogicTypes,ARINC429}.swift \
    ScopeDesk/Tests/ARINC429Tests.swift -o "$out/test-ARINC429-private"
"$out/test-ARINC429-private"
BASH
```
