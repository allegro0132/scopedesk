# SWD and JTAG debug port waveforms

ScopeDesk analyzes recorded logic levels only. It never drives a debug interface or accesses a device or target memory. `LogicDecode.debugPortExample` generates both offline waveforms at 10 MS/s with a 1 MHz clock.

| Protocol | A0 | A1 | B0 | B1 | Demo length |
| --- | --- | --- | --- | --- | ---: |
| `swd` | SWDIO | SWCLK | — | — | 3220 samples |
| `jtag` | TDI | TCK | TDO | TMS | 620 samples |

Use channels of equal length on a shared timebase. Each clock high and low must be distinguishable. The limit is two million samples. Events include the first and last relevant rising edges. A one-bit event spans one sample. A clock pause remains in the event duration while `cycles` counts only observed rising edges. The median interval between consecutive rising edges estimates `baud`. Too few edges leave it unavailable. Both decoders support pages of 0…4096 events, statistics-only `limit = 0` and streaming event output. Selection registers, pipeline and TAP state are updated even before the requested page.

## SWD

The decoder interprets host requests, target responses and data according to [Arm ADIv5.0…5.2 IHI 0031G, chapter B4](https://documentation-service.arm.com/static/622222b2e6f58973271ebc21#page=105). Host bits are read on SWCLK rising edges. The target may change SWDIO at a rising edge, so the preceding level is read for target bits. For discrete exports where request bits also change exactly on rising edges, the decoder consistently uses the sample at the edge. For sparse records, zoom in to check relative SWDIO and SWCLK timing.

### Example and fields

The example has seven events. A high sequence, JTAG-to-SWD and a second high sequence precede these four transactions. Starting indices are zero-based within the selection.

| First sample | Request | Register | Wire data | Interpretation |
| ---: | --- | --- | --- | --- |
| 1305 | DP read | DPIDR | `0x2BA01477` | Identification value from the [debug port example in ST AN4989](https://www.st.com/resource/en/application_note/dm00354244.pdf#page=53) |
| 1765 | DP write | SELECT | `0x000000F0` | AP 0, bank 15 selected |
| 2225 | AP read | IDR | `0x00000000` | IDR request. No preceding request can be associated with this return value. |
| 2685 | DP read | RDBUFF | `0x24770011` | Result of the preceding AP read |

- `kind` is `reset`, `mode`, `read`, `write` or `partial`. A continuous high of at least 50 clocks marks a reset candidate. `idleConfirmed` indicates at least two idle clocks were also observed. The decoder recognizes the JTAG and SWD switches, SWD entry to dormant and Arm SWD or JTAG exit from dormant with a 128-bit Selection Alert specified in [Arm, chapter B5](https://documentation-service.arm.com/static/622222b2e6f58973271ebc21#page=129). SWD transaction decoding pauses upon entry to JTAG or dormant.
- `request`, `port`, `direction`, `address` and `register` identify the LSB-first eight-bit request, DP or AP, direction, four-byte-aligned low address and register name. Checks cover even parity over the four request information bits, Stop and Park. The three response bits decode to integers 1, 2 and 4 for OK, WAIT and FAULT respectively. `ackRaw` retains the raw value. TARGETSEL acknowledgment is marked `ignored`. `afterReset` indicates an immediate appearance after an observed reset.
- `turnaround` is fixed at the configured 1…4 clocks, default 1. Reads and writes follow their respective turnaround sequences for 32 bits and separate even parity. If the recording contains a DLCR turnaround change, decode the sections separately. When a clearly selected CTRL/STAT enables ORUNDETECT, placeholder data after WAIT and FAULT is tagged `dummyData` and excluded from transfer values.
- `data` and `bytes` show the wire value in hex and as little-endian bytes. Valid SELECT writes update `apSel`, `apBank` and `dpBank` per [Arm, chapter B2](https://documentation-service.arm.com/static/622222b2e6f58973271ebc21#page=50). Missing SELECT leaves high AP address bits unknown. DP address 4 uses default bank 0 with `bankAssumed`. AP names such as CSW, TAR and DRW assume a common MEM-AP layout. `registerBasis` marks the assumption. The names cannot identify a device type.
- `posted` denotes an AP read. Returned data can belong to a different register. `dataFor` and `resultRegister` identify the earlier AP read that produced it. WAIT and ordinary DP reads preserve an outstanding request. RDBUFF consumes the result and RESEND refers to the previously returned AP result. A subsequent write, reset or corrupted transfer clears the association. Missing context yields `unknown`.
- In `errors`, `requestParity`, `stop`, `park`, `ack`, `fault`, `dataParity` and `truncated` flag request parity, fixed-format Stop or Park bits, an invalid response, a target fault, data parity and a clipped capture. WAIT allows normal retry and is counted separately. One bidirectional trace cannot distinguish the active driver, a floating line or contention.

## JTAG

The decoder tracks 16 states per [Intel's IEEE 1149.1 TAP timing](https://cdrdv2-public.intel.com/654879/cyc2_cii51014.pdf#page=8) and [Arm IHI 0031G, chapter B3](https://documentation-service.arm.com/static/622222b2e6f58973271ebc21#page=87). TMS high on at least five consecutive TCK rising edges establishes Test-Logic-Reset. The unknown prefix is skipped and counted in `skippedCycles`. Without a reset anywhere in the selection, decoding begins in Run-Test/Idle with `initialState=assumedIdle` and `synchronized=false`. This limits the automatic detection score.

The example starts with reset, shifts out a 32-bit DR value `0x03822093`, shifts in a six-bit IR value `0x3F`, then shifts in one DR bit. The start indices are 5, 105, 485 and 595. The corresponding `kind` values are `reset`, `dr`, `ir` and `dr`.

- TMS determines the state after the rising edge. The last clock exiting Shift-IR or Shift-DR still contributes data. A pause resumes the same scan and `pauses` counts pauses. Events span the first through last shift, retaining intervening pause time. A scan that has yet to reach Update carries `updated=false` and `truncated`.
- `bits` is the entire shift length. `tdi` and `tdo` treat the earliest input or output bit as the least significant. `bytes` packs TDO in time order. Only the first 256 bits per direction are retained. `shownBits` and `previewLimited` indicate preview completeness. When the last updated IR fits this limit, DR events include `instruction`. Device-specific instruction encodings are left uninterpreted.
- `capture01` checks the low two IR output bits for binary 01. When no IR has been updated since reset and DR length is a multiple of 32, each word's fixed bit and manufacturer encoding are checked for an `idcode` candidate. A single word also shows `version`, `part` and `manufacturerCode`. Without reset evidence or after an IR write, only `idcodeCandidate` with `shapeOnly` is available. This heuristic cannot identify chains with mixed BYPASS devices or establish chip identity. See [AMD UG570](https://www.amd.com/content/dam/xilinx/support/documents/user_guides/ug570-ultrascale-configuration.pdf) for field layout and example values.

## Offline tests

After `bash ScopeDesk/test.sh`, run `build/ScopeDesk/test-DebugPort --large`. Independent request bitstreams and TMS paths generate the levels. Tests cover turnaround, parity and acknowledgment errors, read-result association, pause and resume, chained IDs, clipping, streaming, two million samples of noise and long scans. No physical probe is involved.
