# SPI Flash transaction decoding

`spiflash` interprets recorded digital waveforms within the selection. The offline demo uses 10 MS/s, a 1 MHz SCK and mode 0. A0 is MOSI, A1 is SCK, B0 is MISO and B1 is CS. Clock and chip-select handling follow the [SPI sampler](../../../Logic/Synchronous.swift). CS is required for transaction boundaries and is usually active low. Words are fixed at eight bits, MSB first, in mode 0 or 3. With MISO omitted you can still inspect commands, addresses, write values and read clock counts. Read events carry `miso=unavailable` and empty `bytes`.

## Supported instructions

The table describes common single-bit SPI NOR interpretations. Addresses are byte addresses, assembled high byte first from the wire. Command bytes alone cannot establish acceptance, completion or actual stored contents. Opcodes follow the [Infineon S25FL128L/256L command table](https://www.infineon.com/assets/row/public/documents/10/49/infineon-s25fl128l-s25fl256l-128-mb-16-mb-256-mb-32-mb-fl-l-flash-spi-multi-i-o-3-datasheet-en.pdf#page=78) and [Winbond W25Q80BV instruction descriptions](https://www.winbond.com/upload/technical-support/f0f72951-b845-42ea-9010-faaeab26872f.pdf#page=45). Extensions, status bits and dummy cycles can differ by vendor.

| Opcode (hex) | Decoding |
| --- | --- |
| `03`, `0B`, `13`, `0C` | Normal and fast reads. Fast reads skip eight dummy clocks. `13` and `0C` use fixed four-byte addresses. |
| `02`, `12` | Page program with MOSI payload. `12` uses a fixed four-byte address. |
| `20`, `52`, `D8`, `21`, `53`, `DC`, `60`, `C7` | Sector, half-block, block and chip erase. `21`, `53` and `DC` have fixed four-byte addresses. |
| `05`, `35`, `15`, `01`, `31`, `11` | Common status register reads and writes. The first returned byte of `05` gives the busy flag `wip` and write-enable latch `wel`. |
| `9F`, `90`, `4B`, `5A` | JEDEC ID, manufacturer and device ID, unique ID and SFDP. `4B` skips four dummy bytes. `5A` uses three address bytes and one dummy byte. |
| `06`, `04`, `50`, `B7`, `E9`, `66`, `99`, `B9`, `AB`, `75`, `7A` | Control instructions. `AB` can appear alone or include an ID after three dummy bytes. |

`addressBytes` sets the initial ordinary memory address width to 3 (default) or 4. Only complete, error-free `B7` and `E9` transactions update the subsequent ordinary address width. Consecutive `66` and `99` restore the configured initial value in the decoder. State before the selection is unknown. Fixed four-byte opcodes are independent of this width. Some devices also change the SFDP address width or read wait cycles. Check those cases in raw SPI.

The first three returned bytes of `9F` appear as `manufacturer`, `memoryType` and `capacityCode`. The decoder leaves model and capacity unspecified. For an SFDP read from address 0 it checks `53 46 44 50`, reports major and minor revisions and the actual number of parameter headers. A complete first parameter header adds ID, length in DWORDs and a 24-bit little-endian pointer. See [SFDP table 50](https://www.infineon.com/assets/row/public/documents/10/49/infineon-s25fl128l-s25fl256l-128-mb-16-mb-256-mb-32-mb-fl-l-flash-spi-multi-i-o-3-datasheet-en.pdf#page=141).

## Events and boundaries

Each chip selection produces a `command` event. Payloads beyond 64 bytes continue in `data` events of up to 64 bytes each. `transaction` starts at 1. Subsequent blocks repeat `opcode`, `command`, `direction` and, when available, `address`, `addressBytes` and `dummyBytes` so pages can be read independently. `bytes` contains only the active direction during the payload phase. `dataOffset` and `dataBytes` give the block's payload offset and length. The final block with `more=false` includes `wireBytes` and `totalDataBytes`. The wire count includes opcode, address and dummy bytes. The first block includes CS assertion and the last includes release. Complete bytes use their observed sampling edges. `offset` and `limit` count events, with selection-wide statistics independent of pagination.

- Starting inside an active selection produces `partial` with `missingSelect`, skipping unreliable command interpretation. A missing CS release gives `missingDeselect`. A non-byte-aligned transfer carries `partialWord` and `truncated`.
- `truncatedAddress`, `truncatedDummy`, `missingData`, `shortID`, `extraData` and `sfdpSignature` flag address, dummy cycles, payload, ID length, surplus bytes and SFDP signature issues. In long transactions, an error appears in the block where it is discovered and subsequent blocks. Check the final block for all transaction errors.
- `unsupportedDual` and `unsupportedQuad` indicate multiline opcodes. Without sufficient data lines, subsequent payload is left undecoded. QPI, DDR and vendor-specific extensions are outside this decoder's scope. `unknownOpcode` retains the opcode for inspection. Switch to SPI for the raw bytes as needed.

The demo shows `9F` returning `EF 40 18`, status value `02`, a fast read of `ScopeDesk` from `0x001230` and an SFDP 1.6 header. Offline [SPIFlashTests](../../../Tests/SPIFlashTests.swift) covers both clock modes, missing MISO, address width across pages, clipping, streaming and a two-million-sample transaction.
