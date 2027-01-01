# ScopeDesk for NI SD200 on Apple Silicon

[English user guide](ScopeDesk/Manual/en/README.md) · [Acquisition and playback](ScopeDesk/Manual/en/Docs/Acquisition.md) · [Chinese README and full test history](README.zh-CN.md)

The [iPad mini app](ScopeDesk/iPad/README.md) opens recordings and examples for touch analysis without a hardware driver. The separate iPad Pro target contains a read-only PXIe-8379 survey. The Thunderbolt 2 adapter path and DMA on a physical iPad Pro still need verification.

ScopeDesk connects an Apple Silicon Mac directly to PXIe-5160 digitizers through a PXIe-8379. The signed macOS app includes the DriverKit extension. Device setup, acquisition, DMA transfers, analysis and playback all run on the Mac.

In the [group bar at the bottom of Live](ScopeDesk/Manual/en/Docs/Acquisition.md#one-module-or-an-acquisition-group), a single module forms a group automatically. With multiple modules, check the ports and choose **Independent**, **Shared trigger** or **Phase sync**. The scope plots all selected channels on one time axis. Entering **Software trigger** starts rolling acquisition automatically. **Hardware trigger** waits for **Single** or **Continuous**. In rolling mode **Shared start** sends one pulse and displays the interval retained by every member. Each new group defaults to 20 MS/s and 32 MiB per module.

In **Live → Hardware trigger**, choose **Points per input** and the [multi-record policy](docs/multi-record.md). With the grouped Multi-Record driver, **Circular Buffer**, **Stop When Full** and **Single** work at all 16 lengths from 4,096 to 536,870,624 points per input. Two automatically prepared modules at 1 Vpp, DC, 1 MΩ and 20 MHz can share a hardware trigger over PXI_Trig0. Choose one edge or a pair, with optional 2.5, 5, 10 or 20 ms holdoff. Both modules must report `liveRecordGroups` and lock to PXI_Clk10.

For two edges in one arm, choose **268,435,168 points per input or fewer**. The two longer settings fit only one record per module. ScopeDesk reads the first record before arming again, so an edge during readout can be missed. [Hardware measurements](docs/multi-record.md#v419-双卡实机验证) cover every length and holdoff setting. Records stay in Mac memory until explicitly saved. Open earlier capture.json folders from **Record Live**. Segmented measurements in **Groups** remain independent.

With v417, **Stop** waits for the hardware to go idle and uses its final record count. Multi-record capture drains complete records still available on the board. If a Live arm closes during STOP without transfer permission, ScopeDesk reports the loss separately. [Hardware results and STOP tests](docs/live-reference.md#v417-同一次绑定的停止与重新武装) include rearming without resetting either module.

**Single-input operation** is available per module in an independent group. Stop the group and choose **Live → Hardware trigger → … → 5 GS/s interleaving → CH 0** or **CH 1**. The selected input supplies the samples and the analog trigger. [All 16 Multi-Record lengths](docs/one-channel.md) cover 8,192 to 1,073,741,248 samples at a nominal 200 ps spacing. The largest two-record setting in one arm is 536,870,336 samples per record. Use 1 Vpp DC high impedance. Analog bandwidth is at most 300 MHz in this mode. Both installed 5160s captured internal steps on both inputs. Four-core timing and gain calibration remain experimental. The internal tone was too weak for a verified fit on these cards.

**Software Live** follows that input where supported. Change it independently in **… → Live input** while stopped. Packed single-channel DMA halves traffic and doubles retained time at the same rate and memory capacity. The fastest exposed rate, 277.78 MS/s, sustained about 555 MB/s on either card when tested separately. Concurrent streams share the link. At 20 MS/s, a 32 MiB history holds 838.9 ms on one input or 419.4 ms per input on two. [Measurements and limits](docs/one-channel.md) · [v458 test results](docs/v458-single-input.json)

In full-rate **Buffer** history, [automatic ADC interleave correction](docs/native-selfcal.md#全速-buffer-逐段补偿) checks both inputs independently. It uses one verified gain, offset and skew per pair across the selected segment. The preview and waveform inspector share the result. Turn correction off to see the original codes. Saving a recording preserves the DMA bytes.

Press **Shift-Command-T** for [Live hardware trigger](ScopeDesk/Manual/en/Docs/Acquisition.md#live-hardware-trigger). Select CH 0, CH 1, TRIG or PFI 0/1. Each module updates both traces on verified events. With multiple slots, the [FPGA can rearm itself while finished records are read](docs/multi-record.md). When the record buffer is full, it either overwrites the oldest record or stops with every record kept. Both modes passed [hardware tests with a 1 kHz signal](docs/multi-record.md#v417-实机验证). The [earlier short-record test](docs/multi-record.md#408-实机验证) bounded rearm time below 6.7 µs. The highest sustained trigger rate is still unmeasured. During setup, choose a matching 20, 175 or 300 MHz bandwidth on the two 1 Vpp DC high-impedance inputs. Live hardware trigger checks that preset before arming. Rolling Live uses 20 MHz. Analog triggers offer HF and LF reject. Select **PFI 0 · TDC** for optional fine timing on compatible bindings. The PFI event menu separates readiness from an actual reference trigger. PFI event and CLK OUT routes default to off. See the [routing and verification notes](docs/live-io.md). On the original short-record path, both edges must arrive within the same four-second arm. See [grouped edge pairs](docs/multi-record.md#双卡共用触发与双段) for the other lengths and readout intervals. Choose the default **One edge** for isolated events. Rolling Live remains available for continuous history.

## Acquisition groups on macOS

For a [shared analog trigger](docs/live-reference.md#双卡共用模拟触发), check both 5160s, choose **Shared trigger** and set the source module and its input. The available inputs depend on the active acquisition mode. Match the 1 Vpp DC high-impedance bandwidths, lock both modules to PXI_Clk10 and reserve PXI_Trig0. The receiver arms first. The source sends the hardware reference event over the backplane. Only a verified pair updates the four traces. At 16,384 and 65,536 points both readers can start DMA together.

To adjust the receiver's hardware phase, stop acquisition, disconnect all external cables from both modules and start at factory phase. Choose **Clock → Align and start Normal**. ScopeDesk measures the response to a temporary phase change, checks 128 trigger pairs and repeats the measurement with 33 fresh pulse pairs. [Disconnected tests](docs/v378-clock-hold.json) include a 900-second idle interval. The internal phase measurement uses a 400 ps period. Pin-to-ADC and probe delays require a separate common-input measurement.

Use **Clock input check** on a prepared module to test the backplane, an external 10 MHz reference or a 1.25–2.5 GHz sample clock. **Single with CLK IN** requires a successful check and returns the module to PXI_Clk10. Read the [source and load requirements](docs/clock-input.md) before connecting a source. Do not connect CLK OUT directly to CLK IN.

Two compatible modules can read stopped Buffer records concurrently. With the large-block readout, each segment takes 60 windows plus any ring splits. Readback reports hardware byte-counter overlap and aggregate throughput. The [counter verifier](tools/verify_buffer_timing.py) independently checks the disconnected benchmark receipts. Both modules must pass verification before the recording is published.

In **Hardware trigger**, **Interleaved ADC correction** checks gain, offset and timing skew separately on both inputs at the recording’s sample rate, including CLK IN. For a weak, steady clock, you can enable [Use two prior frames for weak clocks](docs/native-selfcal.md#live-弱时钟与历史帧) under **Display**. The current frame has to pass an independent check. This option is off by default and unavailable with CLK IN. CSV retains all raw samples.

Use **Self-calibrate this module** only after warm-up with all cables disconnected. At 1 Vpp, DC, 1 MΩ, the [internal DC and comparator checks](docs/native-selfcal.md) apply only to the current driver binding and selected bandwidth. The [disconnected tests](docs/native-selfcal.md#宽带下降沿的测量时刻) cover 20, 175 and 300 MHz. Any failed validation prevents the complete module fit from being saved. At 175 or 300 MHz you can separately [calibrate a single falling-edge level](docs/native-selfcal.md#在指定的下降沿电平校准). Factory data stays unchanged.

On compatible two-card group builds, the two devices DMA into separate rolling RAM buffers concurrently. A [30 s run](docs/v327-parallel.json) delivered 553.7 MB/s combined with overlapping progress in 1,148 of 1,148 windows. That measures payload throughput, with circular replay checks and no waveform files.

The [group build](docs/fleet.md) supports one or more dual-input PXIe-5160 modules under one 8379. Use **Devices** to initialize or reset a module and manage group setups. Use **Record Live → View recordings** to save or release recordings. From v423, the recording selector distinguishes captures of the same size by session number. Disjoint groups can run concurrently. Live supports independent rates and rolling RAM windows. Buffer captures full-rate segments. For a shared start or analog trigger, choose one source and one or more listeners. The chassis supplies PXI_Clk10 and one group at a time can use PXI_Trig0.

Run `bash test.sh --fleet` to exercise the models and produce sample `.pxgroup` recordings for offline playback. A new chassis layout requires a matching local build and signature. Timing with three or more modules has only been checked in simulation. Signal processing on existing recordings preserves the original codes. Only an explicit hardware alignment request changes the receiver clock.

The instructions below cover the hardware-tested A/B package. It expects two dual-input PXIe-5160 modules even when capturing from just one. Card A sits on downstream port 2 and card B on port 3. Each card reports two 1,024 MiB memory banks in its [hardware inventory](docs/inventory.md).

## Getting started

1. Open the disk image and drag **ScopeDesk.app** to **Applications**. Launch it from `/Applications/ScopeDesk.app`. The signed app needs no separate launcher.
2. For a first install, click **Enable driver**. If ScopeDesk detects an older driver, choose **Update driver**. Approve the extension when macOS prompts you.
3. With automatic connection enabled, ScopeDesk checks the cards and opens **Live**. What happens next depends on the first scan.

| Card status | What to expect |
| --- | --- |
| Both cards ready for Live and calibration verified | Select BNC or a 10× high-impedance probe per channel and choose **Start Live**. Defaults: card A, 200 MB/s, 128 MiB. |
| Setup required | **Disconnect all external cables** before clicking **Cables disconnected · Reinitialize**. Configure inputs after setup passes. |
| One card or an incompatible configuration | Review the connection details in **Devices**. Acquisition remains unavailable until the required pair passes verification. |
| No cards | ScopeDesk waits on the device screen. Open a recording or choose **Debug** for simulated signals. |

If a device check fails, choose **Reset** to release both idle driver sessions. After a reset or reconnection, wait for both cards, disconnect all external cables and choose **Cables disconnected · Reinitialize**. A reset is unavailable while DMA resources are held.

Connecting hardware after launch or rescanning manually does not automatically start acquisition. Choose **Hardware** to configure the device. The **Live** button brings you back to the capture screen. Check both ports, driver versions, FPGA status, calibration tables, ADC readback and front-end results. Keep external cables disconnected for routine tests and input changes. Follow the relevant guide before connecting anything for a specific probe experiment.

If a check fails, keep the first failure report. The driver may block further operations until macOS binds the devices again. A new binding may require approval.

## Analyze a running capture

Choose **Live** for a rolling waveform or **Buffer** for a fixed sample count or triggered segments. Both use the main ScopeDesk workspace. Choose a plot in the toolbar to open its analysis controls. **Time** returns to acquisition controls. Select **Bus** next to **Counter** for digital traces, protocol settings and decoded events. Select another analysis tab to switch views. The decode range and analog measurement range are independent. **Hold display** freezes the analysis frame. **Stop** ends acquisition. Export uses the selected frame and measurement range.

With the pointer over a plot, swipe horizontally with three fingers to switch analysis views without interrupting acquisition or recording. Option–Left and Option–Right also work. On Time and Bus plots, pinch to zoom and slide two fingers horizontally to pan the enlarged trace. Double-tap with two fingers to zoom at the pointer or restore the full span. Swipe and Smart Zoom depend on macOS trackpad settings.

Live analyzes the latest 65,536 samples per input by default. Use **Analysis window** above the plot to choose between 4,096 samples and the capacity per input. In shared-start mode, the frame covers only samples still available on all modules. Use **History** for the full rolling overview and edge alignment, then **Analyze** to return. After stopping, drag the history slider to analyze another interval.

### Record in Live

Open **Record Live** to choose a recording type. **Stop recording** closes the recording and leaves Live running. **Stop Live** ends acquisition and finishes any active recording.

| Choice | What ScopeDesk keeps |
| --- | --- |
| Capture history | The measurement range, including the visible window or cursor interval if selected. In **Acquire**, choose a point count and position for raw ADC codes. Save the clip as a `.scope` file before taking another. |
| Timed recording | New samples from the next acknowledged block for the chosen duration. The final block is trimmed to the nearest two-sample group. |
| Continuous recording | New samples until you stop recording. The file can span many turns of the rolling window. |

Choose a new `.scope` filename. For a shared start with exactly P2 and P3, the file contains all four inputs. For independent sampling or any other group, it contains both inputs on the analysis module selected when recording started. Stopping Live freezes the last frame. Open **History** to review all samples still in RAM for this group. Drag the window, choose a sample count per input and click **Analyze**. Starting the group again or quitting releases this temporary history. To keep a separate group recording, choose **Record Live → Keep group recording on stop** during the run. Then stop Live and save the group as a `.pxgroup` package in **Record Live → View recordings**. ScopeDesk publishes the file when recording stops. Double-click it in Finder, choose **Open**, or select **Open last recording**. Use the slider to seek or **Play** to advance through analysis pages. Playback checks each block as it is read. It does not load the entire recording into memory.

**Export recording** writes the full recording as NPY or CSV. The NPY array has one row per sample time, with two signed 16-bit ADC codes per card, A before B. CSV includes a nominal time column. **Export** in the analysis toolbar saves just the selected range. Selection NPY uses double precision to preserve scaled values. Older single-frame `.scope` snapshots remain readable.

Choose a disk that can sustain the combined input rate. At 200 MB/s per card, two cards need about 24 GB per minute. If the writer falls behind the ring, recording ends at the last common contiguous group. Check for an interruption warning before using the result. The app can still open [legacy Stream recordings](docs/stream-memory.md).

### Test one module’s PFI 1 or CLK OUT

Use the upper-left [PFI 1 square wave control](ScopeDesk/Manual/en/Docs/Acquisition.md#pfi-1-square-wave) to turn the 1 kHz output on and off. Use separate modules for output and trigger reception.

### Continuous PFI 1 output

Use **PFI 1 square wave → Continuous output** in Hardware, Live or Buffer. Prepare both cards at 1 Vpp, 1 MΩ, DC, 20 MHz with v308. For same-card compensation select A or B. For cross-card compensation select A+B, choose the PFI 1 source, then display the receiving channel on the other card. Use a 10× high-impedance probe and connect ground first. Disconnect other sources and terminators. Never drive a 50 Ω input directly.

The nominal 1 kHz, 50% source can be switched during Live without stopping acquisition. In Buffer choose **Fixed length** and enable output before capture. Allow several cycles in the record. At 50 MS/s, 262144 points span about 5.24 ms. The driver releases and re-arms the route across acquisition transitions, so phase continuity is not guaranteed. The switch reports driver state, not measured voltage. Edge segments require output off. The original 64 ms test remains available on the PFI 1 jack.

### Set up Buffer

Choose **Buffer → Fixed length**. The Live cards, input connections, active front end and sample rate carry over. Adjust the rate and samples per input independently of Live. Driver v306 offers 16 single-card rates (1–166.67 MS/s) and eight dual-card rates (1–69.44 MS/s). The cards transfer whole DMA blocks and ScopeDesk keeps the requested samples without resampling.

Choose **Start capture** for high-impedance acquisition. Check ratings and grounding; external signal levels and triggering remain unverified. **Edge segments** runs at a fixed nominal 2.5 GS/s per input. The 50 Ω and shared edge tests require disconnected cables.

ScopeDesk starts in Live by default. With driver v305, switching to hardware-triggered single-card Buffer stops Live and keeps its history in RAM. Finish the Buffer transfer or wait for the trigger timeout, then choose **Live** and **Restart Live**. Both paths reuse the same verified driver connection with the Live front-end preset. Save any history you need before replacing it. Choose **Hardware** to inspect the controller, ports and input settings.

To change the card, rate or memory window, stop Live, edit **Next Live capture** and choose **Restart Live**. Save any unsaved history you want to keep first. Use **Hardware** to inspect the devices.

## Choosing a capture mode

| Goal | Mode | Behavior |
| --- | --- | --- |
| Watch a rolling waveform | [Live](docs/live.md) | Hold freezes the display while capture continues. Stop to inspect individual samples, save a `.scope` recording or release the window. |
| Watch all four inputs | [Live with A + B](docs/live.md) | One backplane pulse starts both cards. The plot shows their common sample range. Each card has its own rate and memory budget. |
| Record to disk | [Live](#record-in-live) | Select a duration or leave recording running until you stop it. |
| Record full-rate segments | [Buffer](docs/depth.md) | The cards complete the segments in onboard memory before transferring them to the Mac. The current single-card full-rate layout spans 512 MiB. |
| Correct interleaving errors | [Interleave correction](docs/interleave.md) | Use a reference from the same input and settings to estimate gain, offset and aperture skew. Preserve the original codes and save corrections as `.pxphase`. |
| Measure timing between cards | [Clock alignment](docs/clock-alignment.md) | Start with a fresh binding and a disconnected baseline. Use a common reference, adjust the hardware, then remeasure at full rate before compensating residual delay. |

A shared start aligns sample indices. It does not establish sampling phase or probe delay.

### Measured performance

In [v314 on two independent modules](docs/live.md#v314-独立模块并发实测), the [per-card rolling rates](docs/v314-live.json) added up to **555.3 MB/s** over 45 seconds. Each module retained 32 MiB in RAM. The modules started independently. Longer runs and shared-start groups can have different throughput.

The [v301 Live tests](docs/v301-live.json) sustained **499.79 MB/s combined** for 60 seconds across four inputs. Single-card runs reached 555.13 MB/s on A and 555.14 MB/s on B. The 263 and 270 MB/s settings added in v303 apply per card. Watch the onboard backlog at higher rates. Live stops early at its protection threshold, and short runs do not establish sustained throughput.

| Test | Observed result |
| --- | --- |
| [Live hardware trigger](docs/live-reference.md#v325-双卡实测) | Select 25%, 50% or 75% pretrigger and four hysteresis settings. At 65,536 points and 75% pretrigger, the two modules took 15.24 and 15.21 ms from confirmed completion to observed readiness in single-edge mode (medians). In pair mode, the FPGA advanced from STOP to START in 1.792 µs, plus separate acquisition and prefill time. At +40 mV, CH 1 falling-edge internal ADC medians after correction were +39.10 and +39.90 mV. Each comparator has a separate ±40 mV correction for this preset and binding. External threshold accuracy remains unverified. |
| [RAM streaming](docs/stream-memory.md) | In v290, four-second runs reached 500.15 and 500.22 MB/s. Four one-second runs ranged from 580.83 to 594.55 MB/s. |
| [Full-rate segmented acquisition](docs/manual.md) | In v219, each card captured 16 segments of 2,639,936 groups using independent internal references. |
| [Analog comparator](docs/analog.md) | In v240, both cards completed four segments. The internal step differed from the calibration prediction by less than one ADC code. |
| [Disconnected edge wait](docs/input.md) | With 16 segments armed, A0 rising at +101 mV and B1 falling at −86 mV timed out at 40.488 and 40.065 ms. Neither card transferred waveforms. |
| [Shared hardware reference](docs/paired.md) | A sent its internal comparator event to B over the backplane. Both cards saved two segments with matching reference intervals. |
| [Shared external edge wait](docs/joint-input.md) | With the input disconnected, both cards exited without waveform DMA. |
| [Single-card streaming](docs/stream.md) | Each card recorded 180 million groups over 180 seconds. All five wraps of the 256 MiB slot passed overlap checks. |
| [Two-input stream verification](docs/v228-stream-fetch-ni.json) | Four rounds per card at divisors 500, 2,500, 5,000 and 12,500 covered 464,240,640 codes. |
| [Low-rate clock verification](docs/v220-stream-fetch-ni.json) | Six-, nine- and fifteen-second runs covered 216,145,920 codes across both cards. |
| [Dual-card streaming](docs/duo.md) | Both cards acquired for 20 seconds at divisor 6,250. Alternating DMA transferred 1,042 windows per card with independent cursors and time bases. |

### Interpreting the data

The driver verifies the capability directory CRC and reads a [28,672-byte calibration table](docs/calibration.md) from each card. Voltage estimates depend on the recorded front-end configuration and the corresponding table. Keep the raw ADC codes for later verification.

The four DMA columns in each eight-byte group have different meanings at different rates. At full rate, L0/L1 follow input 0 and L2/L3 follow input 1. In verified two-input decimated recordings, L0/L2 follow input 0 and L1/L3 follow input 1. Some older recordings at divisors 500, 2,500, 5,000 and 12,500 contain only input 0 in all four columns. Input 1 cannot be recovered from those files. Check the [clock and lane evidence](docs/clock.md) before grouping channels.

## Playback

Playback works without hardware. Keep the recording directory and adjacent JSON files together. Open `AB.pxduo` for a dual-card stream, `A.pxstream` or `B.pxstream` for a single card, or `AB-series.json` for a series. In segmented captures, use the trigger list to jump between segments. Start with raw codes, then select input grouping or estimated millivolts when supported.

The following local archives are available in `build/` on the test Mac. Source distributions exclude recordings and firmware.

| Archive | Open after extraction | What to inspect |
| --- | --- | --- |
| `SD200-Mac-279-4x20s.zip` | AB-series.json | Four 20-second runs, 128,040,960 ADC codes and page position across cards and runs |
| `SD200-Mac-278-Pulse20s.zip` | Recording/AB.pxduo | One PXI_Trig0 pulse from A, write cursors and DMA timing |
| `SD200-Mac-277-AB16.zip` | Four .pxjoint files (⇧⌘O) | Four groups of four shared-trigger segments per card |
| `SD200-v240-steps.zip` | SD200-v240-steps/v240-A.pxburst and v240-B.pxburst | Internal edges, reference counts and calibration estimates |
| `SD200-v237-monitor.zip` | round-01/A.pxstream and B.pxstream | One-, eight-, sixteen- and forty-second runs and final preview reports |
| `SD200-v228-stream.zip` | round-01/A.pxstream | Sixteen rounds with front-end settings and offset checks |
| `SD200-v220-stream.zip` | round-01/A.pxstream | Twelve rounds with clock and calibration reports |
| `SD200-v219-manual.zip` | v219-A.pxmanual and v219-B.pxmanual | Sixteen segments per card and reference counts |
| `SD200-v191-stream.zip` | round-1/A.pxstream | Five seconds at divisor 500 and four offset checks |
| `SD200-v190-burst.zip` | v190-A.pxburst and v190-B.pxburst | Four independently armed segments and comparator timing |
| `SD200-v197-manual.zip` | v197-A.pxmanual | Sixteen segments on A. Only a stop report exists for B. |
| `SD200-v182-manual.zip` | v182-A.pxmanual and v182-B.pxmanual | Four and eight segments, trigger intervals and boundaries |
| `SD200-v132-joint.zip` | v132-AB.pxjoint | Shared hardware reference |
| `SD200-v186-stream.zip` | A.pxstream and B.pxstream | 180 seconds per card and five wraps |
| `SD200-v184-stream.zip` | A.pxstream and B.pxstream | Slot boundary continuity and Mac timing |
| `SD200-v179-duo.zip` | AB.pxduo | Alternating DMA transfers |
| `SD200-v189-stream.zip` | round-1/A.pxstream | Four rounds at divisor 750 and estimated millivolts |
| `SD200-v189-baseline.zip` | A.pxstream and B.pxstream | First disconnected baseline at divisor 750 |
| `SD200-v176-stream.zip` | round-1/A.pxstream | Two termination settings and four offset checks |

## Diagnostics and command-line tools

The signed app retains the `PXIeHost` executable name for CLI compatibility. These commands inspect the existing configuration.

```sh
scope=/Applications/ScopeDesk.app/Contents/MacOS/PXIeHost
"$scope" status
"$scope" desk-check
# After reading the calibration tables, check the current binding's cache.
"$scope" desk-check --cache
```

The inventory fields `acquisitionSupported` and `acquisition_supported` remain false. Use the [device checks](docs/native-desk.md) to determine which operations are available. Check `fpgaSignaturesOK` and `fpgaByCard` separately from the capability results.

Run `"$scope" panel` to open the original diagnostics panel. Refresh reads the driver snapshot from IORegistry. The FIFO commands below export cached 32-bit words from completed operations on the current binding. They refuse to overwrite existing files. A new binding clears the cache.

```sh
"$scope" status --require-alignment
"$scope" dma-map A
"$scope" dma-map B
"$scope" fifo A pattern A-pattern.csv
"$scope" fifo B pattern B-pattern.csv
python3 tools/adc_records.py A-pattern.csv B-pattern.csv
python3 pxie.py --require-alignment
```

The development client's `fpga-query` checks authorization and one-time state. Only use `fpga-recheck` after confirming the target and authorization. It briefly enables PCI memory access, checks completion, conditionally reads Ohio and restores the PCI command.

### Planning and preflight checks

`plan` checks impedance, coupling, range, offset, bandwidth, sample rate, trigger settings and record size offline. Its planning limit is 2 GiB. `preflight` also checks the current interface, bandwidth and each card's reported capacity. A common four-input timeline requires a shared clock and trigger.

```sh
"$scope" example > settings.json
"$scope" plan settings.json
"$scope" example finite > burst.json
"$scope" example continuous > stream.json
"$scope" preflight burst.json
"$scope" preflight stream.json
"$scope" preflight settings.json
```

`pxie.py` also accepts `--check`, `--require-probe`, `--require-capabilities` and `--watch`. A single check returns 0 on success, 1 for a read error, 2 for enumeration or resource errors, 3 for a failed probe, 4 for a failed transport check, 7 for an invalid or missing capability table and 8 for failed dual-card alignment.

## Waveform files

```sh
"$scope" analyze waveform.csv
"$scope" analyze waveform.csv settings.json
"$scope" export waveform.csv record.csv settings.json 1
"$scope" window-info docs/v46-session.json A1
"$scope" window-export docs/v46-session.json B2.csv B2
"$scope" archive-info run.pxcap 2
"$scope" archive-raw run.pxcap codes.csv 2 0 4096
"$scope" archive-export run.pxcap volts.csv 2 0 4096
```

- **CSV** uses UTF-8 and a header such as `time_s,A0,A1,B0,B1`. A subset of channels is valid. Provide at least two uniformly spaced, strictly increasing timestamps in seconds and channel values in volts.
- **Binary16 JSON** stores conversion coefficients with the codes, for example `{"startS":0,"intervalS":8e-9,"channels":{"A0":{"gain":0.001,"offset":0,"codes":[-1,0,1]}}}`. Voltage equals `code × gain + offset`.
- **PXCAP** supports record and page navigation. Without calibration coefficients the panel shows raw codes and standard deviation. Keep raw files beside their corresponding session reports, such as the [v37 ADC capture](docs/v37-session.json), [v39 offset response](docs/v39-session.json) and [v42 internal pattern](docs/v42-session.json).

The file analyzer accepts up to two million samples per channel, 128 MiB of CSV or 32 MiB of JSON. It uses the file's actual sample interval. File triggers support immediate and edge modes, hysteresis, pretrigger, delay and holdoff. External digital and software triggers are available for preflight only. Records start at 1. Triggered exports use the original event as time zero and refuse to overwrite existing files.

## Probe compensation and verification limits

**Keep all external cables disconnected during routine setup and acquisition.** Only connect a probe or loopback after the corresponding disconnected baseline passes. Follow the [probe test procedure](docs/probe.md) for the selected mode.

| Experiment | Required configuration |
| --- | --- |
| Direct PFI 1 loopback | Same card, 10 Vpp, 1 MΩ, DC, 20 MHz on all four inputs. **Never connect this output directly to 50 Ω.** |
| P6139B 10× loopback | Same card, 1 Vpp, high impedance, DC, 20 MHz. Do not substitute a direct coaxial cable. |
| Single-probe receive test | Fresh binding, 1 Vpp, 300 MHz, high impedance, DC. After the unloaded baseline, connect only the P6139B to A CH 0. PFI stays off. |
| Dual-probe shared trigger | Dedicated chassis with exclusive use of PXI_Trig0, 20 MHz bandwidth, A CH 0 and B CH 1. Keep A CH 1 unloaded. Follow the unloaded, common-point, split and swapped runs in order. |

The [v291 loopback tests](docs/v291-pfi.json) measured 64 complete cycles per card at a nominal 1.000 kHz and 50.00% duty cycle. The [v292 probe test](docs/v292-p6139b.json) used the dedicated 10× configuration. For offline analysis, run `python3 -B tools/probe_response.py docs/v81-stream/v81-session.json` or pass a `.pxstream` file. The tool reads files without enabling PFI.

External BNC mapping, range and offset accuracy, termination, bandwidth, trigger voltage, actual sample timing and cross-card phase still require independent instruments and reference signals.

## Build and test

Use a clean checkout with full Xcode, the macOS and DriverKit SDKs, and Python 3. Run these commands from the repository root.

```sh
bash test.sh
python3 -m unittest discover -s tests
bash build.sh
build/PXIeHost plan
```

The default build inspects PCI configuration and resources. It omits the main FPGA image and hardware client. For the signed ScopeDesk app, follow the [integrated dual-card build instructions](docs/native-desk.md). That build requires verified hardware and firmware on the same Mac and uses `TOPAZ_DESK=1`. Use `bash build_host.sh` to compile the host alone or `bash build.sh --host-only` to refresh a compatible unsigned bundle.

Use development profiles from the same team. The host needs system extension installation permission. The extension needs DriverKit and [PCI transport entitlements](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.driverkit.transport.pci). After building with the matching identifiers, sign the bundle.

```sh
python3 sign.py "Apple Development signing identity" Host.provisionprofile Probe.provisionprofile
```

For an integrated build, `sign.py` creates and verifies a separate `build/signed-*/ScopeDesk.app`. On a host-only update, `--keep-probe-from /Applications/ScopeDesk.app` preserves the installed extension if its code and profile match. Activating or deactivating the extension changes the hardware binding and may require local approval. File analysis and offline tests do not require activation.

## Repository layout

| Directory | Contents |
| --- | --- |
| [Driver](Driver/) | DriverKit extension, IIG interfaces, Topaz, Tomic, DMA and trigger code |
| [Shared](Shared/) | Acquisition and waveform models and [cross-language headers](Shared/Headers/) |
| [Host](Host/) | CLI, device communication, analog front end, DMA, triggers, replay and diagnostics |
| [ScopeDesk](ScopeDesk/) | macOS app, native integration, analysis, protocol server and tests |
| [tests](tests/) | C++, Swift and Python tests and fixtures |
| [tools](tools/) | Hardware inspection, data verification and offline analysis |
| [docs](docs/) | Design notes, validation reports and playback data |

## Engineering history

The [original Chinese README](README.zh-CN.md) preserves the full version-by-version log and links to the measurement reports. See [earlier sessions](docs/sessions.md) for legacy commands and transfer budgets. The engineering notes cover [FPGA configuration](docs/fpga.md), [clock and ADC alignment](docs/tomic.md), [DMA](docs/dma.md) and [streaming](docs/stream.md). Recent machine-readable results include the [v301 Live runs](docs/v301-live.json), [v303 clock checks](docs/v303-clock.json) and [v304 clock checks](docs/v304-clock.json).
