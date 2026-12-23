# Logic analyzer

Select **Bus** in the top toolbar. Its workspace contains digital traces, an event list, protocol controls and a separate decode range. Select **Bus** again to return to your previous plot. Protocol examples are available in Debug. In **Acquire**, choose **Back to signal generator** to return to analog waveforms. You can analyze an existing waveform directly and change protocols without modifying the input. Choose **Run** for continuous demo decoding, file playback or following a file as it is replaced. Each decode is bounded by the current selection in one frame. To inspect messages that span frames, use a sufficiently long continuous record or Roll window.

## Waveforms, readings and events

1. At the bottom, select **Record**, **Time view** or **Cursors** to decode the whole record, the visible time range or the interval between cursors. Zooming, dragging, pinching and navigating via the overview affect only the display. The decode selection stays intact. The digital plot shows thresholded input levels with pin labels beside the traces. Polarity inversion applies to decoding only.
2. Choose **Auto detect** or set the protocol, data, clock, chip select and other pins manually. Each threshold defaults to the midpoint of that channel's range. Static signals borrow the combined range of other channels. For isolated large spikes, see [Two-level estimation](SignalAnalysis.md) to decide whether to narrow the estimation range. Digitization keeps every sample. Manual threshold and hysteresis use source channel units. The signal goes high above threshold plus hysteresis and low at or below threshold minus hysteresis.
3. The waveform supplies its sample clock when known. Uncalibrated word streams receive no assumed rate. Enter a rate for logic analysis only if you have independently confirmed the timebase. This setting leaves the physical interpretation of the original data unchanged.
4. The event strip and table show the same page of up to 96 events. Click an event to zoom in, inspect fields and copy bytes. Choose **Locate in time** to place cursors at the first and last samples. Click the orange error count to jump to the first error. Times and source indices in screenshots refer to the original waveform.
5. Choose **Export > Export All Protocol Events in Selection as CSV…**. ScopeDesk streams the full selection in order without accumulating all events in memory. The destination is replaced only after the new file is complete. CSV fields `index` and `first` are the zero-based event index and frame-relative sample index. `sourceFirst` is the absolute source index. The JSON measurement report also contains selection-wide statistics, settings and the current event page. An agent can use [MCP](MCP.md) to detect, decode, page and retrieve raw samples for individual events independently.

## How detection works

The detector chooses active data lines from up to four inputs and ranks independent decoder scores. By default it filters out analog waveforms whose samples mostly fall far from either logic level. A manual threshold disables that filter. If there are more than 16,384 transitions and more than 262,144 selected samples, detection examines 262,144 samples near the first activity. Once the protocol is selected, decoding uses the actual selection.

Scores rank candidates and have no statistical probability interpretation. Automatic selection requires a top score of at least 0.70 and a lead of at least 0.06 over the runner-up. Short clips, repeated serial bytes, SPI without chip select, idle buses and overlapping protocols can be ambiguous. Serial detection tries common 8N1 framing. Choose other formats manually. SPI detection tries 8-bit MSB-first words. Verify the physical MOSI and MISO directions yourself. Different layers can share a waveform, as with a CRC-valid Modbus RTU message on UART.

Both full-duplex SPI data lines can match exactly the same sampling timing. For equal scores, the initial direction follows source frame channel order, regardless of the order in which you request detection. After checking wiring or known commands, choose **Swap MOSI / MISO** under **Signal mapping**. Clock, chip select, bit order and mode are preserved. Inversion always follows the current primary data line.

Detection considers both physical signals and transactions. SWD defaults to one turnaround clock. SWO tries NRZ and Manchester. JTAG permits a static TDI. SPI Flash requires active CS. I²C register detection tries a one-byte pointer. Repeated reads, consecutive valid PECs and PMBus measurements with known formats raise the corresponding scores. Common command codes alone leave PMBus as a candidate to avoid misclassifying a generic SMBus device as a power controller. The desktop card shows the top three. MCP can return more.

You can switch layers on one record. SPI Flash and SPI preserve pins, select polarity and compatible modes. I²C, I²C register, SMBus and PMBus preserve SDA, SCL and polarity. Changing the selection clears previous device state. To keep earlier commands and register settings in context, page within the full selection or zoom the digital plot.

## Three levels and polarity

MIL-STD-1553 and ARINC 429 accept two recording formats. With two flags, the first marks positive pulses and the second negative pulses. Both low represents zero and both high is a conflict. For a single channel recorded as a difference waveform, set **Negative pulse** to **One 3-level input**. The center is the waveform midpoint or a manual zero. The two decision thresholds sit halfway from zero to the high and low levels. Hysteresis applies separately to each. The timeline shows the extracted positive and negative pulses on two rows. Choose based on what the recording represents.

**Swap polarity** exchanges the flags and preserves idle. Inverting all 32 bits of an ARINC 429 word preserves parity. Detection can only suggest a channel order. The demo's first octal label is 012 and becomes 365 when inverted. Verify it against a known word.

## Protocols and examples

| Protocol | Inputs and results |
| --- | --- |
| [UART, RS-232 and LIN](Serial.md) | Single input, automatic rate estimate, bytes, parity, stop bits, break, LIN PID and checksum |
| [I²C and SPI](Synchronous.md) | Two-wire address and acknowledgment, repeated START, bidirectional synchronous words, four modes, optional chip select |
| [Classical CAN](CAN.md) · [ISO CAN FD](CANFD.md) | RXD levels, standard and extended IDs, stuffing, DLC, ACK, rate switching and CRC-15/17/21 |
| [FlexRay](FlexRay.md) | Single RXD, frame ID, cycle count, payload, header CRC-11 and frame CRC-24 |
| [MIL-STD-1553](MIL1553.md) | Biphase words, odd parity, message grouping, subaddress, data words, status and response timing |
| [ARINC 429](ARINC429.md) | Bipolar return to zero, octal label, SDI, 19-bit data, SSM and odd parity |
| [Modbus RTU and DMX512](Industrial.md) | Serial receive line, common function codes, CRC-16, start code and slots |
| [1-Wire](Peripheral.md) | Single-wire reset, presence pulse, ROM transactions and CRC |
| [I²S, LJ, RJ and TDM](SerialAudio.md) | SD, BCLK and WS or FS, 8/16/20/24/32-bit signed audio, 2…32 slots |
| [NEC and WS2812](PulseCodes.md) | Demodulated infrared receiver signal, repeat codes and GRB pixels |
| [USB LS / FS](USB.md) | Simultaneous D+ and D−, token, data and handshake packets, SETUP and CRC |
| [USB-C PD](PowerDelivery.md) | Active CC, BMC, 4b5b, messages, PDO, RDO and negotiation context |
| [SWD and JTAG](DebugPort.md) | Requests, responses, parity, register accesses and pipelined reads on SWDIO and SWCLK. JTAG TAP state, IR, DR and IDCODE |
| [SWO](TracePort.md) | Single-line NRZ or Manchester, ITM ports, text, DWT hardware packets, timestamps and overflow |
| [SPI Flash](SPIFlash.md) | Single-bit SPI NOR commands, addresses, data, JEDEC ID, SFDP headers and status registers |
| [I²C registers, SMBus and PMBus](Management.md) | Pointer length and byte order, combined reads and writes, PEC, blocks, standard commands, status bits and linear engineering values |
