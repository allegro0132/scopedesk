# Sources, acquisition, and export

The app and MCP use the same [ScopeFrame](../../../Acquisition/ScopeFrame.swift). A frame contains one page from a single record. Its channels share a sample count, units, horizontal axis, and source. If timing is unknown, ScopeDesk keeps the original sample order and disables operations that require time, including frequency measurements and integration in seconds. Neither FIFO lanes nor the DMA word stream have a confirmed BNC mapping.

Use History to review samples in both software and hardware trigger modes. Display refreshes keep no separate list of analysis frames. Use Export to save a selected range. Software Live overwrites the oldest samples as the ring fills. Hardware records follow the selected retention policy.

## Input impedance

Stop acquisition and open **Hardware**, then click CH0 or CH1 on the digitizer in the chassis to see **Input impedance**. Select 1 MΩ (default) or 50 Ω for each input on each module. Channel labels on the main scope show capture impedance as a read-only value. Select CLK IN, CLK OUT, PFI 0 or PFI 1 in the chassis to view details in place. Select CH0 or CH1 to return to input settings. Stopping returns the inputs to high impedance. The group retains the selection for the next run.

Driver v491 supports per-channel 50 Ω termination during independent, shared-trigger, phase-synchronized and single-card interleaved hardware capture. Dual-input capture can use TRIG or PFI. Termination applies only to the sampling inputs. Select 20 MHz, 175 MHz or full bandwidth at initialization. Software Live still requires independent acquisition for 50 Ω. Probe factors stay unchanged. Disconnect passive probes, disable PFI 1 on that module and verify the source can drive 50 Ω. Keep peaks within ±5 V per the [input protection specification](https://download.ni.com/support/manuals/374020h.pdf#page=4). The capture range remains 1 Vpp.

## Sources and units

| Input | Default unit | Raw option | Axis and constraints |
| --- | --- | --- | --- |
| Simulation | V | No hardware codes | Simulated rate. Resume at a specified sample. |
| [WAV audio](WaveAudio.md) | FS | Voltage and ADC codes cannot be recovered | 1…8 channels, paged together. Integer PCM at 8/16/24/32 bits, floating point at 32/64 bits, and their extensible variants. |
| [SigMF](SigMF.md) | FS or a declared unit for floating point | Decoded according to metadata | One real stream or interleaved I/Q. Pages stay within each capture and retain absolute sample numbers, sample rate, and tuning center when known. |
| Voltage CSV | V | ADC codes cannot be recovered | UTF-8, first column `time_s`, then any nonempty subset of A0, A1, B0, B1. Up to 128 MiB. |
| [I/Q CSV](SigMF.md#csv-and-wav) | V, FS, code, or word | Read from column suffixes | Two columns on one time axis, e.g. `time_s,I,Q` or `time_s,I_FS,Q_FS`. I is real, Q imaginary. |
| Binary16 JSON | V | Signed 16-bit codes | `startS`, `intervalS`, and per-channel `gain`, `offset`, `codes`. Up to 32 MiB. |
| [PXCAP](../../../../Shared/CaptureArchive.swift) | V if calibrated, otherwise signed 16-bit codes | Original codes always available | Recorded sampling clock and trigger origin. Supports segments and pages across block boundaries. |
| Code CSV | code or word | As stored | `sample` gives the index, `time_s` a known clock. Channel names and unit suffixes are retained. |
| 96-word FIFO CSV, host JSON, or cache | code | Unsigned 32-bit words | Word number. Supports legacy internal patterns, numbered normal and pattern records, and seven-frame offset-response CSV. |
| DMA RAW, internal pattern report, or cache | word | Unsigned 16-bit words | 1024, 4096, or 16640 bytes give 512, 2048, or 8320 little-endian words. A bare file establishes length and word order only. |
| Normal ADC DMA report or cache | code | Unsigned 16-bit words | After transport and format checks, interpret left-aligned 10-bit two's complement, −512…511. |
| Math CSV | From header | Inputs cannot be recovered | `M` means volts. Suffixes such as `M_V/s` carry the result unit. |

Each page holds up to 2 million samples per channel. The same limit applies to voltage CSV and Binary16 input. A timed CSV needs at least two rows of strictly increasing, evenly spaced timestamps. Voltage is `code × gain + offset`. An uncalibrated PXCAP keeps its declared clock. The input range alone cannot supply voltage calibration. ScopeDesk validates every block, pairing, trigger, and SHA-256 digest, including data outside the requested range. Metadata carries the declared source, `digitizer` or `fixture`. A matching digest cannot establish device identity.

### Indices and pages

- `record` starts at 1 and `first` at 0. `limit` caps the page length. The last page can be shorter. Starting past the last point produces an error.
- The returned frame's `first` is the page's starting position in its source record. Its time is `startS`. Local sample `i` occurs at `startS + i × intervalS`. Slicing preserves the source position.
- Suppose `archive-raw` exports `sample,A0_code` with indices 1050, 1051, 1052. Opening with `first=1` selects the second row and returns `first=1051`. In metadata, `details.firstSample` is 1050, `availableSamples` is 3, and `totalSamples` is the last known index plus one, 1053. The file contains no earlier samples.
- Timed CSV preserves the start time but numbers rows from zero. Use a `.scope` snapshot to retain provenance, record number, offsets, units, and the interval even for a single sample.

### Separate four lanes

Open a single-stream FIFO or DMA file, enable splitting at stride 4, and read the selected page. The hardware cache and manual single-shot controls have the same option. Start on a complete four-word group. The starting index, requested length, and total length must all be multiples of 4. The lanes are L0, L1, L2, L3. For example, 96 FIFO words give 24 samples per lane and 4096 DMA bytes give 512. Lane `k` at grouped index `s` comes from word `4 × s + k`. Measure, compare, crop, export, or share each separately. Grouping by word order leaves the physical inputs and sampling interval unknown.

## Simulated acquisition

[ScopeSimulation](../../../Acquisition/ScopeSimulation.swift) generates each sample directly from its channel settings and index. A fixed configuration and seed give the same result at the same position. Adjacent pages join sample for sample. Enabling other channels leaves this channel's noise unchanged. Defaults are 1 MS/s, 8192 samples per channel, seed 5160.

| Channel | Waveform | Frequency | Amplitude and phase |
| --- | --- | --- | --- |
| A0 | Sine | 1 kHz | 1 V peak, 0° |
| A1 | Sine | 1 kHz | 0.7 V peak, +60° |
| B0 | Pulse | 500 Hz | −0.3 to +0.3 V, 25% duty |
| B1 | Triangle | 250 Hz | 0.5 V peak |

`amplitudeV` is the peak amplitude. Sine, square, triangle, and sawtooth range from −1 to 1 before scaling. Pulse switches between 0 and 1, with `duty` a fraction between 0 and 1. A linear sweep runs from `frequencyHz` to `endHz` in `sweepS` seconds and repeats with continuous phase. Oscillation frequencies must be strictly below half the sample rate. Ideal sampled waveforms such as square waves can alias at higher harmonics. `dc` outputs `offsetV`. `noise` is uniform pseudorandom noise with peak `amplitudeV`. Every waveform can add an independent uniform component of peak `noiseV`.

## Native SD200 capture and playback

### One module or an acquisition group

In ScopeDesk v424 for Mac, check PXIe-5160 modules in the group bar at the bottom of **Live**. The first scan creates a group, even with one module. In a chassis with multiple 5160s, stop capture to change the selection. P numbers are PXIe-8379 switch ports and can differ from the chassis slot numbers. Select a replacement service explicitly after reconnecting. A and B below refer to the original two-card panel.

Choose the trigger mode in the top toolbar. With automatic connection enabled, the first **Software trigger** session starts rolling acquisition automatically. Returning from hardware trigger waits for the previous run to stop, keeps its records and starts one rolling session. Software trigger search controls how the signal is framed. Stop stays in effect across scans, language changes and analysis tabs. **Hardware trigger** waits for **Single** or the run button.

1. Open the group menu to create or switch groups. The settings button opens **Devices** for individual initialization, reset and saved setups. Ordinary Live preparation uses 1 Vpp, 20 MHz, DC and 1 MΩ. Disconnect inputs, probes, clocks and trigger cables from the affected modules before full initialization or internal clock adjustment.
2. In **Independent**, choose the card to adjust. When the cards or channels do not fit in one row, use the list button at the end of the row to select them or scroll horizontally. Set each module’s rate, trigger, depth and level separately. A hardware run starts all selected modules. You can stop them individually. Hardware traces use each module’s own REF as zero. Rolling traces end at each module’s newest sample. These origins can represent different physical times.
3. **Software trigger → Shared start** uses matching rates and RAM windows. The rate at the upper right applies to every enabled channel in the group. To set individual rates, use **Acquisition group → Devices** under software or hardware trigger. Independent modules can use different rates, shown as “Per-card rates” in the main view. Shared start and shared trigger follow the source module. Changing the rate during Live briefly interrupts capture and starts a new history at the new rate. The analysis window keeps its selected sample count, so its duration changes with the rate. In independent mode only the selected module restarts. Shared start rearms the whole group. Save any required samples first. End continuous recording or turn off retention on stop before switching rates. The clock icon shows the available history duration. Select a module before switching to use it as the source and apply its settings to the group. If the selected rate does not support shared start, the group uses 20 MS/s. Switch back to Independent to restore each module’s settings. Once all receivers are armed, the source emits a start pulse on PXI_Trig0. Waveforms and automatic measurements refresh together for the same interval in every module’s memory. If one module is busy, the plot keeps the last complete set until the next shared window is ready. Acquisition and recording continue. Small changes in noise peaks leave the vertical scale stable on each lane. Measurements still use the current samples. To fit the scale to the current signal, choose **Reset vertical scale** from the channel menu. A new group defaults to 20 MS/s per module. Stopping Live freezes the last frame. Open **History** to review all samples still in RAM for this group. Drag the window, choose a sample count per input and click **Back** at the top left. Starting the group again or quitting releases this temporary history. To keep a separate group recording, select **Record Live → Keep group recording on stop** while running. This setting resets on the next run. After stopping, use **Import → View recordings** to save it. The panel shows the current recording number and size alongside the record count, payload size and unsaved count across all groups. Use the recording menu to switch between traces from the same setup. Numbers stay fixed until you quit, even if you release an earlier recording. Live assigns equal windows at each start based on available memory and other active groups. To cap usage, open **Acquisition group → Devices → Software trigger**. The default limit is 2 GiB per card. Two cards at maximum use 4 GiB for raw samples plus index and transfer buffers.
4. In **Hardware trigger → Shared trigger**, select the source module and set its input and edge. Other members listen automatically. A pair keeps its record length, two-segment setting and holdoff when you swap the source. Levels and calibration stay with their inputs. Three or more modules use the fixed full-rate segmented route after full preparation. Only one group can use PXI_Trig0 at a time.
5. **Phase sync** needs two fully initialized modules with internal timing support. Use 2.5 GS/s and 4,096, 16,384 or 65,536 points per input. Open **Clock setup** and follow the instructions to align the internal clocks. Capture requires verification of both devices in the same session. Check again after changing modules, losing reference lock or resetting. Backplane alignment leaves analog path and probe delays unmeasured.

The plot uses one horizontal axis. Toggle the eye icon to show or hide a trace. Click a channel name to select the analysis input. In a shared group you can run FFT or bus analysis on the listener while the source keeps driving the trigger. Use the channel menu for solo, probe attenuation, vertical gain and position. Stack or overlay the traces and drag the two cursors. Each trace uses its actual sample interval. The plot leaves gaps beyond shorter records. Switching modules maps the time window and both cursors onto the new record, within its bounds.

Automatic measurements use consecutive samples. If the gate spans more than 262,144 points on another module, select a channel on that module to measure it. Missing readings show dashes. Resizing the rolling RAM window affects the selected module in independent mode and all members in shared start. To save the entire group, enable retention during the run, stop it and choose **Import → View recordings**. Live recording to a single-clock `.scope` file covers both modules when P2 and P3 share a start. Other combinations record the selected module’s two inputs.

**Software Live recording** works while Live is stopped or running. In Acquisition, choose timed, continuous or sample count recording. The initial setting is 5 seconds. Press Record to use the current selection or use its arrow to choose another mode. Confirm the .scope destination to start Live if needed and record new samples. Canceling the save dialog leaves acquisition unchanged. Live continues after recording finishes.

Use **Trigger timing** on a shared recording to check start order or event intervals. **Compare modules and correct delay** estimates delay from a common nonrepeating broadband signal. A common tone in a full-rate capture also permits interleave and phase correction within one cycle. A single tone cannot resolve whole cycles of delay. Results include input paths, probes and cables. Software correction preserves original codes and applies to this selection only. A shared reference and trigger cannot establish ADC sampling phase alignment.

For `.pxmanual`, `.pxinput` and simulated `.pxpassive` files, enable **Estimate mV from this record’s table**. The four-column view and the interleave preview use the same per-input coefficients. The choice follows the page and record. Opening another file restores raw codes. The vertical axis, cursors, software trigger and selection export use `mV-est`. Simulated CSV columns end in `mV-est-sim`. Estimates refer to internal input paths. External voltage and BNC mapping remain unverified. A full-record export always keeps raw codes.

**Capture fixed offset** records the ADC baseline with two local reference commands per card. Set each input from −4 to +4 steps of 1/32 of the selected span. The panel shows the target, estimated voltage at code zero and DAC code. Both records use the same offsets. Playback uses values derived from the file. Keep both cards disconnected, load both tables, apply ADC trims and verify both front ends first. Capture A before B. Open each `.pxmanual` file to inspect its two full-rate records and per-column level estimates. The comparator stays unused. The two cards run independently.

After checking calibration, ADC readback and the front ends on both cards, choose **Hardware edge records**. Keep all cables disconnected. Select the input, slope, threshold in mV and **Records per arm**, then run A before B. The default is two. Independent captures can request four or eight records from v155 and a single record from v157. Single shot waits for the first hardware edge. Four and eight records have passed disconnected timeout tests on hardware. The new 16-record option in v196 also expired with no edges on both cards. From v158, choose **Pre-trigger** to keep the original reference position or set it to 25%, 50% or 75%. The record length stays fixed and replay opens at the selected reference page. The three new positions are simulation tested only. The default wait limit is 40 ms per card. A full set enables waveform DMA and a `.pxinput` file. A timeout saves the completed count and a report. Select a record to see its reference and the tick interval from the previous edge. This ends acquisition on the current binding.

Files ending in `.pxpassive` are synthetic pulse tests. The workbench labels them **SD200 simulation**.

### Single-input software Live

1. Stop Live and select **Independent**. Choose **… → Live input** for the module, then choose **CH 0**, **CH 1** or **CH 0 + CH 1**. You can also change each card in **Devices → Software trigger**.
2. The rate menu above the waveform changes all active inputs. When every active module uses one input, it offers approximately 208.33, 250 and 277.78 MS/s in addition to the standard rates. In a mixed group, use **Devices** to set the faster rate on a single-input card. All cards share the chassis link. With the v468 driver and no competing group, two independent cards can reach 92.593 MS/s per input with three active inputs and 69.444 MS/s with four. Hiding a trace leaves that input active.
3. Restart Live. The trace keeps its connector number. Stop and drag the selection in **History range** to review samples. At the same rate and RAM capacity, one input doubles the review time. At 20 MS/s, 32 MiB holds about 839 ms for one input or 419 ms per input for two. Recording is optional.

Selecting an interleaved hardware input also sets the Live input on compatible independent modules. Changing only the Live input leaves hardware trigger settings intact. Choose both inputs on all modules before switching to a shared start.

### Single-input 5 GS/s interleaving

From v449, stop the independent group and choose CH 0 or CH 1 for each module in **Live → Hardware trigger → … → 5 GS/s interleaving**. The same setting is under **Devices → Hardware trigger → ADC input**. Prepare both inputs at 1 Vpp, DC and 1 MΩ, with the same 20, 175 or 300 MHz bandwidth. Trigger, display and measurements use only the selected connector. Changing this setting leaves acquisition idle. Choose **CH 0 + CH 1** to return to two inputs.

On an uninitialized module, choose **Hardware trigger bandwidth** for manual initialization. Software trigger still initializes at 20 MHz. To keep the last check for each input and bandwidth, choose **Export reference…** before checking again, resetting the module or quitting. Open the `first` and `rearm` folders separately to inspect the two sets of raw records.

The nominal interval is 200 ps. Analog bandwidth still depends on the front end. The 16 lengths span 8,192 to 1,073,741,248 samples. Circular overwrite, stop when full, pairs and holdoff use the hardware trigger settings. Above 536,870,336 samples per record the second arm follows readout of the first record. An edge during readout can be missed. Software Live has a separate rate setting.

**Disconnect every lead from this module** before choosing **Calibrate four cores…**. Starting clears the previous correction for this input and bandwidth. After two internal reference records the driver returns to dual input, realigns and tests the same coefficients on two more records. When all four pass, select the DMA order to inspect relative gain, offset and skew. A missing or unstable signal leaves new captures uncorrected. Zoom in for corrected samples. The overview keeps raw extrema and recordings preserve the original codes and their correction. Internal step captures have passed on two modules. An insufficient reference tone leaves relative gain, phase and absolute timing unverified.

**Trigger calibration** checks the comparator separately. With a manually initialized 20 MHz input and all cables disconnected, run 54 internal steps on the selected input and slope. Verified adjustments apply within ±40 mV for this connection. Four-core and dual-input results are stored separately.

### Automatic interleave correction for full-rate Buffer records

Choose a Buffer recording, module and segment in **Acquisition groups**. **Interleaved ADC correction** is on by default in v339. Each ADC pair reports its gain mismatch, time skew and improvement on independent validation data. A weak periodic signal also shows the carrier frequency. For these signals, v351 estimates gain and phase with two sets of windows offset by half a window and reserves half of the record for independent checks. If a check fails, that input keeps its raw codes and displays the reason.

The preview and **Inspect waveform** use the same coefficients across pages. Switching inputs between modules or selecting another segment starts a new check. Both traces omit 80 samples at each end of a corrected segment so the filter always has real samples. Interior pages include neighboring data for filtering. Switch correction off to see the original endpoints. The recording and its DMA files stay raw. Waveform CSV labels `buffer-fir01`, `buffer-fir23` and `buffer-fir-both` identify the corrected inputs. Values are in ADC codes at nominal sample times.

### Onboard deep memory in Live

Set **Points per input** in **Acquisition group → Devices → Hardware trigger**. In independent mode set each module separately. CH0 and CH1 on a module have the same length. A shared trigger uses the source length for both modules. Switching back restores individual lengths. Choose **Software trigger** to access advanced memory settings. Switching settings tabs does not start acquisition. Changes apply to the next acquisition. Drivers that support grouped records offer 16 lengths. Choose 4,096, 16,384 or 65,536 points, a power of two from 262,144 through 268,435,456, the 268,435,168-point setting for edge pairs, or the maximum of 536,870,624. Each length supports **Circular Buffer**, **Stop When Full** and **Single**.

For all lengths, use modules prepared automatically at 1 Vpp, DC, 1 MΩ and 20 MHz. Trigger on CH 0, CH 1, TRIG or a PFI input. Every record includes both channels. Edge pairs, trigger holdoff and shared analog triggers work at every length. CLK IN and event outputs on that module still require a short record.

**Edge pairs** keep two records together. Turn holdoff off or choose 2.5, 5, 10 or 20 ms. Choose **268,435,168 points** or fewer to capture both edges in one hardware arm. At either longer setting only one record fits on each module. Its capture duration exceeds the longest holdoff. The next arm starts after readout, so intervening edges can be missed. Both buffer policies retain or replace whole pairs.

Lowering the sample rate increases the duration at the same depth. The largest record spans 214.748 ms at 2.5 GS/s, 10.7 seconds at 50 MS/s and about 537 seconds at 1 MS/s. The board fills the pretrigger region before accepting an edge, then records the rest. The progress bar above the waveform shows the stage. The card waits for the edge until you press **Stop**.

**Results stay in Mac memory.** Long records usually retain up to 2 GiB of raw codes per module. A pair captured in two arms takes up to 4 GiB per module. Allow extra memory for incoming data, a held trace and snapshots being saved. Only complete, verified records appear. Choose **Record Live → Save all records** to write both inputs. Allow space for every retained record. A pair at maximum depth on two modules has nearly 8 GiB of raw codes. Save before starting a new run or quitting.

The main canvas and the overview below it cover the analysis window and work as in rolling Live. The standard window is 65,536 points around the trigger. **History** shows the entire record and moves the window. To put a complete deep record on the canvas, choose **Whole record** in the **Analysis window** menu on the second row. Pinch to zoom, drag the plot or the overview selection to pan, and press ⌘0 to see the whole window. ScopeDesk loads the data for each position and zoom level by itself. A wide view shows the minimum and maximum of each column. Closer views show every sample. The amber T marks the hardware trigger. When it is outside the view, an arrow shows its direction, and the **Trigger point** button below the canvas returns to it. At 2.5 GS/s, interleave correction is available for views of 57,184 samples or fewer. Changes to trigger settings during replay apply to the next capture. Adjust reset hysteresis under **Advanced options**. For measurements and exports, **Detail** selects the loaded data. **View** and **Cursors** select smaller ranges within it. While the second row shows **1 in N samples**, measurements and exports use the reduced data. Zoom in to use every sample. The complete samples.i16le file contains chronological groups of four little-endian signed 16-bit words. At 2.5 GS/s their order is CH0[n], CH0[n+1], CH1[n], CH1[n+1]. Below that rate it is CH0[n], CH1[n], CH0[n+1], CH1[n+1], as recorded in records.json. Shift each signed word right six bits to recover the ADC code.

Choose **Import → Open acquisition recording…** and select the folder with records.json and samples.i16le. Replay checks the saved codes and uses the original trigger coordinates, scales and sample rate. Older capture.json folders from builds through 412 remain readable on their original module port.

### Live hardware trigger

Select **Timed** (initially 5 seconds) or **Continuous** under **Acquisition → Record**, or choose a preset from the toolbar menu. The main Record button uses the selected mode. Choosing a destination starts circular acquisition when idle or begins saving new records from a running circular acquisition. The timer starts immediately. Expiry and **Stop recording** leave acquisition running. Stopping acquisition also finishes the recording.

Only complete trigger records received during recording are saved. No trigger means no file. Each batch creates a Records folder in the chosen directory. Independent cards save separately and shared triggers save as pairs. Use **Import** to reopen a batch.

**Shared analog trigger**  Driver v416 also supports this mode after automatic preparation at 20 MHz and 1 MΩ. When both modules support grouped records, choose any record length and sample rate. Prepare two 5160 modules for 1 Vpp, DC and 1 MΩ at the same bandwidth. Check that both have locked to PXI_Clk10 and that no other instrument drives PXI_Trig0. Choose **Shared trigger** and the source in the toolbar. Use CH 0, CH 1 or TRIG and turn off the PFI and CLK OUT outputs. Choose **Continuous** or **Fill** to rearm, or **Single** to wait for one complete group. Stopping either participant ends the group. For independent operation choose **Independent**.

One plot shows all four inputs for the same event. Short full-rate records keep up to 32 events in RAM. Only verified pairs update the four traces. Idle waits produce no records. Manually exporting CSV preserves separate time and voltage columns for each module. By default each module uses its own reference origin. The receiving module has 6.4 ns reference ticks.

At full rate with 16,384 or 65,536 points, **Paired DMA** starts automatically when both modules support it. Each reader waits for both modules to finish capture. Idle waits and incomplete groups transfer no waveforms. **Last release gap** measures how far apart the readers saw permission to start. It is independent of sampling phase. **DMA progress overlap** counts pairs with overlapping intervals of measured byte progress. Fast transfers can finish between polls.

Under **Display**, **Both records ready** measures the time from the source detecting a complete group until both drivers publish the records. **Rearm after hit** ends at the next source arm. **Rearm after idle** runs from the listener detecting expiry to the next source arm. It excludes incomplete groups and stops. Expand **Idle handoff** to see how long the source takes to detect the stop after the listener publishes its receipt, then rearm. The total also includes the time it takes the listener to publish its receipt. Each line shows the latest interval and, when available, the median and 95th percentile of up to 32 intervals. A two-segment group counts once.

**Align internal clocks**  Stop the group. Disconnect every external cable from both modules. Prepare both at factory phase with the same 20, 175 or 300 MHz DC high-impedance setting. Reserve PXI_Trig0 for this pair. Select the receiver, then choose **Clock → Align internal clocks** on the source. Keep the cables disconnected until the check finishes. ScopeDesk uses internal bias steps and adjusts the receiver's volatile phase setting. The factory tables stay intact.

* To start Live after alignment, first select the source, edge, level and record length under **Trigger**. Choose **Clock → Align and start Normal**. Review both modules and the trigger settings. Keep the cables disconnected. Internal test steps are used for alignment. Normal then waits for the selected trigger. Stopping, closing the window, changing modules or failing verification cancels the pending start.
* **Pause before trigger 65** defaults to no extra wait. To check phase stability, select 1, 5 or 15 minutes. Both modules stop acquiring and release their DMA mappings during the pause. ScopeDesk reserves both modules and the trigger line. It checks the device identities and phase codes before resuming, then confirms the elapsed time using both REF counters. Stopping cancels any pending Normal run. Keep all external cables disconnected throughout the check.
* ScopeDesk measures common clock pulses before and after 128 shared triggers from the source CH 1 comparator. It reports the final phase difference and drift. If the measurements fail the quality checks, ScopeDesk requests a return to factory phase. Check both modules after a driver fault.
* Select **Display → Receiver time axis → Backplane reference**. Hover over either trace to read the closest sample on each module. Times belong to those samples. Gaps remain blank. A source TDC code outside the calibration table leaves local time and coarse ticks available. If the first code was outside the table, relative times stay blank for that run. Later valid records can still use the backplane reference. CSV export retains raw samples and local times and adds backplane times for qualified records.
* The internal phase is measured modulo one 400 ps sample period. The backplane axis includes routing delay. Measuring input and probe delays requires a common analog signal. Repeat the alignment after a reset, module replacement or driver change. Stop both modules and choose **Return both clocks to zero** to undo the adjustment. If the hardware still holds a phase setting after you reopen ScopeDesk, select the same pair and return both clocks to zero before aligning them again.

After automatic preparation, choose the module, source, edge and level, then **Continuous** or **Single**. **Trigger position** is below the level control. Set the point count in **Acquisition group → Devices**. Filtering and hysteresis are under **Advanced options**. For a cross-card test, check the wiring, enable PFI 1 on one module with the upper-left square wave control, then choose the other module’s input as the trigger source. With one PFI 1 square wave running in rolling Live, select **Hardware trigger** directly. Output pauses briefly during the transition and resumes on the original module. The other module receives the trigger. Use the hardware menu to turn the output off. Leaving rolling Live with both outputs active turns both off.

In the native Mac app, choose **Hardware trigger** in the Live toolbar or press **Shift-Command-T**. The switch is to the left of the run buttons and keeps the open tab on the right. Select an initialized PXIe-5160 with both inputs set to 1 Vpp, DC and 1 MΩ at the same bandwidth. **Trigger source** on the **Trigger** tab selects both the card and its input. Opening the trigger tab leaves the card idle.

**Multi-record acquisition** on the **Acquire** tab sets what happens when the record buffer is full. Both choices use the same trigger settings and show the records in the same way.

| When the buffer is full | Run button | Behavior |
| --- | --- | --- |
| **Circular Buffer** | **Continuous** | Runs until you stop it. The newest records replace the oldest. |
| **Stop When Full** | **Fill** | Stops by itself. Every captured record is kept. |

The **Trigger** tab shows the capacity. A 2 GiB module holds 8,192 records at 4,096 or 16,384 points and 2,048 records at 65,536 points. Each long record reserves 1,152 additional bytes to exclude repeated samples at the end. This leaves room for 2,045 records at 262,144 points and one record at either of the two largest settings. A single slot must finish readout before rearming. Two modules sharing a trigger retain up to 32 records each, subject to slot capacity. Edge pairs stay together. Stop When Full locks level and trigger position for the run.

Stop before changing the length. With more than one slot, the FPGA can rearm while completed records transfer by DMA. If triggers outrun DMA, the status line counts overwritten records. Choose **Stop When Full** to retain every accepted record. The largest record occupies one slot. Circular capture at that length rearms after readout, with a gap. There is also a gap between FPGA batches. **Single** stops after one record or one complete edge pair.

**Stopping and rearming.** In multi-record mode, **Stop** freezes acquisition. DMA continues until it has transferred the completed records still available on the board. A long record or a backlog may take a few more seconds. Single, paired and shared triggers show only complete, verified results. If a record finishes during shutdown without a read permit, the status line counts it as **discarded at stop**. Once the operation finishes you can start again without a reset. The time scale follows the current zoom in ns, µs, ms or s.

After repeated rearm failures on short records, ScopeDesk may switch to arming each trigger separately once the driver confirms a safe stop. The panel warns of a gap between triggers. Circular history keeps the records already received and continues numbering new ones. Only a full history replaces the oldest record. Long records and a partially filled **Stop When Full** run stop with their records intact.

Starting with v417, an automatically prepared module can drive the PFI 1 square wave again after a hardware trigger session. End any single or shared acquisition on that module before selecting it as the source. Use a separate module as the receiver.

**History and the analysis window.** The hardware trigger has the same **Record Live** and **History** buttons as the software trigger. **History** shows the whole record, with an amber line at the trigger. The marked band is the analysis window. Drag on the waveform to move it, then click **Back** at the top left to see this part on the canvas. The canvas and all analysis use only the window. Choose its length in the **Analysis window** menu, from 1,024 points up to the whole record. The window keeps its distance from the trigger in every new record. **Move window to trigger** brings it back. In a larger window of a deep record, spectra and decoders use up to 57,184 consecutive points, around the trigger if it is in view.

**Select a record.** If a run has more than one record, the second row of the canvas shows its place, such as **Record 8 / 40**. Use the arrows to step. Click the text for a slider, a search by trigger number and the time since the previous record. The selected record stays on the canvas while acquisition continues, even after the buffer overwrites it. **Latest** follows new records again. During capture, **Hold display** next to **Stop** keeps the current record on screen. Incoming records continue to update the history at every length. Two modules with a shared trigger allow the selection only after capture.

**Record Live.** **Record by trigger count** stops at a chosen number below capacity. Save all retained records to one folder at any length. Short records also support CSV export. For a shared trigger or CLK IN, export single records as CSV.

Software and hardware sampling rates are independent. Stop capture, choose the rate at the upper right of the waveform and set **Points per input** in **Acquisition group → Devices**. The v436 extension offers 25 divided rates and 2.5 GS/s on compatible inputs. Earlier extensions retain 16 divided rates. Use the internal sample clock with PFI and CLK OUT outputs off. Rolling Live lists only supported sustained rates. Changing the rate preserves the points per input. For example, 16,384 points at 50 MS/s cover 327.68 µs. Frozen traces keep their original time axis until the next capture.

**Acquire** on the right shows the trigger status, count and event rate. Use **Trigger** to choose the source, edge, level and trigger position. Set the point count in **Acquisition group → Devices**. Use **Display** for zoom and interleave correction. Open **More hardware options** at the upper left for the square wave, calibration status and temperature. Stop capture to access **Outputs**, **Clock** or **Cal** from that menu when supported by the selected module. Check wiring and output settings before starting.

With v338, prepare the disconnected module at 20, 175 or 300 MHz. The trace conversion and local comparator use the verified filter on the module. Per-frame interleave correction remains available at the wider settings. Version 350 adds internal DC and comparator calibration at both wider settings. Internal AC and temperature checks, CLK IN checks and rolling Live still require 20 MHz. The TRIG path and trigger reject filters are independent of the bandwidth of the two traces.

1. Choose CH 0 or CH 1, a rising or falling edge and an input level between −250 and +250 mV in 2.5 mV steps. Enter the voltage at the card connector, accounting for probe attenuation. The readout shows the calibrated trip and rearm levels.
2. For short records, choose 4,096, 16,384 or 65,536 points per input. At a nominal 2.5 GS/s per channel these span 1.6384, 6.5536 or 26.2144 µs. The hardware timestamp and the TDC fine code locate time zero for each record.

   **Trigger position** works as it does for the software trigger. Move the slider between 0% and 100% in steps of 0.1%, or drag the amber triangle above the plot. Click the percentage to return to 50%. The line below the slider shows the time before and after the trigger. At 0% the record shows mostly what follows the trigger, at 100% mostly what precedes it. You can change it during continuous capture. The card then waits for a trigger at the new position.

   All lengths support trigger positioning. Long records keep at least 4,096 points on either side of the trigger. The panel shows the effective duration on either side.
3. **One edge** is the default. At 4,096, 16,384 or 65,536 points, choose **Edge pair** to capture two edges of the same polarity on the FPGA before readout. Between edges the signal must cross the reset threshold. Both edges share about four seconds. At lower sample rates v417 reserves time for both post-trigger intervals and the second prefill. At 1 MS/s with 65,536 points, a centered trigger and no holdoff, the card stops waiting for new edges after about 3.70 seconds. A segment in progress can reach a safe stopping point. If both checks around Stop show just one completed segment, the incomplete count increases. The last complete pair stays visible.

   **Hardware trigger holdoff** is available only for edge pairs. Leave it off for the shortest spacing. To skip a train of pulses after the first edge, choose 2.5, 5, 10 or 20 ms as the minimum interval between the two hardware references. Holdoff starts at the first edge. It discards pulses during the interval and does not extend the four-second wait.

4. **Continuous** keeps rearming. With **Stop When Full** the button reads **Fill**, and capture ends when the buffer is full. The side panel says whether the FPGA rearms itself or the card rearms after each readout. **Single** waits for one verified record or a complete pair and stops. A quiet interval increments the wait counter and preserves the last hit. Space starts Continuous or Fill, or stops the selected module. Switch tabs to start or inspect another module independently. Closing the window stops every receiver in the window.
5. Each module keeps as many records in RAM as the buffer holds. Each edge of a pair counts as one record. Stop, select a record and export it to CSV. Time is in nanoseconds and both inputs are in estimated millivolts regardless of zoom. Δ REF gives the measured interval between edges. The FPGA needs time to finish the first record and fill the next pretrigger buffer.

Stop ends a quiet wait early. The waiting percentage uses completed arms. **Reset hysteresis** offers Auto, 1%, 5% and 10% plus the calibration margin. Disconnect all cables on that module before running internal calibration. Each channel and polarity can have a separate ±40 mV trip correction on this binding. The rearm setting still uses the factory table. The **T** reading interpolates between adjacent samples and can differ from the trip setting. Internal calibration cannot establish external voltage accuracy.

With one arm per trigger, readout and rearming introduce gaps. When the FPGA rearms itself, there is one gap every 12,288 records, or every 3,968 with driver 407. The gap grows when readout cannot keep up with the triggers. The rate in evt/s counts received events over elapsed time. Use rolling Live for continuous history or segmented group Buffer for a shared reference across modules. Each independent receiver has its own time zero.

### TRIG, PFI and trigger filtering

Select TRIG to use the dedicated TRIG BNC. The input uses 10 Vpp, DC and 1 MΩ. Set a trip level within ±2.5 V in 25 mV steps. PFI 0 and PFI 1 accept TTL edges. Select a slope only. Both digital inputs use 6.4 ns reference ticks by default. On supported modules **PFI 0 · TDC** requires a fine timestamp for each hit. The result includes cable and module delays. PFI 1 offers coarse timing only. Every source records the same two traces, CH 0 and CH 1.

Choose **HF reject** to reduce high-frequency ripple on a slow transition or **LF reject** to trigger on fast transitions in the presence of drift. These options filter the analog trigger path independently of waveform bandwidth. Check the trip level after switching filters. Local trip calibration applies only to unfiltered channel triggers.

Use **PFI event** to send an acquisition state to an unused PFI pin. A trigger input cannot also drive an event. **Ready for reference** indicates readiness. To mark the actual trigger, select **Reference trigger detected** with CH 0, CH 1, TRIG or PFI 0 · TDC. **CLK OUT** exports the reference clock. Outputs default to off and operate only during an arm. Stop both modules and turn off the outputs before changing cables. Never connect two outputs or patch CLK OUT directly into CLK IN.

### PFI 1 square wave

Use the upper-left square wave control to select a module and enable its 1 kHz output. Turn it off with the same control after the test. Leave the output open or connect only a compatible high-impedance input. Never connect 50 Ω, CLK IN or another output. If release is unconfirmed, leave the wiring in place and check the module state.

### External clocks and single acquisition

On the **Clock** page, use **Clock input check** to choose and test a clock. CLK IN is an AC-coupled 50 Ω input. Use a source meeting the module specifications. Select a 10 MHz external reference or enter the external sample clock frequency in integer Hz from 1.25 to 2.5 GHz. Choose **Check and restore**. If the source is missing or the PLL loses lock, inspect the report and wait for recovery to PXI_Clk10. This checks lock and approximate frequency. Timebase accuracy and inter-module phase require separate measurements.

After a successful check leave the source connected. Choose CH 0 or CH 1 and **One edge**. Disable trigger filtering, PFI events and CLK OUT. Use **Single with CLK IN**. From v349 the driver measures the clock again after ADC alignment. If the frequency check fails, the module skips the arm and reports whether the backplane clock was restored. The driver restores the backplane and verifies the ADC after capture. Repeat the check before each use. Normal and the standard Single button use the backplane clock.

### Module self-calibration and waveform correction

At 300 MHz and high impedance, ScopeDesk uses the slope of the internal falling edge to estimate the trip level. This leaves timestamps and raw waveforms unchanged. If verification fails, the notice gives the level with the worst median error and the record number of the largest individual error.

After warm-up, stop the module and disconnect all inputs, triggers, clocks and outputs. With both inputs at 1 Vpp, DC, 1 MΩ and the same bandwidth, open **Calibration** in **Hardware trigger** and select **Self-calibrate this module**. Verify the module and bandwidth, then keep the module disconnected for all internal measurements. The 20 MHz setting takes 264 measurements. The 175 and 300 MHz settings take 276, including extra falling edge checks. The app rejects the run if it cannot resolve the timing of the internal step. Each bandwidth has separate results. The app uses older entries only at 20 MHz. The app uses only independently checked corrections and preserves the factory table. Repeat after reboot or reset. These measurements cover relative interleaving and local trip errors on this range. Absolute accuracy requires an external standard.

To check just one falling edge level, keep the module disconnected as above. At 175 or 300 MHz, select CH 0 or CH 1 and a falling edge. Set the level to −40, −20, 0, +20 or +40 mV. Under **Calibration**, choose **Calibrate only…**. After 42 internal steps the switch identifies the verified level. The latest successful measurement for that setting wins. Other levels still use a valid full sweep or the factory table. Turn correction off to use the factory table directly.

Select **Read board temperature** on an idle module for a single local sensor reading. Where supported, self-calibration saves the starting and ending temperatures. The panel flags changes above 3 °C during calibration or between the end and your last manual reading. Allow the module to warm up and follow the disconnection steps above. Missing readings stay blank. There is no polling during acquisition.

To check the internal sine path, turn off all outputs and disconnect every cable on the module. Select **Cal → Check ADC gain and phase**. Both inputs briefly switch to **50 Ω**. Only a qualified sine enables the 16 temporary offset measurements that identify the ADC cores. The panel shows odd/even gain and residual delay only if both channels pass repeatability checks. This diagnostic saves no calibration values. Keep the module disconnected if restoration is unconfirmed.

On the **Display** page, **Interleaved ADC correction** checks gain, offset and time skew separately for each input at the recording’s sample rate. With CLK IN, the app uses the selected clock and skips the internal DC correction. Weak signals and failed checks leave unverified corrections disabled. Turn correction off to compare raw samples. The CSV retains uncorrected millivolts for both inputs and the acquisition time.

For a stable weak clock, optionally enable **Use two prior frames for weak clocks** on the **Display** page. This is off by default. If a single frame fails, ScopeDesk can estimate the correction from the preceding two arms on the same input and validate it on the current frame. All three arms must be consecutive, share the same settings and fit within one second. Two-segment mode uses the same segment position on each arm. This option is unavailable with CLK IN. When **Fit from two prior frames** appears, the corrected CSV column includes `interleave_prior2`. Waveforms stay separate and the trigger time stays unchanged.

### Rolling Live sine preview

Open **History → Sample view** and select 4,096 samples per input. For a known steady sine, choose one input under **Single-tone overlay**. The amber overlay appears only after verification on the second half of the window. Cursors, extrema, alignment and export still use the original samples. Leave the preview off for unknown or multitone inputs. A real component at Fs/2 − f can look like the interleave image of f.

### Live and full-rate interleave correction

The following instructions and limits apply to earlier A/B drivers starting at v293. In v424, use the acquisition group bar described above and switch trigger modes in the toolbar.

For the earlier driver, prepare the disconnected pair at 1 Vpp, DC, 1 MΩ and 20 MHz on all four inputs. In Devices, open Live, choose one module, select a rate and memory size, and start. Both channels share the rolling window. The default retains the most recent 128 MiB. Holding the display lets acquisition and eviction continue. Stop to select an interval or save a NumPy array. Only Save writes waveforms to disk. You can restart Live on either card. Switching back to other modes requires a fresh driver binding.

Starting with v298, choose A + B for four inputs. Reserve PXI_Trig0 for this chassis. The two cards share a start pulse. Sampling phase and probe delay require a separate measurement. Choose 4, 20, 80 or 200 MB/s per card. Version 300 also supports 250 and approximately 278 MB/s per card. For a single card it adds approximately 526 and 588 MB/s. Version 303 adds approximately 263 and 270 MB/s per card. RAM size applies to each card. Before capture, check total waveform memory, samples per input, the total nominal data rate and the duration of a full window. During capture the display shows measured throughput. The display uses only sample indices still present on both cards. Any input can align the display. Stop keeps matching intervals and Save puts both arrays in one package. A failure on either card ends the entire run.

From v295, switch between History and Sample view. Choose an input, slope and level to align the display while recording. A missing edge shows the latest samples. After stopping, click the history to select an interval, inspect 64 to 4,096 points per input, then use the slider or half-window controls to move. Save always exports the full retained interval. Open a `.pxlive` package from the File menu or drop it on the main window. Replay works with both cards disconnected.

Switch between **ADC** and **mV** above the graph while capturing, holding the display or reviewing a window. Each channel uses its own input calibration to display BNC millivolts. The colored dotted line marks the estimated zero if it is in view. In sample view the cursor also shows the original code. Each step of the display threshold is one ADC code. With two cards the input order stays the same even when B supplies the display edge. If either table is missing, only ADC codes are available. Opening a selection keeps the chosen unit. NPY always contains the original codes.

Starting with v296, Live adds 556 and 625 MB/s. The side panel shows the extra data waiting on the card before each DMA read and the peak for the run. Live warns at 64 MiB and requests a stop at 128 MiB. After a clean stop you can inspect or save the retained samples. Choose a lower rate if this happens often. Increasing the Mac memory window extends the history.

For supported multi-segment full-rate Buffer files, choose Align. Enter a steady reference frequency. Check the odd/even gain ratio, skew and held-out measurements before viewing the corrected trace or exporting floating-point samples. Dual-probe playback checks the unplugged and same-node captures from the same driver binding. The measured delay includes both analog paths and probes. Choose another cycle only with independent evidence of the delay. Playback preserves the original codes and leaves the hardware clocks unchanged. For a single module, you can select a separate reference recording to correct an arbitrary signal. Match the binding, input, range, offset, termination, coupling and filter.

For a single-segment hardware `.pxinput`, select a multi-segment `.pxinput` pilot from the same binding, input and front end. For a 50 to 166 MHz clock with a strong, stable third harmonic, enable Third harmonic to correct both frequencies. Turn it off if the harmonic is too weak. This preserves the DC and fundamental response. A broadband test requires measurements at additional frequencies.

For a strong, steady 50 to 100 MHz reference, enable **Third harmonic** and then **Fifth harmonic**. The app checks three tones, including their images on held-out segments. **Minimum applied** shows the smallest fraction of the proposed fifth-harmonic adjustment applied to any ADC lane. If verification fails, you can turn off the fifth harmonic manually. Each fit applies to the measured input and front end under the reference conditions.

Open an exported `.pxphase` from the File menu or drop it on the main window. Replay starts on the reference page of segment 1. Choose a segment and a page, or click the crosshair to return to the reference. Switching units preserves zoom and cursors. Older exports without scale data show ADC codes only. **Corrected export** uses the saved floating-point samples. The original acquisition and clock settings remain unverified. Open the raw recording to change correction parameters.

On a full-rate corrected page, select **Cycle mean** beside Measurements. The entered frequency sets the search band. The waveform supplies the measured frequency. The plot groups all complete cycles on this page. Hover to inspect the mean and spread in a phase bin. Each trace is centered on its own mean. The table and CSV retain the DC levels. The analysis stops if the phase varies too much, the signal is weak or the channels lack a common tone. Use the main time plot for single events.

Open the original dual-probe recording, run **Align** and select **Phase stability**. Choose a segment and point to a window or use the stepper. Each point shows the local B1 minus A0 delay relative to the segment average. The blue trace connects 16 windows. The dashed amber line shows the linear fit. Time starts at the first sample in that segment. Probe and input noise contribute to these readings. Use a common point to assess the relative stability of the two measurement paths.

### Dual-module clock sync

Choose Clock sync after preparing both modules on a fresh binding at 1 Vpp, DC and 1 MΩ. Select the same filter on all inputs. Version 294 uses 20 MHz. Version 295 supports 300 MHz and 20 MHz. For a reference near 100 MHz choose 300 MHz. Disconnect all external leads for the baseline. Use two 10× probes on A0 and B1 to measure the same reference point near 100 MHz. Leave A1 and B0 open. Keep the connections fixed while measuring the initial phase, the response to a test step on B and the four residuals after compensation. The plot shows the relative phase before digital alignment. The green band spans ±12 ps. A successful check allows three manual measurement groups. Each group is saved at full rate. Choose Align to inspect the corrected samples with integer and fractional delay compensation. Results include both probes and analog paths. A single tone cannot establish absolute delay.

Starting with v297, select **View aligned group** after group 4 passes verification. Groups 4 to 7 share the calibration from group 4. Open **Gain and phase** to compare the results. Gain and skew come from the reference. The image and relative phase readings use a 65,536-point FFT on the selected segment. The top row shows the worst result on independent reference segments. Changing the selected segment preserves the calibration.

Version 299 adds **Tip positions** for groups 5–7. The default measurement assumes no relationship between the two points. To check how the result changes when you swap the tips, choose **Two points**, then swap only the tips and choose **Tips reversed** in the next group. Keep the grounds, probes and channels fixed. Open **Gain and phase** on the second group to see the two readings, scatter and common component. Choose **Repeat reference** for a separate drift check at the original point. These checks leave the correction unchanged. Wiring is declared by the operator. Changes in the signal or probe loading also affect the result.

#### Check both modules with the built-in square wave

Version 304 adds **A PFI 1 · 1 kHz** in **Clock sync**. Both probes share a single output. The measurement uses rising and falling edges and includes the delay of the probes and analog paths. It cannot establish absolute timing or full-bandwidth performance.

1. On a fresh binding, disconnect all cables and prepare all four inputs at DC, 1 MΩ, 1 Vpp and 300 MHz. Select the reference before recording group 1. Only A drives the output during four short windows per group. Wait for the open-input check to pass and the output to turn off.
2. Connect two P6139B 10× probes to A CH 0 and B CH 1. Use a suitable SMB compensation adapter or a fixed test point. Connect both ground leads to the earthed shield of A PFI 1 before attaching both tips to its signal contact. Leave B PFI 1, A1, B0 and other ports open. Avoid direct coax and 50 Ω terminations. Leave the cables disconnected if you cannot confirm secure contact and grounding.
3. Keep the probes and compensation fixed. Capture groups 2, 3 and 4 separately. Group 2 measures the initial phase and applies a test step to B. Group 3 checks the response and applies the correction. Group 4 verifies it on a fresh capture. Stop and keep the diagnostic files if the edges are weak, clipped or unstable.
4. After verification, open **Gain and phase** to inspect the edges and even/odd timing per segment. The first two segments in group 4 supply the correction and the last two test it. Choose **Repeat A PFI 1** to check drift. Before changing to an external signal, confirm the output is off and remove the tips before disconnecting the ground leads. Recording with **DUT · PFI off** disables the square wave for the rest of the binding. Keep the earlier recordings for replay.

#### Corrected display units

Choose the unit beside **View corrected waveforms** or in the bar above the plot. The default shows fractional ADC codes. A single fixed-offset recording can show a table estimate at the BNC input. With two probes, choose **BNC · ΔmV from open** or **10× tips · ΔmV from open**. Each trace uses its own disconnected baseline as zero. The latter assumes both probes are 10×. Attenuation, frequency response and contact errors affect the result. Switching units keeps the time range and cursors and resets the vertical scale. CSV follows the display unit. The NPY files retain corrected ADC codes with the available conversion parameters in the manifest.

### Automatic discovery and device settings

With automatic connection enabled, ScopeDesk selects all supported modules on the first scan, initializes them and starts Live. Signal cables can stay connected. Defaults are 200 MB/s and 128 MiB per card at 1 Vpp, 20 MHz, DC, 1 MΩ. Stopping, rescanning or waking the Mac does not restart capture. Automatic setup verifies calibration tables and ADC trims and skips the unloaded bias sweep. Live uses each input’s stored gain and offset to display mV or V. Open **… → Calibration and temperature** to check the EEPROM table, ADC trims and last board temperature with its timestamp. The sensor is read before Live, never during DMA. Stop Live to refresh. A difference greater than 3 °C from the stored self-calibration temperature prompts a check. This does not certify absolute accuracy. In the Live **Trigger** sidebar, choose **Hardware trigger**. Rolling capture stops and its history stays in RAM. Select a card and CH 0, CH 1, TRIG or PFI input, then choose Continuous or Single. To verify all four inputs, stop Live and choose **Hardware → Full self-test**. Disconnect probes, signals, trigger and external clock cables on both cards before confirming. Keep the chassis connected. With no hardware attached, the four-channel simulator remains available. Connecting hardware leaves an explicit simulator selection, file, replay or existing trace in place. Choose **Devices** or **SD200** at the top left to open the layout. Choose **Back to trace** to resume analysis.

1. Select **PXIe-8379** to inspect the switch diagram. Port 4 is the controller, port 2 is A and port 3 is B. Each link speed and width applies to its own port. Click CH0, CH1 or TRIG to open connector settings. Expand **PCI inventory** for addresses. The PCI bus number can differ from the port number. A controller alone, a single module, a four-input model or an ambiguous route gets an inventory view with an explanation. Paired operations remain disabled.
2. Select **CH0** or **CH1** on a **PXIe-5160**. Click a span (Vpp) and bandwidth (MHz) in the A0, A1, B0 or B1 row. Each pair starts linked. Click **Linked** to set the inputs separately. Linking again gives CH1 the settings from CH0. **Copy A → B** copies both spans, bandwidths and their linkage to the B draft. The reverse direction works the same way. Saving only affects the selected card. The front-end check applies each card’s draft and fixes its settings for the session. TRIG supports a threshold preview only. Click a module name to return to its last analog input. ScopeDesk remembers each module separately until the hardware or driver binding changes.
3. **Connected** means both driver instances answered the signed host's read-only query. **Setup required** means FPGA and ADC preparation is pending. Disconnect all external cables before confirming a full self-test. Manual discovery, reconnection, port selection and draft editing never load firmware, change termination, arm a trigger or start DMA.
4. The driver session determines the available modes. Choose **Full rate** or **Stream** and set the parameters on the right. For a new single-card analog edge recording, select a connector, choose **Use as trigger source** and set the slope. A continuation keeps the existing settings. Expand **Calibration and front-end checks** for the tables, ADC adjustment and front-end reports.
5. Turning off **Auto-connect** releases the link and clears the cable confirmation while retaining the trace. **Connect once** checks the currently attached pair. Automatic discovery checks again after a hot plug or wake. When macOS reports that the current controller, a card or its driver service has gone away, ScopeDesk immediately disables acquisition on the old connection. Replacing the driver service, re-enumerating the bus or changing the chassis invalidates the old binding. Confirm the cable state again. After correcting an access or signature problem, choose **Rescan**.

**Estimate an input range**

Before the front-end check, select CH0 or CH1 on the 5160 and choose **Fit range…** below the input grid. Enter the expected minimum and maximum at the jack in mV, including any DC component. Use up to three decimal places. For a constant level, enter it twice. If the inputs are linked, you can include the other channel. Leaving its fields blank excludes it from the calculation. Applying a linked range still changes both drafts. For individual ranges, select **Separate** in the input grid first.

Draft and Preview have separate scales centered on 0 mV. The shading shows the headroom reserved at each end, initially 10% of each half of the range. For example, a signal from −160 to 430 mV fits inside ±450 mV on the 1 Vpp range. If the other input reaches −900 mV, the smallest linked range is 2 Vpp. Click a range to compare it or **Smallest fit** to return to the calculated value.

**Use** changes only the draft range for the selected input or linked pair. Bandwidth and saved presets stay unchanged. Reopen the sheet after reconnecting or changing cards. The calculation uses the nominal display span at 1 MΩ DC and zero offset. It cannot establish electrical limits. Keep external cables disconnected.

**Connection status and macOS extensions**

The diagram checks the common switch, both driver services and the host handshake separately. If both cards appear but the driver count is 0/2, compare each port's running version with the macOS registrations on the right. If the 8379 tunnel inventory includes other PCI functions, pair preparation and operations requiring an exclusive backplane check are unavailable.

If devices appear but cannot connect, the sidebar separates the host build number, the driver packages registered with macOS, and the driver interface actually serving each port. An earlier build can still be exiting while a new build shows as enabled. Check both ports and click **Rescan**. If approval is pending, review PXIeHost under Driver Extensions in System Settings. This query never requests installation, removal or replacement.

In the toolbar, **Module settings** jumps to the selected module and **Acquisition options** shows the controls for a connected digitizer. **Chassis** takes both panes back to the top. None of these shortcuts starts a recording.

**Estimate recording size before connecting**

With one 8379 and two dual-input 5160s in the chassis layout, select an input while its front end can still be edited. Open a segmented recording or stream estimate below it. Check the sample count, duration and storage estimate, then click **Keep plan**. **View plan** returns to the summary below the chassis. Each window holds one plan. Use **Replace plan** to keep another estimate.

When the same chassis is ready, click **Apply to settings**. A single-card plan opens the original card. A dual-card segmented plan opens the reference settings with A as the source and B as the receiver. A stream plan sets only the duration. Dual streams start independently by default. If B must wait for A, the plan stays on B.

Applying a plan clears the cable check, pending input paths, shared start and repeat settings. Review the input, slope and level again. The plan cannot store a trigger level, change termination or start an acquisition. Make a new plan after replacing hardware, disconnecting manually or closing the window.

**Front-panel SMB jacks**

When the 8379 and two dual-input 5160s share one switch, open **Signal paths** in the chassis layout. **Local edge** lets you compare A0, A1, B0 and B1. With **Shared reference**, select an input on A. B receives a reference for each segment. **Shared start** uses one pulse to start the two continuous streams. Sample phase is unverified in both cases. A uses PXI_Trig0 for either the start pulse or segment references. Choose one use per capture.

Changing the diagram only changes the preview. To switch sources, click **Use A1 as trigger source** or the equivalent for your input, then review the slope and threshold. This resets pending input paths and clears the cable acknowledgement. If the service is unavailable or the session has not reached that operation, open the corresponding input to inspect its settings. Viewing, navigating and restoring a draft never arm a capture.

Under **Internal timer**, compare FrequencyOut and TestTone. An archive label identifies a previous driver session. A current receipt must match the card, device identity and receiver. The probe and clock pages link to the selected card’s jack information without enabling an output. Reopen the diagram after a card or driver instance changes.

On a four-channel PXIe-5160, select CH0 through CH3. Compare the selected input, the CH0 and CH2 pair, and all four inputs in **Four-channel rate preview**. The bars show the specified maximum rate on each active input. This model supports inventory and preview only. Acquisition requires two matching two-channel modules.

On the two-channel model, select CLK IN or CLK OUT to preview the clock paths. CLK IN can receive a reference or a sample clock. The backplane reference and CLK OUT share a control bit. The preview marks conflicts in amber. Close the panel to clear the preview. These controls leave the physical output and sample rate unchanged.

Click CLK IN, CLK OUT, PFI 0 or PFI 1 on a PXIe-5160 to see its functions. Two- and four-channel units have all four jacks. This panel shows [NI specifications](https://www.ni.com/docs/en-US/bundle/pxie-5160-specs/page/specs.html) and leaves the clock, termination and trigger source alone. The diagram on PFI 1 depicts a nominal 1 kHz probe compensation signal with 50% duty cycle. The nominal output impedance is 50 Ω. Do not connect it directly to a 50 Ω input. PFI 1 defaults to off. Opening the panel or reviewing data leaves it off.

**Timed loopback** (signed host, v291 and later)

1. Disconnect all external cables before preparing both cards. Set all four inputs to 10 Vpp, DC, 1 MΩ and 20 MHz. First record a control with the outputs open.
2. Under Devices, select PFI 1 on A. Check the wiring and high impedance, tick the box and click **Output 64 ms and capture**. When A finishes, repeat on B. Each card records one second in RAM and turns off its output after about 64 ms. Keep A's recording in memory until B finishes.
3. When both cards have stopped without errors, use one SMB–BNC coaxial cable to connect PFI 1 to CH 0 or CH 1 on the same card. Remove external terminators and all other sources. Repeat only the dedicated loopback procedure in step 2. Remove the cable before preparing again, changing input settings or making any ordinary capture.
4. Select **Check open stream**. A match requires stable cycles during output and quiet baselines on both sides. Confirm physical wiring separately. The frequency uses the nominal timebase. Neither frequency nor estimated voltage establishes calibration.

**P6139B 10× passive probe** (signed host, v292 and later)

1. With all cables disconnected, prepare all four inputs at 1 Vpp, DC, 1 MΩ, zero offset and 20 MHz. Alternatively set all four to 300 MHz. Select **P6139B 10×** and run the open controls on A and B as above. **Never connect the output directly by coax in this mode.**
2. With both outputs off and no errors, plug the probe BNC into CH 0 or CH 1 on the same card. Use a suitable adapter or fixed test point. Connect ground to the PFI 1 shield first, then the tip to the signal. Keep needles out of the SMB jack. Leave all other cables disconnected. Check the probe setting and high impedance, then repeat the timed captures in order. Remove the tip first, followed by ground and BNC.
3. Replay opens on the output interval. Select an ADC column for a 5 ms waveform, input plateau separation and the estimated 10× tip voltage. Early deviations compare the means 4–24 µs and 400–450 µs after each edge, divided by the late plateau separation. Without verified front-end data the graph uses raw codes. Probe selection is manual. For v291 recordings the display starts at 1× and lets you select 10×. This leaves the file and hardware unchanged.

For a two-channel module in this chassis, select PFI 1 and choose **Check open stream** to analyze a recording directly in RAM. Use **Choose recording** for a saved `.pxstream` or a paired `AB.pxduo`. Selecting B analyzes the B member of the pair even if you were viewing A. **Stop analysis** stops the scan. Closing the panel preserves the original trace and settings.

The table reports complete cycles, nominal frequency and duty for each ADC column. Hover for reasons a column did not match, or copy all the results as CSV. A match alone cannot identify the source, confirm wiring or calibrate the timebase.

**Opening the built-in app**

When the standalone app connects to a signed host that includes ScopeDesk, click **Open built-in ScopeDesk** in the sidebar for guided preparation and live DMA previews. The app checks the host and both driver bindings again before opening or focusing PXIeHost. The two apps keep their own capture drafts. To reuse the spans, save an input preset and recall it in the built-in app. Review the cable state there before starting.

**Preparing all four inputs from a cold start**

In the built-in app, start with both cards connected and awaiting initialization. Keep all external cables disconnected. Set the four spans and bandwidths, open **Prepare both cards and all four inputs**, review your settings, confirm disconnection and click **Run seven preparation steps**. The first step initializes both cards and checks DMA. After another handshake, the app reads both calibration tables, applies ADC trims and checks the analog front ends, A then B at each stage. To initialize separately, use **Prepare both digitizers** first and then **Run six preparation steps**.

**Stop after this step** lets the current operation finish and clean up. Check the connection and completed steps after a fault, sleep or a driver change. Failed operations never retry automatically. Review the four inputs and start a capture explicitly when ready.

**Reconnecting to prepared cards**

On the device page, ScopeDesk automatically checks the calibration tables already cached in driver memory for this session. **Cached calibration verified** means the preview is available. Choose **Load detailed check reports** for the ADC adjustment and front-end reports. If validation fails, check the connection and use **Load calibration for the trigger level** to retry manually. Changing inputs and rescanning leave the same tables in place. Cold cards still require manual preparation.

**Inspect individual calibration settings**

Select CH0 or CH1 on a two-input 5160. Choose **A · Calibration map** or **B · Calibration map** in the chassis layout. Each input offers 102 settings per edge direction. Rows group termination, coupling and bandwidth. Columns show input ranges. Switch between the ADC step and the offset, trigger or rearm DAC codes. Select a cell to see the estimates at zero offset and zero trigger level. A dash marks an unsupported range. Select an exclamation mark to review a warning below the grid.

**Verified driver cache** uses the table from this connection. Choose **Open saved table…** to inspect `A-calibration.json`, `B-calibration.json` or `*-calibration-cache.json` with the matching card label. During replay, **Calibration stored with this recording** lists the cards with validated tables. The amber **Saved table** badge marks a historical preview. The label cannot identify the physical card. Previewing a file leaves the driver cache, acquisition draft and hardware unchanged. Passing the numerical checks does not establish voltage accuracy. That requires an external reference.

**Continuing on B after an A stream**

For streams recorded one card at a time, ScopeDesk keeps the A session folder for the next B recording. If only B can continue when the app reopens, automatic discovery selects B. Wide windows and circular recordings keep the duration from A. Continue clock checks in the signed PXIeHost app. The standalone viewer shows the next card and round.

If you released A from RAM and no saved session is selected, ScopeDesk checks A receipts in the 256 most recently modified session folders in the local SD200 library. Click **Use this session** for a single match. If there are copies or the recording is older, click **Choose A folder…** and select the original folder in the library. Keep the stop report if A timed out. Choosing a folder does not start a recording. Check the cables again before requesting B. The driver verifies the complete A files before starting B. Earlier driver sessions remain available for playback only.

**Analog inputs for this capture**

After both PXIe-5160 cards pass their front-end checks and ScopeDesk verifies both calibration tables, choose a capture with adjustable inputs. The grid lists the applicable channels in A0, A1, B0, B1 order. Click a channel label to locate it in the chassis. The left column shows the verified span and requested bandwidth. Use front-end setup to choose a different span.

Keep all external cables disconnected and confirm in the sidebar. Choose DC or AC, 1 MΩ or 50 Ω, then click one of the nine offset marks. The center is zero and each step is 1/32 of the span. At 5 Vpp, return to zero before selecting 50 Ω. Larger spans require 1 MΩ. The estimated center and offset DAC code come from this card’s calibration table. These values do not measure the input voltage.

The grid and sidebar share a single draft. Click **Reset input paths** to restore DC, 1 MΩ and zero offset for the rows shown. Settings apply when you start the corresponding capture. Review the paths again after changing methods, clearing cable confirmation or waking the Mac. Double windows, clock checks and repeats that retain the previous settings use fixed paths.

**Graphical trigger level**

Before checking the front end, select A0, A1, B0 or B1 in the input grid and expand **Preview edge level**. This preview uses 1 MΩ DC, zero offset and automatic hysteresis. Type the millivolts or drag the line and choose an edge. Changing the span of the same input keeps the typed value. A request between steps stays unchanged until you accept the suggested step. The centered request must fit within ±1/4 of the span.

The list of spans checks only whether the request falls on a step of 1/2000 of the span. For example, a 1 Vpp span has 0.5 mV steps. With a calibration table from this connection, the preview also shows the estimated trigger and rearm voltages and DAC codes. Previewing is local. The chosen level is excluded from presets and capture requests.

After the front-end check, select an input for an independent hardware edge and choose the slope. Drag vertically on the scale. The dot shows your request, the solid line the estimated trigger voltage and the dashed line the estimated rearm voltage. The horizontal dimension has no time scale. Shading marks the span and offset limits. Hysteresis may further restrict valid levels.

The setpoint arrows move in steps of 1/2000 of the span. Adjacent steps may share a comparator code. Use the arrows beside **Trigger DAC** to move to the nearest different code in the desired voltage direction. The search stops at a boundary or invalid request. For direct entry, expand **Hardware edge records** and select **Enter trigger level in mV**. Returning to the graph restores the previous graphical setpoint. Check coupling, termination, offset and record settings before arming manually. Changing methods or clearing the cable confirmation resets the independent input path draft to DC, 1 MΩ and zero offset.

**Configuring full-rate records**

Select the input edge and trigger channel, or a shared reference from A to B. Pick the number of edges required in one arm. A single card offers 1, 2, 4, 8 or 16 records. The shared reference starts at 2. Click a pre-trigger setting or drag the reference marker to the default, 25%, 50% or 75% position. The diagram and inspector share a draft. Changing modes or clearing the cable confirmation resets holdoff, extended waiting and rearm options.

Each block represents one record of 2,639,936 ADC groups, nominally 2.112 ms. Time between records is excluded. Waveform DMA starts after the full set arrives. The shared reference view includes both cards in its page and space totals. Sample phase remains unverified. Editing a diagram leaves the trigger disarmed. The offline calculator has separate settings.

**Full-bandwidth Buffer readout**

Choose 1 Vpp with full bandwidth, DC coupling and zero offset. The impedance of each input determines the requested analog path. The 50 Ω setting has a typical bandwidth of 500 MHz. At 1 Vpp, the 1 MΩ setting uses the 300 MHz path. A probe can limit bandwidth further. Keep all external leads disconnected during these internal checks.

Under Devices, expand **Compare input and probe bandwidth** to compare terminations before preparing the cards. In Buffer modes with adjustable termination, a checkmark shows the selected path after preparation. Optionally enter each probe’s rated bandwidth in MHz with up to three decimal places. A yellow mark indicates a lower probe rating. This comparison does not predict the combined response or change hardware settings or waveform scaling. Update or clear the ratings when changing probes. Rebinding the devices clears them automatically.

Local references allow two, four, eight or sixteen records. Starting with v288, a two-record capture at these settings takes eight reads. Each record gets a separate reference check followed by three waveform reads. Allow about 41 MiB for the file. You can still review older recordings. Buffer finishes the records on the card and then transfers the full set. Each record retains 2,639,936 ADC groups. A local reference does not establish the edge trigger level, the timebase or the analog response.

**Compare sine amplitudes in playback**

Open a local reference, fixed input edge or passive input recording with at least two segments. Use the waveform button above the plot. Pick the reference and comparison segments from that recording, then choose **Measure tones**. This check reads the recording without sending any commands to the instrument.

Each input shows sine frequency, ADC peak, estimated peak-to-peak voltage, maximum fit residual and amplitude change. The change in dB is 20 times the base-10 logarithm of the peak ratio. The panel identifies the affected page if the signal clips, is too weak, fits a sine poorly or varies in frequency or amplitude.

To check frequency response, the source amplitudes at the input must match. The result includes cable and probe effects. Frequency assumes 2.5 GS/s per input. The channel mapping and sample order still need verification. A single frequency point cannot establish the instrument bandwidth.

**Capturing to Mac memory**

Stream keeps its original samples in Mac memory by default. You can inspect the recording as soon as the driver has stopped and ScopeDesk has checked the final data. Press ⇧⌘M for **In-memory recordings**. Choose **Save to disk** for the local library or use the folder button to choose another location. Saving checks the copy before publishing it and leaves the original in memory. For analysis alone, export NPY directly from RAM. **Release** or quitting the app discards unsaved samples.

Expand **acquisition timing** for each card to compare the intervals between the first and last DMA completions and Mac arrivals. Check the 95th percentile of the read duration, the peak lead of the board write cursor and the maximum number of pending slots. A single completed block gives no interval rate. Starting with v290 you can also check how long the driver spent setting up and restoring the inputs. The average for the entire driver cycle divides the useful sample bytes by the elapsed time including both steps. Playback, saving and export are excluded. For double and larger windows, compare the nominal time per read with the mean time from reading the cursor through DMA completion. The budget accounts for extra reads at rollovers. The remaining time also has to cover checks and waiting. After a successful save the library shows the waveform write and sync time, the readback check and the total time separately. The write rate includes file headers and repeated bytes.

With a supported driver, a single card can use the 1 or 4 second high-rate options at 80, 100, 125 or 200 MB/s nominal. Use 1 Vpp, 20 MHz, DC coupling, high impedance and zero offset on both inputs. Complete A then B at the same rate and duration. A pair of completed runs allows another measurement. Once you start a 4 second run, later runs on the same binding can use the 4 second rates or, from v289, the 1 second option with 8 MiB buffers. The throughput display counts received data. Stop can finish the current overlap check before returning.

Extension v285 adds experimental 4 second rates with 2 MiB DMA buffers. The 250, 333.33, 400 and 500 MB/s labels give the nominal rate for both inputs combined. At 500 MB/s allow about 2.12 GB of RAM per card. The standalone viewer reserves space for another copy during handoff. Check sustained throughput at a lower rate first. Selecting a faster rate keeps the recording in memory. The input filter stays at 20 MHz. Use full-rate segmented capture for wideband signals.

With extension v286, both cards on this Mac completed four-second RAM captures in sequence at 250, 333.33 and 400 MB/s. Both passed three consecutive rounds at 400 MB/s. Start with 400 MB/s in the 2 MiB row to check your receive rate. Setup and final verification add time outside the receive interval.

Starting with v287, the **4 s · 8 MiB DMA** row offers 200, 400 or 500 MB/s. For 500 MB/s choose 8 MiB. Each card needs 276 reads. The 2 MiB setting may miss the deadline at this rate. In the v287 bench test the cards ran in sequence, three times each, with measured receive rates of 499.61–500.38 MB/s. This is the combined raw data rate for both inputs. The front end still uses a 20 MHz filter. Each card delivers about 2.01 GB of samples and requires about 2.38 GB of RAM in the integrated app. The standalone viewer reserves a second copy. Check the measured rate in the RAM library. To keep a file, stop acquisition, press ⇧⌘M and choose **Save to Disk**. Recordings made with the 8 MiB buffer use SD200R06 and require a compatible version of ScopeDesk.

With extension v289, choose **1 s · 8 MiB DMA** for a short high-rate capture. The 666.67 MB/s label gives the nominal data rate across both inputs. Samples accumulate on the board and the Mac may still be receiving data when sampling ends. Each card delivers 668.47 MB of samples and needs about 923 MB of RAM in the integrated app. Check the receive rate and cursor lead in the RAM library to see whether transfers kept pace. For a longer check, start with 500 MB/s at 4 seconds with 8 MiB buffers. Both settings keep data in memory by default.

**Choosing a stream duration**

Choose **Stream** on the device page. Pick a duration in seconds next to the FPGA divider. A longer bar indicates a higher nominal data rate. Durations on the same row keep the same divider. An ADC group consists of four signed words. Input mapping requires separate verification. In dual-card mode, the group rate is per card. The data rate and required RAM cover both cards. Select the shared start again after changing the dual duration. The estimate includes allocation rounding, frame metadata and 4 MiB of headroom per card. Click **Available RAM** to refresh the estimate. The host checks again before arming.

When continuing on B, **Required RAM** includes the cost of loading A. The integrated app shares a recording already in memory. The standalone app budgets an additional copy for the signed host. If you choose a saved A session, the estimate also includes reading A into memory, based on the number of frames A actually completed. The original folder stays unchanged. B always starts in RAM.

For example, both 20 and 900 seconds on two cards use ÷6250 and a nominal total of 3.2 MB/s. At 900 seconds, the integrated app reserves 3,178 MB for the two cards. The standalone app allows for a temporary second copy during transfer and needs a 6,355 MB budget. Check the verified recording for actual duration and throughput. If the driver is unavailable, expand **Estimate stream rate and memory** below the two-input 5160 offline preset. This calculator leaves the live acquisition settings untouched.

Open **Find a duration** and enter a whole number from 1 to 900 seconds. **Highest rate** favors the highest nominal payload rate among the presets that meet the minimum duration and fit in memory. **Least RAM** minimizes the memory requirement. Ties favor shorter durations. In dual-card mode, **Shared starts only** filters durations without enabling the bus. For example, a 125-second minimum with this filter suggests 150 seconds if it fits.

**Use duration** checks available RAM again. If the suggestion changes, review the new value and click again. You can inspect estimates even when available RAM is unknown. Changing duration resets path edits and restores independent starts for two cards. Resuming on B limits the list to permitted durations. Offline, **Preview duration** changes the estimate only. These controls never start a recording.

**Dual-card start path**

Choose a duration under **Dual-card stream**. The diagram and sidebar share the same draft. Click an available route or hover over a disabled one to review the constraint. To acquire, confirm the cables are disconnected and run the action in the sidebar.

| Mode | Requirements | How the pair starts |
| --- | --- | --- |
| Independent starts | Any dual-card duration | A and B have separate time origins |
| One pulse from A | 20, 150 or 900 s | Both cards wait before A sends a pulse on PXI_Trig0 |
| Analog edge on A | Same durations, verified front ends and both calibration tables | A detects the edge and B listens on PXI_Trig0 |
| Internal step on A | 20 s and compatible internal test settings | A generates a bias step with the inputs disconnected and B receives the event |

Check that PXI_Trig0 is free before using a shared start. Sample phase remains unverified. Use **Show trigger settings** to jump to the comparator or internal step controls. Recheck input termination and offsets after changing routes. Offline previews remain separate from the active driver session.

**During capture**

The settings panel identifies the module eligible for the next step. **View card A** or **View card B** changes the selection without running a command. During joint front-end preparation the embedded application shows each table, ADC trim and front-end check. Supported single-card full-rate operations show DMA page progress and the latest complete record. Zoom in to see 2,048 groups around the reference or a 20 ns view with 51 points per input pair taken directly from the checked ADC codes. Previews are provisional until the final checks pass. Streaming shows complete windows, with a matched window number on the two cards. Check the start or reference trigger mode. Sharing an event does not establish sample phase.

When stopping a stream, wait for the current window. Operation time includes waiting and transfer. Previews are provisional until shutdown and verification of the recording and receipt. With a compatible signed host, the standalone app previews streams at about eight updates per second. A busy display can skip updates. Each preview uses the latest complete window, and the in-memory recording retains every verified frame. With an older host, the standalone app displays the recording after capture.

The expanded preview divides 3,840 groups per column into 960 intervals and shows the minimum and maximum of each set of four. Paired inputs combine the two corresponding columns over the same intervals. The compact preview uses 128 intervals. Measurements still use the full window.

You can cancel a continuation while the standalone app sends the previous recording to the host. With a host that forwards frames during capture, **Received in ScopeDesk RAM** shows the incoming payload. The embedded app shows **Captured in host RAM**. These totals count complete windows and exclude headers and overlap. Dual-card totals count both cards through their latest matched window. The figures are provisional.

If a transfer is still in progress after capture, **Receiving the recording in RAM** tracks the total number of bytes, including frames received earlier, overlap, headers and the receipt. Keep the window open until verification finishes. Receiving the recording does not save a waveform file.

**Recording replay**

While opening a large recording, the progress bar counts stored DMA pages or stream frames per card. Level conversion counts segments separately. The count restarts for each card and pass. This is a file check. Choose **Cancel opening** to stop at the next checkpoint and keep your earlier trace, page, zoom and cursors.

After both cards finish a stream, press ⇧⌘M for playback. If you saved a pair in the local library, return to **Devices** and select an analog input. In **Saved dual-card stream**, drag the time slider and choose **Open card A** or **Open card B**. Nominal times start at each card’s own sample origin. The last page ends at the last retained sample interval, even if you stopped early. Long recordings also have single-page controls.

The device page checks the index, stream headers and receipts in the latest 256 session folders for a match with both connected cards. Opening a recording verifies both waveforms in full. If the driver binding changes or you move the recording, use **Open acquisition recording** to select `AB.pxduo`. Keep the two `.pxstream` files and the JSON files in that folder.

After opening an SD200 file, use the left and right toolbar arrows or ⌘[ and ⌘] to move between records at full rate or pages in a stream. Changing records keeps an open internal step view. In a paired stream (`AB.pxduo`), switching cards retains the page and, for matching layouts, the zoom and cursors. Equal sample indices alone do not establish phase alignment. After visiting **Device settings**, choose **Back to trace** to restore the recording, card, cursors and visible range. Navigation reads the file only. To read a driver cache, open the device page and select an available buffer.

Use the controls above the time trace to change cards, segments and pages. “A · Segment 1” contains both inputs from the first segment on card A. The target icon beside the page controls returns to the reference page. For streams, the jump-back button returns to the first page. Quick views clear averaging and fine timing. The inspector lets you reapply these settings.

On a full-rate recording, click **20 ns** to jump from any page to the current segment’s reference and view the input pairs. Use the arrow to select 4, 10, 20, 40, 100 or 500 ns. Click the minus magnifier to restore the full page. At a nominal spacing of 400 ps, a 20 ns window includes 51 points counting both endpoints. The selected duration carries over when you change segments or switch between input pairs and estimated mV. Near a page boundary the window shifts to fit that page. The orange dashed line marks the first candidate sample of the reference group. A fine trigger estimate has its own marker. Sample order and timing still need external verification.

| View | Reading and limits |
| --- | --- |
| Raw ADC | Original codes by column and group index |
| Input pairs | Full-rate previews use L0/L1 and L2/L3. Supported streams use L0/L2 and L1/L3. Timing is nominal and sample order within the group is unverified |
| Estimated mV | Applies the saved conversion for each column to the paired view. Requires a matching table in the recording. External voltage is unverified |

The SD200 time view flags fewer than three complete cycles or RMS period variation above 20% of the mean. The frequency column displays the reason and the duty cycle is hidden. Hover over the message for crossing statistics. This display rule helps identify noise, modulation and short selections. It leaves samples and exports unchanged.

In **Presets on this Mac**, choose **Save both cards** to retain range, bandwidth and channel linking for all four inputs. Each two-channel 5160 can also be saved separately. The standalone app and the signed host share one preset per port.

After reconnecting, review the stored values for A and B. **Recall both cards** fills the drafts. Both presets must be valid and both cards must still be editable. If another window has updated a preset, the stored values refresh first and the drafts stay untouched. **Recall A** or **Recall B** loads just one card. Run the front-end check to apply the settings. Forgetting a preset leaves the card and current draft unchanged. Presets exclude calibration tables, termination, offsets, triggers and confirmations.

**PXIe-5160 specifications** lists [NI model ratings](https://www.ni.com/docs/en-US/bundle/pxie-5160-specs/page/specs.html). The device panel shows operations available in the current session. Onboard capacity is displayed only from verified inventory. Raw ADC codes and estimated millivolts remain distinct from calibrated measurements.

**Cancel opening** to stop at the next checkpoint and keep your earlier trace, page, zoom and cursors.

**No-start reports**

Choose **Open** in the app. For a single card that waited for an analog start without detecting an edge, select `A-no-start.json` or `B-no-start.json`. Keep that card’s front-end file alongside it. For a shared start, select `AB-no-start.json` and keep both individual reports and both front-end files in the same folder. Opening one half of a pair will fail. This view requires a stream stop report with comparator settings and a calibration table.

The report shows the requested level, estimated trigger and rearm levels, and DAC codes. **Recording replay** indicates a file you opened. **Acquisition result** indicates a run that just finished. Choose **Device settings** to configure the instrument or **Return to the previous trace** to resume analysis. If you have no earlier recording you can return to the simulator. Check your cables again before acquiring.

### Acquisition recording playback and input drafts

Choose **Open acquisition recording…** in **File** or **Import** (⇧⌘O). Stop any active acquisition first. Select a file or a folder of saved records. The view switches after validation. Canceling the dialog or choosing an invalid recording leaves the current trace in place. For group recordings retained in this session, use **Import → View recordings…**.

- Open a `.pxlive` window, a continuous `.scope` recording or a `.pxgroup` package. For a hardware trigger run, select the folder containing `records.json`.
- For a dual-card stream, select `AB.pxduo` and keep the data and receipts from both cards alongside it. For an exported four-run series, unzip the package and open the top-level `AB-series.json`. Keep `Run-1` through `Run-4` together. Switch runs and cards above the waveform.
- For segmented captures, select a `.pxjoint` file or consecutive groups from the same session. Choose AB1, AB2 or another segment after opening. Switching groups keeps the selected segment.

To reuse settings, first open a dual-card recording with front-end information. Go to **Devices** and select an analog input on a two-channel 5160. When both front ends are editable, choose **Copy to input drafts**. This copies just the ranges and filter settings. Matching inputs are linked. Calibration, offsets, termination, trigger commands and confirmations stay out of the drafts. Check all four inputs and the actual cabling before setup.

### Independent dual-card runs

Keep all external cables disconnected. Use 1 Vpp, 20 MHz, DC, 1 MΩ and centered offsets on all four inputs. Select **Dual-card stream**, 20 seconds, divisor 6250 and independent starts. From v279 onward, one binding allows up to four manual runs of about 63 MiB each. The next run requires two positive release decisions and a single complete recording from the previous run. Stopping early, requesting a stop on the last page or completing run four ends the series. Recordings remain available for playback. The cards never rearm automatically. Runs have gaps, and host timing cannot establish sample phase alignment.

### Preparation and capture

Preparation and capture use only the local `/Applications/PXIeHost.app`. ScopeDesk checks the host's signature and team, extension version, registry IDs, PCI command state and prior steps. The host and extension run their own checks. No network or other host is needed. ScopeDesk never installs an extension, resets the cards or retries a failed command.

The integrated edition opens ScopeDesk inside signed PXIeHost. Look for “Direct DriverKit connection” in the panel. Status, single frames, preparation, calibration, capture, cached reads and DMA transfers use the host’s driver client in the same process. Preparation still starts a separate program for the negative access test. Standalone ScopeDesk runs fixed commands in the local host. Both editions run one acquisition at a time and keep complete windows on a normal stop. Copy MCP settings from the standalone app.

1. Disconnect all BNC, probe, trigger and external clock cables from both cards. Select the disconnected toggle in Hardware. If the pair is cold, choose Prepare both digitizers. Keep all cables disconnected throughout the experiments. Read-only cache monitoring cannot start these actions.
2. Full-rate acquisition uses two records per card. With shared triggering, B waits before A sends the reference events on the backplane. Independent triggering runs separately on each card. Short windows retain 2048 groups at each event. Switch between A1, A2, B1 and B2. After a shared trigger, read each full record in order. Each combines 688 windows into 2,639,936 groups. The reference page opens first. Reading a stored record does not rearm the digitizers.
3. Record streams on A then B in each round. The duration picker shows the FPGA divisor. Each card records continuously during its own separate time span. Stop after this window requests a clean early stop. The app verifies window sequence, overlap and digests before showing the first page. The current device state determines which actions are available.
4. Files are under `~/Library/Application Support/ScopeDesk/SD200/`. Use Show session in Finder to locate them. After relaunching, open the same binding’s short manifest or A file to continue a full-record transfer or a B recording. Keep the folder structure intact. After a failure, inspect both cards and retain the incomplete files.
5. Select File → Open acquisition recording… or press ⇧⌘O for offline playback of a manifest, full record or stream. ScopeDesk checks boundaries, word alignment and digests and rechecks data on page changes. L0 through L3 identify word positions. The vertical axis shows raw codes from −512 through 511 and the horizontal axis uses group indices. Software triggers, display gain, export and analysis operate on the current page. The default view uses indices and does not report hertz or seconds.

### Internal reference receivers

Disconnect all external cables on both cards. After reading both calibration tables, choose **Test FrequencyOut receiver** or **Test TestTone receiver**. Run A first. Once A has stopped and passed the checks, run B manually. B offers only the receiver selected on A. Each card allows one trial per driver binding. The other route and analog capture require a fresh binding.

The result shows the internal receiver, event count and active interval. Two events give a hardware tick difference. With zero or one event the wait expires without timestamp DMA. This test produces no waveform file and leaves the PFI and backplane outputs off. The receiver name does not establish the signal source, frequency or duty cycle. In the v235 TestTone check both cards timed out with zero events.

### Shared start check

Disconnect all external cables. Keep other devices off PXI_Trig0. Prepare both cards and read both calibration tables. In the disconnected tests, under **Timer and start checks**, choose **Check one shared start · A → B**. Run this check before ADC adjustments, front-end settings or any other test. Each binding permits one attempt.

Once both cards are waiting, A sends one start. ScopeDesk displays each board’s write cursor. It saves the result as `AB-start.json` and can read it again from the same binding. This check uses no waveform or timestamp DMA. From v233, the report distinguishes receiver status before and after controller setup. An unexpected value stops the check before routing the start. Cursor progress shows that recording began. It cannot establish sample skew between cards. If either endpoint fails, stop the test.

Reopen Devices during the same binding. ScopeDesk verifies the saved receipt and shows **Dual-card start check** below the chassis. Three open circles on each row mark reads at zero. Three squares mark advancing cursor values. The vertical line shows when the host issued the start pulse on A. Expand the timing summary for all six read times and the final cursor at stop. Reconnecting never sends another pulse.

For a dual stream started by one shared pulse, expand **Shared start timing** under **Saved dual-card stream**. Times are relative to the host starting to arm A. The diagram uses the two start receipts. Opening a waveform also verifies both data files.

### Analog settings and internal tests

After preparation, read calibration data from A and then B. The desktop checks six regions, keeps two numeric blocks per card and binds them to the card ID. Preview analog settings from cache to choose A0 through B1, termination, coupling, full input span, filter, offset, direction and level. Estimates include the step size and the voltages at codes −512 and +511 for a unity probe. The preview leaves hardware and waveform units unchanged. For AC at 1 MΩ, the NI runtime uses the corresponding DC calibration values. The physical AC response remains unverified. Compensation shows the resolved range key. Expand ADC calibration words to inspect the offset, gain and phase codes for both converters assigned to that input. These are table values only. The desktop does not apply them or use ADC numbers to reorder the DMA columns.

Version 92 adds the optional “Apply and read back four ADC trims” action. Leave all external cables disconnected. After reading both tables, apply A and then B, once each per binding. This selects the analog front-end and edge tests for the rest of the binding. The driver checks each converter’s current offset, gain and phase against that card’s table. Expand “before → active” to inspect the values. Stop the session on a failed readback. Short and full-rate edge files can include this evidence. The waveform remains in ADC codes. All 24 readbacks matched the two boards’ tables in version 98.

Version 93 uses each input’s compensation code in the disconnected front-end and edge tests. Both inputs stay at 1 MΩ, DC, 1 Vpp. Expand “Input compensation” to inspect the two requested codes. At the end the driver sends the startup compensation values again. Any applied ADC trims remain in effect. The compensation DAC still needs independent readback or an external frequency response test.

Version 94 adds independent full-rate hardware trigger controls for each card. After both front-end checks, load the cached calibration tables. Choose input 0 or 1, rising or falling, and −40 to +40 mV in 5 mV steps. The panel shows both DAC codes from that card’s table. Capture A first, keep the session open, then reload cached tables if prompted and set up B. Playback uses the recorded input, polarity and level to select the matching delay entry. Keep all cables disconnected. The test uses internal steps, 1 MΩ, DC coupling and a 1 V span. Range preview settings have no effect on this capture.

In version 100, use Front-end range for both inputs before verifying each card. Leave all external cables disconnected. Select 1 Vpp or 10 Vpp for A, run the test, then repeat for B. The two inputs on a card use the same range at 1 MΩ, DC and 20 MHz. Internal steps use ±1/8 of that span. Each test compares seven frames and restores the startup settings. Edge capture applies the verified setting again and replay checks it against the stored table. The general preview is independent. Changing the test range requires a fresh binding. A 10 Vpp selection does not establish an external input rating.

For a two-segment `.pxedge` or `.pxfast` file, expand Internal step to see the stored scale in mV per code, the predicted change, residual in codes, and both comparator levels and DAC codes. The panel averages the two responding columns. The offset changes during capture, so only the internal step difference can be estimated. Waveforms retain ADC codes. External voltage, probe ratio and connector assignments remain unverified. The `step-audit` command reports each column separately without opening the device.

In the signed host, version 103 adds “Prepare both analog front ends” after the pair is ready. Keep all cables disconnected. Select 1, 2, 5 or 10 Vpp per card. “Run six preparation steps” reads both tables, checks the available thresholds, applies and verifies ADC trims, then checks seven front-end frames per card. Within each stage A runs before B. The first failure stops the sequence. Choose and arm a hardware edge manually after both cards pass. ADC adjustment reserves this binding for analog tests. Start a fresh binding to use shared triggers or continuous recording.

Switch full-rate recordings by round, card and trigger setting. The current record number and page stay selected. A and B trigger independently. Matching page numbers do not imply synchronization. Use “Open acquisition recording…” to select the two `.pxfast` files for A and B together. Files from different sessions or nonconsecutive rounds cannot be grouped. Browsing an old file after acquiring A keeps the pending destination for B while both cards remain in the expected state.

Version 101 allows up to four manual full-rate rounds per driver binding. Each card records two segments per round. Check the round number and next card in the panel. Select a trigger and acquire A. Keep that session open while you set and acquire B. Both cards must complete successfully before another round. Each new round has a new folder. You can change the trigger input, edge and level. Each card keeps the range selected in its front-end check. Keep all cables disconnected. Each card uses a separate internal step, so the traces cannot establish inter-card phase.

If you skipped ADC trim, regular DMA is also available after front-end verification. For the default edge test, select rising edges on A0 followed by falling edges on B1. The edge test checks the completed record count after a change on the unselected input and after a reverse transition. The short-window and count-only tests end acquisition for this binding. There is no external voltage measurement. After a failure, check card status and preserve the first report. The desktop saves each test and its table under a new private session directory. The MCP service cannot perform these operations.

Version 98 uses a 1 MΩ, DC, 1 Vpp, 20 MHz input setting during the disconnected test. The two boards recorded two rising edges on A0 and two falling edges on B1. The driver checks state, events, completed records and waveform polarity. An early completion during any of the four reverse steps ends the test. A blank half-step reading means that no unique sustained crossing was found. The raw samples and hardware reference remain available. Older files retain their original bandwidth settings for calibration lookup.

Version 90 adds Capture two edges as an option next to Verify analog edge. Start with A0 rising, then B1 falling. Use the same option on both cards within a binding. Choose Preview analog settings from cache to verify the TDC limits before capture. Invalid limits disable edge DMA on that card. DMA waits for both records to complete before reading the timing events and waveform windows. Press ⇧⌘O to open each card’s `.pxedge` file. Choose A1 or A2, or B1 or B2. Each record contains 2048 groups with the reference at zero-based index 1024. The two cards trigger independently. These files cannot establish inter-card skew. Each file includes that card’s numeric calibration data. To recover completed data after restarting ScopeDesk, use Check both cards, then Save cached edges. This rechecks the card identity, calibration and counters, saves both records in a new directory and opens them without rearming. Replacing the driver clears the cache. Version 98 verified playback from both cards’ driver caches and recorded files.

Set A0, A1, B0 and B1 separately. Each input keeps its settings as you switch paths in the same panel. Input path selects the front end to edit. Choose the recorded waveforms and the edge source separately. Switching the input editor leaves the trigger source unchanged. A trigger source stays active even if its waveform is excluded. Selecting just one active path disables the two-input calibration preview. Trace visibility is independent of these settings. If both paths pass, the panel shows the combined cold relay waits. ADC adjustment and trigger setup take additional time. This value cannot predict the dead time between records. A different card or calibration table starts with defaults. Preview edits never change the device.

Expand Table to review all 408 choices for this card. Each input and edge direction has 102 combinations of span, impedance, coupling and bandwidth at zero offset and zero level. A row with warnings identifies the first affected choice. Choices that share a calibration row count separately.

The preview checks the selected input, impedance, span, coupling, bandwidth and edge. Warnings identify the span, residual offset, offset DAC, comparator, ADC, compensation, TDC or delay. For falling edges the check accounts for the stored midpoint correction without adding it again. Editing the offset or trigger level leaves these table checks in place. The checks cannot verify external voltage or timing accuracy.

When both inputs pass the preview checks, use Pin preview to compare edits. Changing the range, offset, filter, termination or edge shows how many serial commands and how much wait time the simulation predicts for that change. Filter pending means the simulated driver retained a setting without sending it to the relay. A pin belongs to one device and table. Replace pin and Clear pin affect the comparison only. Neither button writes to the device.

The edge delay comes from the table for the trigger input and direction on that board. Preview uses the nominal full rate, including when the source waveform is excluded. Replay uses the table saved with the record, at ÷1 for `.pxfast` or ÷1250 for `.pxedge`. Clock and sample counts are rounded separately and keep their signs. The delay is for reference only. Sample codes, the reference group and the time axis stay unchanged.

Replay of `.pxedge` files uses the TDC limits stored with the record to locate the reference. Compare the predicted step from the calibration table with the measured step in raw codes. Each responding column shows its stable half-height crossing relative to group 1024. Zero means the same group. A dash means there is no unique stable crossing. Use these values only for the internal test. External voltage and propagation delay remain unverified.

Version 91 adds Full rate · A0 rising · two long records and Full rate · B1 falling · two long records. Leave all external cables disconnected. Read both tables, verify the two front ends in order and preview the cached settings to check both TDC ranges. Capture A first. Keep that session selected and reopen the preview if prompted, then capture B. After restarting ScopeDesk, reopen the original session’s `A.pxfast` before continuing. B requires a verified A file from the same driver binding. Each card triggers independently and uses both records. No inter-card skew is measured. Choose one mode per binding from full rate, short windows and edge verification alone.

Each file is about 51 MiB and contains the numeric calibration data of one card. Older files are available for replay only. Press ⇧⌘O to open a full-rate analog file (`.pxfast`). Select record 1 or 2 from the same card. Each contains 2,639,936 groups on 22 pages. The reference is at zero-based index 80,000 on page 11. ScopeDesk rechecks the original file when you switch pages. Synthetic files are marked as offline fixtures. The four columns display raw codes. Version 99 captured two rising edges on A0 and two falling edges on B1. All 88 pages passed replay checks. Transition width is the number of groups between the 10% and 90% crossings of the internal step, in reverse order for falling edges. The readout uses blocks of 16 groups at full rate and 4 for short windows. It stays blank if a crossing is ambiguous or the interval is shorter than two blocks. The internal bias slew rate affects the result, so this measurement cannot determine the input bandwidth.

With all cables disconnected, you can also choose Both front ends after the six calibration, ADC trim and front-end checks. Verify the range and bandwidth displayed for each card. The cards record concurrently and take turns transferring windows. The default duration is eight seconds at a divisor of 2500. Stop retains complete pairs. Press ⇧⌘M to review the pair or choose **Export NPY · A+B…** to export both cards. Each card has an independent time origin.

From v146 on, concurrent recording with verified front ends supports individual input offsets, coupling and termination. RAM recordings include both front-end reports for millivolt estimates. If you save to disk, keep both JSON files beside the recording. Missing evidence leaves the display in raw codes.

From v148 on, choose 8, 16, 40, 60, 120 or 300 seconds for concurrent recording. The 8 and 60 s choices use a nominal 2 µs per group, 16 and 120 s use 4 µs, and 40 and 300 s use 10 µs. One group contains four raw columns. Preview and Stop retain complete window pairs. The 300 s pair has been verified in simulation only.

### Prepare four analog inputs

From v154, after chassis setup, open **Prepare both analog front ends** and enable **Set each input separately**. Select the range and filter for A0, A1, B0 and B1. Keep all cables disconnected and choose **Run six preparation steps**. ScopeDesk checks both tables before adjusting the ADCs, then tests each front end. Choose an edge source for each card or use A to trigger both. Preparation leaves the trigger disarmed.

### Recording past the end of both card buffers

Starting with v199, choose 45, 180 or 900 seconds for concurrent recording. The nominal group interval is 1 µs for 45 and 180 seconds, and 5 µs for 900 seconds. The two member files total about 734 MB for 45 seconds or 2.94 GB for either longer run. Allow extra space for verification and exports.

When a window wraps, the driver reads the tail twice and the head twice. After pressing Stop, wait for both cards to deliver a complete window. Switch cards in the RAM recording for playback. Save before quitting if you need to keep it. Each card has its own time origin. Concurrent recording does not provide a shared trigger.

### Four shared internal steps

Keep all external cables disconnected. After front-end setup, select the internal edge from A to B. Choose A0 or A1 and the slope. Drag the threshold or use the 5 mV steps. The return threshold uses the comparator calibration for the selected input. Selecting B shows the receiver and preserves the sender.

For four records per card, select **Allow another four-record group** before the first capture. Each click requests one group and saves a separate file of about 203 MiB. The next group replaces the records in onboard memory. Both cards must stop cleanly and acknowledge the saved file before you can request another group. A single binding supports up to four groups. The two-, eight- and sixteen-record modes are single runs.

Select a saved group and choose AB1 through AB4 to see both cards at the trigger. The buttons above the plot show A’s input, slope and requested threshold. Switching groups keeps the segment, page, display mode, zoom and cursors. Each group was armed separately. There is a gap between groups.

In **Open acquisition recording**, you can also select two to four consecutive `.pxjoint` groups from the same session. File names and selection order may vary. Reference counts on both cards establish the order. Manual selection checks all files and opens the earliest group. From the device page, ScopeDesk reads each additional waveform on demand. Cancelling or failing a check leaves the current trace intact. Select the files again if you move them. Opening a single file does not scan its neighbors.

After a protective stop, expand the driver details to inspect the group and stage. If the transfer stops on B after A finishes, the two bars show completed pages for each card. The interrupted group has no paired recording to open. ScopeDesk can find earlier files by matching the two service identities, reference ticks and file contents. If the drivers have been replaced, use **Open acquisition recording** to choose the file directly. Playback leaves the cards disarmed.

With v200 or later, disconnect every external lead. Prepare both front ends for 1 Vpp, 20 MHz, 1 MΩ and DC coupling. In the shared hardware edge controls, select “Four shared steps”. Each card arms once. A detects four analog edges. B listens to PXI_Trig0. Versions 200 through 255 require A0 rising at 0 mV. From v256 the same source, direction and threshold controls apply to two or four shared records. One set uses the entire driver session.

Open `AB.pxjoint` and choose AB1 through AB4 to inspect the eight raw columns for each record. Expand “All six trigger intervals” to compare every pair of references, in coarse ticks, and see B minus A. Only A reports fine comparator timing. The level estimate for B uses its own calibration table. Both plots use their own reference group. Interval differences do not establish sampling phase between cards.

### Select termination while waiting for a shared analog edge

From v218, each input can use either 1 MΩ or 50 Ω when you start a dual stream with 0.25% trigger steps. Set the ranges and bandwidths on both cards first, then expand the input controls on each card. The 50 Ω path accepts spans from 50 mVpp through 5 Vpp. At 5 Vpp, center that input at zero. Check the trigger and rearm levels against card A’s calibration table. Card B listens on the backplane.

Keep the chassis isolated with all external cables disconnected during these tests. The driver checks for a return to high impedance on both cards, including after a timeout. The status bits alone cannot confirm the measured impedance.

### Hold four offsets and coupling settings during the shared wait

From v217, expand the coupling and offset controls for each card when using 0.25% analog trigger steps in a dual stream. Choose AC or DC per input. Each offset moves in steps of 1/32 of that input’s span, from −4 to +4. This version uses 1 MΩ. The trigger remains relative to the input zero when you move the center. If it falls outside the new window, adjust the level or hysteresis.

For AC coupling, table estimates apply after coupling. The original DC component and relay settling time remain unverified. Keep external cables disconnected during these checks.

### Adjust the analog trigger in fractions of the input range

From v216, choose dual streaming, PXI_Trig0 and “Wait for an analog edge on A”. Enable “Set the level in 0.25% steps and choose hysteresis”. Pick the input on A and the slope, then adjust the level up to ±25% of the selected input range. Changing inputs resets the level to zero. Turn the option off to use 5 mV increments as described below.

Choose automatic hysteresis or 1%, 5% or 10% of the range. More hysteresis can reduce repeated switching in noise. The panel calculates active and rearm levels from A’s table. If the rearm limit is exceeded, reduce hysteresis or move the level closer to zero. The boards share a start signal. Sample phase remains unverified.

### Select all four front ends for a shared analog start

From v215, A0, A1, B0 and B1 can have different ranges and bandwidths while both cards wait for an analog edge on A. Complete the disconnected front end checks on both cards first. Use high impedance, DC coupling and centered offsets. B only listens to the backplane.

Select the trigger input on A before the level. Switching inputs resets the level to 0 mV. At 5 mV intervals, the limits are 0 for 50 or 100 mVpp, ±5 mV for 200 mVpp, ±20 mV for 500 mVpp and ±40 mV for 1 Vpp or more. Estimates of the active and rearm levels use the calibration for the trigger input.

### Start longer streams together

With v214 or later, select a dual stream of 20, 150 or 900 seconds at divisor 6250. Enable PXI_Trig0 and choose a single pulse or an analog edge on A. Keep external cables disconnected and the chassis isolated. Leave PXI_Trig0 free of other drivers. For an analog edge, use the front ends and level described below.

A complete 900 second recording crosses the end of the device slot five times. Pressing Stop during a crossing waits for both cards to finish checking the duplicate tail and head reads. Each output contains one continuous copy. If no edge arrives, the cards stop and save only the wait reports. Sample phase is unverified.

### Wait for the same analog edge on both cards

With v213 or later, isolate the chassis, keep external cables disconnected and leave PXI_Trig0 free of other drivers. Prepare all four inputs for 1 Vpp, 20 MHz, DC coupling, 1 MΩ and zero offset.

1. Choose a 20 second dual stream at divisor 6250. Enable the shared start from A on PXI_Trig0, then select “Wait for an analog edge on A”.
2. Select A0 or A1, a slope and a level from −40 to +40 mV in 5 mV steps. Check the trip and rearm levels estimated from A’s table. Press Wait.
3. If no edge arrives, both cards stop. Open `AB-no-start.json` with the two individual stop reports and both front-end files in the same folder. “Return to the previous trace” brings back the earlier recording.
4. If both writers advance, switch between A and B in the RAM recording. Open a saved copy through `AB.pxduo`. Each card has its own scale. The trigger belongs to A. Sample origins remain independent and relative phase is unverified.

This disconnected check leaves PFI idle. It injects no test step and does not rearm automatically after the 40 ms wait.

### Record two cards from one start

In v204 or later, choose **20 s · ÷6250** in the dual-card stream controls, then enable **Use one start from A on PXI_Trig0**. Disconnect all external instruments and keep other devices off PXI_Trig0. Either keep the initial inputs or read both calibration tables, apply ADC adjustments and verify both front ends. Skip the separate shared start check before recording. It uses the current driver binding.

A sends one start after both cards are waiting. Alternating waveform transfers begin after both write cursors advance and A disables its output. Stop keeps complete pairs of windows. If you save the recording, keep `AB.pxduo` alongside both `.pxstream` files and open the manifest. Replay indicates the shared start. Each card retains its own sample origin. Equal indices do not establish inter-card delay. Leave the option off for independent starts.

### Inspect the trigger and rearm levels

From v211, ScopeDesk lists the requested level, estimated trigger and rearm levels, and their spacing for **Wait for input edge**. A rising edge uses the high threshold. A falling edge uses the low one. A quiet attempt saves only a stop report. Any visible trace is from the previous recording.

Switch between raw codes and estimated millivolts on a 20 s recording. The 40 s option retains raw waveform codes and supports comparator estimates. Keep the matching `A-front.json` or `B-front.json` beside the stream. A missing or invalid plan limits replay to codes. The full export preserves raw codes. The first group cannot locate the crossing. Physical input assignment, voltage and timing still need measurement.

### Record 20 seconds after an input edge

Starting with v210, select **Wait for input edge** and either 20 s or 40 s on a single card. The nominal interval is 5 µs at 20 s and 10 µs at 40 s. The two settings retain the same number of points. Use the same duration on A and then B within a round. Each card waits for its own edge.

Leave the cables disconnected. A quiet wait leaves a no-start report in RAM without a waveform. The duration covers recording after startup. Physical input response and timing still require verification.

### Set near-zero levels and hardware hysteresis

Starting with v209, **Wait for input edge** on the 40 s single-card stream accepts a signed level between −25% and +25% of the selected input span. Drag the slider, then use the stepper to move by 0.25% of span. The 50 mVpp range includes −0.125, 0 and +0.125 mV. This is the setpoint increment. Comparator quantization still applies.

Select default hysteresis or request 1%, 5% or 10% of span. The active threshold stays fixed while the rearm level changes. The panel shows the requested width and estimated spacing from the card’s table. If rearming would exceed the range, reduce the width or move the setpoint toward zero. Leave the leads disconnected. The 40 s stream retains raw ADC codes. Verification so far uses a model.

### Wait for an edge with separate input settings

Starting with v208, **Wait for input edge** can reuse different verified ranges and bandwidths on the two inputs. Leave the cables disconnected. Select the 40 s single-card stream with high-impedance DC inputs centered at zero. Choose the trigger channel before setting the slope and level. In v208 the magnitude is 10% to 25% of that channel’s span. The panel lists whole millivolts on a 0.5% grid. Check the displayed voltage and comparator codes after switching channels.

With 50 mVpp on input 0 and 2 Vpp on input 1 you can select +5 mV on input 0 or −300 mV on input 1. Both offsets stay fixed. The stop report or recording retains both input settings. Verification so far uses a model. The physical trigger and external signal path remain unverified.

### Wait for an input edge before recording

Starting in v207, select the 40 s single-card stream and **Wait for input edge**. Leave all leads disconnected. Both cards must pass the 1 Vpp, 20 MHz, high-impedance DC check. Choose an input, slope and threshold polarity. Set the magnitude from 100 to 250 mV in 5 mV steps. The panel shows both comparator codes calculated from the selected card’s calibration table.

The FPGA waits about 40 ms with both offsets fixed. Transfer starts only after the write cursor advances consistently. A quiet input produces only `A-no-start.json` or `B-no-start.json`. Any visible trace still belongs to the previous recording. Once A passes replay checks, run B in the same directory. Each card gets one attempt per session. This mode has passed offline tests. On-device operation and external signals remain unverified.

### Telling an armed receiver from a trigger

For a single-card stream in the embedded ScopeDesk, leave all external cables disconnected. Check the front ends, then select a 40-second internal step or a 20- or 40-second input edge wait.

Version 230 accepts a readback of 0x47 during selection only when the clock, initial state and release state agree. Confirming a start also requires successive advances of the write pointer. If the wait expires with the pointer still at zero, the only result is a timeout report. An internal step can show the start sequence. External references are still needed to check BNC voltage and phase between cards.

### Record a stream from an internal analog edge

With v206 or later, leave all external leads disconnected. Check both front ends at 1 Vpp, 20 MHz and 1 MΩ DC. In single-card streaming, select 40 seconds and **Internal step**. Choose input 0 or 1 and rising at −40 mV or falling at +40 mV. Save A first, then use the same session for B. Each card can run once.

The other input returns to center first. The write cursor must stay at zero until the selected input returns to center. After three advancing observations, the driver can read out the data. You can stop early. Playback shows the three cursor values and the extent of the settling interval. The file retains every raw code. Exclude the initial transition from amplitude and noise measurements. Offline tests have passed. Hardware propagation still needs verification.

### Start both cards from the comparator on A

With v212 or later, isolate the chassis and disconnect every external cable. On both cards, complete setup, read the calibration tables, apply the ADC trims and check front-end response at 1 Vpp, 20 MHz and 1 MΩ DC. Under **Tests → Analog start**, choose **Shared analog start**. Select A0 or A1, a rising or falling edge, and a threshold from −40 to +40 mV in steps of 5 mV. B listens on PXI_Trig0.

Read the three cursor positions for each card after arming, stepping the other input and stepping the selected input. The first two groups must stay at zero. The last group must advance on both cards for a shared start. If all positions stay at zero, the panel reports that both cards kept waiting. This ends acquisition for the current binding and saves the checks to the session folder. Any trace on screen belongs to the previous recording. Only offline tests have passed so far.

### Check analog start

With v205 or later, disconnect all input, trigger and external clock cables. Prepare both cards, read their tables, apply the ADC adjustments and check front-end response at 1 Vpp, 20 MHz and 1 MΩ DC. Open **Tests → Analog start**. Run A first and then B. Select either input, the edge direction and a threshold from −40 to +40 mV in 5 mV steps.

The driver steps the other input first. The write cursor should stay at zero in the first two rows and advance in the third. Nine zeros indicate that the controller kept waiting. The driver stops the controller, restores the front end and ends that card’s session. This check saves no waveform. On v234, both cards kept waiting at 0 mV with a rising step on A0 and a falling step on B1. Full-rate reference triggering is tested separately.

### Shared analog edge on two cards

Use this internal test in a dedicated SD200 chassis. Disconnect inputs, probes, trigger cables and external clocks from both cards. The signed host on the Mac manages both connections. The driver permits one shared analog capture per binding.

1. Prepare both cards in **Hardware**. Select 1 Vpp, 1 MΩ, DC and 20 MHz on both cards. Run the six preparation steps and check each calibration table, ADC trim readback and seven bias responses.
2. Load both cached tables and check trigger timing coverage. In Shared hardware edge, select A0 or A1, the edge direction and a level between −40 and +40 mV in 5 mV steps. Check the two comparator codes and the settings on the Both cards button. Before v120, this mode used A0 rising at 0 mV. A sends the hardware reference and B listens on PXI_Trig0. Both cards must be armed for each edge. Wait for both transfers and their integrity checks.
3. Open `AB.pxjoint` and switch between AB1 and AB2. Each section contains 2,639,936 groups over 22 pages. Group 1,280,000 is the reference, at zero-based index 80,000 on page 11. AL0 through AL3 come from A, BL0 through BL3 from B. The eight columns retain DMA word order. Interleave preview pairs columns within each card.

Each counter has its own origin. The interval difference is B minus A. Zero means that both cards counted the same interval between references. The display aligns each card to its reference group. Fixed delay between cards and BNC voltage remain unmeasured. Step estimates and comparator levels use the table from A. B only receives the reference and should remain quiet during this disconnected test.

### Set the range and bandwidth separately for each input

From v149, use manual preparation to choose a different range and filter for each input. Read both tables and verify the ADC trims first. Select “Set each input separately” in the front-end test. Each seven-frame test uses 1 MΩ DC and an internal step scaled to that input’s span. Keep all external connections disconnected. In v149, unequal settings are limited to the test.

From v150, use those settings for single or dual streaming once both cards pass. Offset steps are 1/32 of each input’s own span. With 50 Ω selected, use 50 mVpp through 5 Vpp. The 5 Vpp setting requires zero offset. Keep each front-end file beside its stream. Separate mV estimates are available at divisors 750, 1,250 and 6,250. Divisor 500 requires a verified five-second recording as described below.

From v151, the local two-record mode also accepts separate input settings. Each offset uses the span of that input. Two on-board commands mark the references. The cards acquire in sequence, so the reference points cannot establish cross-card delay.

From v152 the two-edge receiver keeps each input’s own range and filter. Changing the trigger source updates the level grid, hysteresis and comparator codes. Check the source number, millivolt value and slope before arming. A single edge also times out and produces no waveform.

### Four shared hardware edges at fixed offsets

With v201 or later, keep all external leads disconnected. After both boards pass the front-end checks, select **Input edge on A → B** and set **Records per arm** to **4**. Select the trigger input, slope and threshold on A. B listens to PXI_Trig0 and keeps its own range, bandwidth, coupling, impedance and offset settings. Both cards use the same pre-trigger position. A supports the default holdoff or 2.5, 5 or 10 ms.

Both cards must complete four records within 40 ms for waveform DMA. Equal counts of zero through three produce only `AB-expired.json`. The status shows how many records completed. Any visible trace belongs to the previous acquisition. Unequal counts stop the session. Open `AB.pxjoint` to review each record, the eight raw columns, voltage estimates from each card’s own table and the trigger list. Only A has fine timing. The records do not establish sample phase alignment.

### Two hardware edges with fixed offsets

After both boards pass table, ADC readback and seven-frame front-end checks, select **Input edge on A → B** and expand the hardware edge controls. The following instructions use the default two records. Keep all cables disconnected. On A, set the trigger input, slope and threshold. From v159, the single-card hardware edge and shared trigger controls step by 0.25% of the selected input span within ±25%. For example, at 50 mVpp the step is 0.125 mV. Check the level again when switching inputs. The new settings passed offline tests. Physical accuracy remains unverified. Choose AC or DC coupling and termination per input. B defaults to its own high-impedance DC settings. The 50 Ω option covers 50 mVpp through 5 Vpp. At 5 Vpp, leave the corresponding offset at zero. A 300 MHz preflight requests 500 MHz on 50 Ω inputs and 300 MHz on 1 MΩ inputs.

Both boards hold their offsets constant. The comparator on A triggers B over PXI_Trig0. Both boards must finish two records within the 40 ms wait to transfer waveforms. If each sees zero events, or each sees one, the host saves `AB-expired.json`. Any visible trace belongs to an earlier recording. Unequal counts stop acquisition. This operation uses the remaining acquisition slots on both boards.

Open `AB.pxjoint` to review both records. The eight raw columns retain the board order. For estimated mV, ScopeDesk uses each board’s embedded table separately. The interval difference cannot establish absolute skew. This mode has passed offline simulation. Actual termination, BNC identity and absolute voltage still need hardware measurements.

From v144 on, set the offset for each input on the triggering card in either receiver mode. One step is 1/32 of the span, with −4 through +4 available. The threshold is relative to zero volts and must also be within a quarter span of the selected offset. At 5 Vpp into 50 Ω, use zero offset. Actual comparator voltages remain unverified.

From v145 on, expand the B controls to set offset, coupling and termination per input. B uses its own span and calibration data and listens for both references from A. Check all four input settings before starting.

From v147 on, the triggering card offers automatic, 1%, 5% and 10% hysteresis requests. This changes the lower rearm level for a rising edge and the upper one for a falling edge. The conversion adds a margin from the board’s calibration table. If the selection exceeds the allowed window, reduce the width or move the threshold toward the input center.

From v153 each of the four inputs can have its own range and filter during a shared-edge capture. Select A0 or A1 and review its level and hysteresis in mV. B uses its own front-end settings for both inputs, including the relay settings when both offsets are zero.

### Zoom to a hardware edge

Select a record in a full-rate analog edge capture and click **Zoom to A trigger** or **Zoom to B trigger**. This returns to the trigger page of that record while keeping the level and time settings. In the four-column view, the window covers 128 groups. Cursor A marks the reference group and B marks the next one. In the interleave preview, the window covers 256 samples. Cursor A marks the candidate at or immediately before the estimated edge and B marks the next one. Sample indices start at zero for each record. The remainder is the nominal time from cursor A.

A shared trigger file uses the estimate from sender A alone. Receiver phase, analog path delay and physical sample order remain unverified.

### Wait for an edge again

From v161, select **Allow another manual wait if no edge arrives** before the first single-card acquisition. This option defaults to off. Each command waits up to 40 ms. The control offers up to four separate waits per card, only after a verified stop with zero events and no DMA. It preserves the input, offset, coupling, termination, slope, level, hysteresis, record count and pre-trigger position. A wait with no waveform leaves any earlier trace on the screen.

Finish A before starting B. Starting B closes the option on A. A full capture, a partial set, a fault or the fourth wait ends the sequence. Records never carry over between waits. Keep the signals disconnected. Tested offline only.

### Check the hardware trigger on the plot

Select **Overlay hardware trigger** in an analog edge recording. The vertical line marks the estimated edge. Its label identifies the card, input and slope. In a shared recording the marker refers to card A. For a fixed input offset the solid and dotted horizontal lines show the firing and rearm thresholds estimated from the saved table. They follow the selected trace between ADC codes and estimated mV. An internal step changes the offset during capture, so the plot shows only the vertical line. The toggle affects the display only.

### Compare an internal step with the hardware edge

Select **Show full internal step** on a full-rate internal step recording. The window covers 240,000 groups on either side of the reference, keeping all original samples. Orange ticks mark 10% and 90%, circles mark half height and white diamonds mark estimated comparator crossings. Ambiguous readings are omitted. Each ADC column reports its offset from the hardware timestamp in groups. Negative values precede the trigger. The internal stimulus is for diagnostics only. Select **Back to reference page** to restore normal paging.

### Stream preview and input mapping

During recording, the preview shows the latest complete window. For parallel recording it waits for both cards to deliver the same window number. The default view has four columns per card and 3,840 readings per column. **Fit each preview trace** gives each trace its own vertical scale. Mean, peak-to-peak, AC RMS and rail counts use the entire window. The preview can skip updates while the app is busy. The recording is checked separately after capture.

For stable inputs, **Estimate mV from the front-end plan** supports playback at divisors 750, 1,250 and 6,250. Version 226 also accepts the 5, 6, 9 and 15 second profiles at divisors 500, 2,500, 5,000 and 12,500 respectively. These profiles show raw codes during recording and require verified dual-input clock commands, readback and restoration before conversion. L0 and L2 follow internal input 0. L1 and L3 follow input 1. Dual playback requires both saved front-end plans and final receipts. In recordings made before version 228 at divisors 500, 2,500, 5,000 and 12,500 without the dual-input clock sequence, all four columns followed input 0. Use the four raw columns and discard older voltage estimates for those rates. Full-rate recordings still pair L0 with L1 and L2 with L3. Physical BNC assignment, sampling order and absolute accuracy remain unverified.

### Shared pre-trigger position

For two hardware edges on both cards, select the source input on A, its slope and level, then set the pre-trigger position. Both cards keep the same position and record length. Choose 25% for more data after the trigger or 75% for more history. The default reference is index 80,000 on page 11. The 50% setting moves it to index 119,968 on the same page. Replay selects the appropriate page. Inter-card delay has yet to be calibrated.

The added positions require the integrated app and extension at v165 or later. These options have passed offline checks only. Keep all external cables disconnected during hardware tests. With zero or one event, inspect the expiry report for both cards.

### Dual-card duration and divisor

The dual-card stream picker shows a duration and a divisor for each option. In v166, 4, 10 and 30 seconds use divisor 1250, nominally one four-column group per microsecond on each card. The longest of these options saves 30,001,920 groups per card. Recording intervals overlap and DMA reads alternate between cards. Each card keeps its own time origin.

These three options have passed offline model tests. For estimated mV, complete the front-end checks and confirm the range and bandwidth on each card first. A dual stream with startup settings only shows ADC codes.

### Hardware trigger holdoff

In fixed-bias hardware edge capture, holdoff sets the minimum interval between reference edges. The default preserves the existing hardware timing. Set the record count and wait limit first. Choose 2.5, 5, 10 or 20 ms up to the maximum in the table. A single record has no holdoff selector.

| Wait limit | 2 records | 4 records | 8 records | 16 records |
| --- | --- | --- | --- | --- |
| 40 ms | 20 ms | 10 ms | 5 ms | Default only |
| 100 ms | 20 ms | 20 ms | 10 ms | 5 ms |
| 200 ms | 20 ms | 20 ms | 20 ms | 10 ms |

The last two rows apply to single-card captures with **Stop after this capture** (v270 or later) and to shared triggers (v272 or later). For 16 records at 10 ms, the 15 gaps alone need at least 150 ms. Allow extra time for the first pre-trigger samples and the last record to finish. Holdoff never extends the wait limit. Changing the wait limit, record count or rearm setting clears any incompatible interval.

Keep all cables disconnected. For a shared capture, A applies the holdoff and B receives the same references. An incomplete train produces a report only. During playback, compare each gap with the configured interval. The additional settings have only been tested offline.

### Capture another complete set

Keep all cables disconnected. Choose a single card and a hardware edge with fixed input offsets. Select the number of records and trigger settings. Set **Next manual arm** to **After a complete capture**. Once the file is saved and the receiver is idle, select **Capture next set**. Version 267 supports 1, 2, 4, 8 or 16 records per set. Versions 168 through 266 support two. This feature has been tested in simulation only.

Each set has its own file. Capture up to four sets with the same inputs, threshold, pre-trigger position and holdoff. The next arm overwrites board memory. Finish A before switching to B. If any requested edge is missing after 40 ms, the series ends without a retry. To wait again after an empty acquisition, choose **After zero edges** before the first arm.

### Record for 20 or 150 seconds

Choose 20 or 150 seconds for a single card or two independent stream writers. Both use divisor 6,250, with a nominal 5 µs between groups of four codes per card. Check each input in the front-end plan before starting. Settings stay fixed for the whole run. The two cards take turns to transfer data to the Mac.

The files retain four raw columns and the front-end plan. A voltage estimate requires a verified mapping for both inputs at the chosen divisor.

### Termination status

From v171, a local pair with a 50 Ω input includes per-input status checks and a read after returning to high impedance. The reader validates these checks with both records and the stop receipt. These checks cannot measure the actual input impedance. Keep all external cables disconnected.

### Hardware triggers and termination

Starting with v172, a capture with a 50 Ω input checks both termination states before arming. Completed captures and empty timeouts must both show a return to high impedance. Another wait requires a clean stop with no events. A termination error stops the run.

### Receiver on a shared edge

With v173 and later, card B checks both inputs before announcing readiness if either has a 50 Ω termination. B uses its own range, bandwidth, coupling and termination settings. A timeout and a complete record both require proof that B released the load.

### Checking termination in each stream window

Starting with v174, a stream with a 50 Ω input checks both termination states at setup, during capture and after release. Playback checks every window. If the state changes during capture, ScopeDesk rejects the recording. Keep external cables disconnected.

### Shared trigger receipts

Beginning with v175, ScopeDesk checks the selected trigger position on both cards when accepting a result. This covers the default position and 25%, 50% and 75%, including waits that time out. A timeout produces `AB-expired.json` and a complete pair produces `AB.pxjoint`. Older simulation files are available for review. Only calibration tables from the current driver version can authorize a new capture.

### Compare ADC calibration tables

After loading the calibration cache for this connection, open “Front end and analog edge”. Select A0, A1, B0 or B1, set the range, termination, coupling and bandwidth, then open “Compare ADC calibration tables”. Both columns show values at zero offset. The preview offset, edge direction and trigger level do not change this comparison.

Acquisition uses mode 4. Mode 0 is read-only. The comparison shows the zero DAC, span, baseline and primary converter adjustments. The converter number alone cannot identify a DMA column or establish a calibrated BNC voltage.

### Check two streaming cards with an internal step

Disconnect all external cables. Ensure PXI_Trig0 is free. Set both inputs on both cards to 1 Vpp, 20 MHz, DC, 1 MΩ and zero offset. Read the calibration tables and complete the front-end checks. Choose the 20 s dual stream, use a shared start from A and select the wait for an analog edge. Explicitly enable “Generate an internal step on A”. An ordinary wait leaves the offsets fixed.

Choose A0 or A1 and rising (−40 mV) or falling (+40 mV). Review the trigger and rearm estimates from the card's table. A restores the other input first, confirms that the controller is still waiting and then restores the selected input. B only listens. If both cards time out, ScopeDesk keeps only a stop report in RAM. Stop the session and retain diagnostics on any mismatch or fault.

Select the pair in RAM or open a saved `AB.pxduo` with its companion files. Both cards show raw codes. The first groups on A can include settling. Thresholds are estimates. A shared start does not establish sample phase.

### Viewing both voltage estimates during a recording

Starting in v231, the nine single-card durations in the table below support estimates in the latest window. Verify both front ends and keep all external leads disconnected. Start recording and wait for the first window. After readback, you can switch between estimated mV and raw codes. L0 and L2 use the input 0 coefficients. L1 and L3 use the input 1 coefficients.

The preview shows the mean, AC RMS, RMS and peak-to-peak value for the latest window. If clock, range, offset or calibration evidence is missing or inconsistent, the preview shows raw codes only. Open the saved file after stopping to check clock restoration and the front-end receipt. The display setting leaves the stored codes unchanged.

### Voltages for both inputs in a single-card stream

In the embedded ScopeDesk, verify the front ends and select a single-card recording under Stream. Starting with version 228, the following durations automatically select the dual-input clock. The verified ranges and filters stay in effect. Set the offset, coupling and impedance independently for each input. Keep all external leads disconnected during validation.

| Duration | Divisor | Nominal time per group |
| --- | --- | --- |
| 1, 2 or 12 s | 500 | 400 ns |
| 8 or 60 s | 2,500 | 2 µs |
| 16 or 120 s | 5,000 | 4 µs |
| 40 or 300 s | 12,500 | 10 µs |

Raw codes are always available while recording. Keep the front-end JSON beside the saved stream. On reopening, ScopeDesk checks clock selection, readback, restoration and calibration data before offering estimated millivolts or means. Input 0 uses L0 and L2. Input 1 uses L1 and L3. Physical connector mapping and the actual sampling interval still require an external reference.

Concurrent dual-card recordings, analog edge waits, circular streams and older files each require their own input evidence, even at the same durations.

### Checking both inputs at divided clock rates

In the embedded ScopeDesk, disconnect all external leads, read both calibration tables and apply the ADC trims. Verify all four inputs at 10 Vpp, 20 MHz, high impedance and DC coupling. Select Stream, choose one card at a time and select Input clock check.

* The 5 s choice uses divisor 500 for four rounds and produces four files per card.
* The 6, 9 and 15 s choice runs four rounds each at divisors 2,500, 5,000 and 12,500. It produces twelve files per card.

For each round, press Record for A, then press Record for B. The two captures start separately. Each divider uses four settings in order. Center both inputs, set only input 0 to −937.5 mV, set only input 1 to +937.5 mV, then center both again. The panel derives the next card, duration and offset from the two completed driver reports. Changing a file or duration cannot skip a step.

The live display shows raw codes. A complete file with verified clock and front-end reports can show voltage estimates. The steps use internal offsets. Connector mapping, actual voltages and the sampling interval still need an external reference.

### Two stream means

Open a single or dual stream with a verified two-input layout and choose a mean in “Stream view”. Each point covers 1, 2, 4, 5 or 10 non-overlapping groups. Nominal group intervals are 600 ns, 1 µs and 5 µs at divisors 750, 1,250 and 6,250. The verified 5, 6, 9 and 15 second dual-input clock profiles use 400 ns, 2 µs, 4 µs and 10 µs respectively. Mean02 uses L0 and L2. Mean13 uses L1 and L3. The selection follows page and card changes within this recording. The nominal time axis places each point at the center of its bin. Otherwise the axis counts bins from zero.

Averaging happens during playback. It smooths short pulses and cannot prevent aliasing. The page CSV saves means with their bin width. The full export keeps the raw codes. The front-panel input mapping remains unverified.

### Minimum interval for a shared edge

Choose Hardware trigger holdoff in the shared fixed-input capture. Card A detects the analog edge and enforces the selected minimum interval of 2.5, 5, 10 or 20 ms between accepted edges. B listens to the backplane with no additional delay. Both cards use the selected pre-trigger position and keep independent clock origins. Fewer than two events in 40 ms produce a timeout receipt with no waveform transfer. The new settings have been checked in simulation. Keep all front panel cables disconnected.

### Shared trigger expiry

When A has fewer than two records, B stops and verifies its count before A switches off the backplane output. A clean expiry requires matching counts and recovery on both cards. No waveform is transferred. If a handoff fails, retain the failure report separately from clean expiries.

### Trigger list

Open a complete full-rate recording and expand Trigger list. Choose a record to jump to its reference page. The first reference on each card sets its own zero. Δ shows the nominal interval since the preceding reference. Compare intervals between cards. Their counters have independent origins.

Copy trigger CSV includes all records. TDC intervals use the calibration table saved with that card. Backplane listeners and local software references only supply whole ticks. Import raw counts as text or 64-bit integers to preserve all digits. Continuous streams have no trigger list.

### Local records in one arm

With all cables disconnected and both front ends checked, choose 2, 4, 8 or 16 records for the first local acquisition, depending on the driver version. Start A before B, one card at a time. Allow about 102 MiB for 4 records and 203 MiB for 8. Choosing 4, 8 or 16 on either card ends the series after this round. Software issues each local reference when its slot is ready. To wait for an analog crossing, use the separate input edge control.

On replay, select a record or jump to its reference page from the trigger list. With all external cables disconnected, card A recorded four segments and card B recorded eight. Both cards also captured 16 records each in the disconnected v219 test.

### Single-card 600 ns streams

The 3 s and 18 s single-card choices use divisor 750. Each group contains four raw columns at a nominal interval of 600 ns. Both lengths have been simulated and replayed. The input mapping still needs a hardware check. Choose nominal timing on replay to measure from the first retained group. Paired mode omits these lengths.

### Streaming across the end of a slot

The single-card 45 s profile uses a nominal 1 µs per group. Record A first and B second, once each. You can select separate front ends. B stays idle while A records. A stop request lets any boundary check in progress finish. The RAM recording keeps all transfers. Display, statistics and export count each sample once. A complete recording contains 45,000,960 groups. Both cards have passed the rollover test at this duration.

### Four-edge comparator self-test

Disconnect all external leads from both cards. In a fresh binding, read both calibration tables, verify ADC trim readback and prepare every input at 1 Vpp and 20 MHz. Select “Test four analog edges” on A, then B, once per card. Each card arms independently. Defaults are A0 rising and B1 falling at 0 mV. From v232, choose input 0 or 1, rising or falling, and a level from −40 to +40 mV in 5 mV steps on each card. Check the two threshold DAC codes, trip and rearm levels calculated from that card’s table.

Open a `.pxburst` file and select any of its four records in the trigger list. Expand the hardware trigger checkpoints for all 22 observations. Use the step view to compare the two active lanes. The test changes the internal offset during acquisition, so samples remain in raw codes. Use fixed-offset input capture for external measurements. The defaults were verified on the boards in v190. The separate shared four-record mode defaults to A0 rising at 0 mV.

### Recording for 3 or 15 minutes

Select 180 s or 900 s under Single-card stream. The nominal group intervals are 1 µs and 5 µs, respectively. Keep both cards disconnected from external signals. Record A first, then B at the same duration. These profiles are available for one round only. Each card can use its own front end and needs about 1.47 GB for a complete file. Stop finishes any slot boundary check in progress before closing the file. The display omits duplicate reads. The archive keeps them for verification. At 180 s each card recorded 180 million groups in a separate hardware run. The 900 s profile has passed simulation only.

### Choose an SD200 acquisition mode

In Acquire → Device, check both cards and choose an available mode and capture method. Keep all BNC, probe, trigger and external clock cables disconnected.

- Check the calibration table for each card. Expand the preview to inspect compensation, thresholds and limits for each input. Previewing settings leaves the cards unchanged. After applying the ADC adjustments, expand readback details to inspect the four cores. The last front-end check lists the span and bandwidth for each input.
- Under Full rate, Input edge waits for a threshold crossing. Internal edge tests change an internal offset to produce triggers. Local references leave the analog comparator idle. Shared references do not establish sample phase alignment.
- Under Stream, choose a duration and divider. The panel shows the nominal ADC data rate, waveform size and RAM budget. Reserve disk space when saving or exporting a copy.

Changing either menu never starts an acquisition. Check the card, span, trigger and duration before starting. Readbacks and stored recordings keep their own settings.

### Rejected shared input results

When both cards return their handoff data and the host then rejects a shared input result, the error identifies the inspection stage. If saved, AB-rejected.json in the session folder contains the diagnostic information. It does not count as a successful timeout or a recording. Preserve the first result and stop acquisition for that binding.

### When the driver rejects a recording

Starting with v189, a rejected stream retains the step where it stopped. A transfer that has started but has yet to publish its window can also report an individual check and relative timings. Four-edge comparator tests retain the first failed condition in the final checks. Keep the original status and session files. These diagnostics cannot be replayed as recordings.

### A stream or comparator test stopped

Refresh both cards in the device pane. The panel shows published windows or the hardware count along with the PCI command and the driver's retention and restoration flags. A count of 4 alone cannot confirm that any waveform was committed. Starting with v189, more detail can identify an unpublished window, transfer check or event timing check.

When the signed host saves A-driver-stop.json or B-driver-stop.json, it appends the path to the original error. Keep the entire folder. This file contains diagnostics only and cannot be opened as a waveform. The driver does not replay a failed operation.

### Two-input timing checks

The five-second ÷500 recording comes from the disconnected self-test. It stores four raw codes per group at a nominal interval of 400 ns. The reader checks the divider readback and the commands that select and restore ADC timing. Keep these recordings separate from the usual 1, 2 and 12 second profiles. Their timing fields alone cannot identify either BNC input.

### Analog receiver readback on a shared trigger

A compares the input signal and B listens on the backplane. The driver checks the receiver state before enabling the shared trigger, then checks stop and restoration on both cards. The route register can still show its initial value. The file stores this reading separately from the commands issued. If the wait times out, check the record count and the expiry receipt. Waveform transfer requires two complete records on each card.

### Check a recorded 1 kHz square wave

Open a stream from memory or disk, expand **1 kHz square wave** under a card’s stream statistics and select **Check recorded waveform**. This also works on the four-second high-speed profiles. You can stop a long scan at any time. Each column shows complete cycles, frequency on the nominal timebase, duty cycle, quartiles and rail counts. Any failed checks appear under that column. **Copy square wave CSV** includes the readings and a digest of the retained samples.

The check counts transitions across window boundaries and buffer rollovers, skipping duplicate reads. It leaves PFI off. A match cannot identify the source or confirm termination, voltage accuracy or the timebase. The desk measures each card separately. L0 through L3 identify DMA columns.

### Compare write cursor rates

Open a concurrent recording from RAM or a saved `AB.pxduo` and expand **Two-card cursor rates**. The desk compares only the time span covered by both cards. Positive values mean B advanced faster. Compare the fitted value with the endpoint estimate, maximum residual and the range implied by cursor order. The comparison requires at least eight complete reads per card. Trigger times, phases and sample origins remain independent.

### Identify which input moved each column

Open one of four DC bias test streams from the same card. Under **Which input moved each column?** select the other three files. Select **Use neighboring round folders** for folders named `round-1` or `round-01`. Starting with v235, ScopeDesk looks up the other three files in the group. If both names exist, select the recording manually. For ordinary streams with a verified two-input clock, groups start at rounds 1, 5, 9 or 13. Choose **Compare four recordings**. The desk reads each front-end JSON and the raw codes, then predicts the response using that card’s table. The results show two changes per column, baseline drift and rail counts. Each input must account for two columns to establish a two-input response. Replay scaling stays unchanged.

Start with both offsets at zero. Change only input 0, then only input 1, then return both to zero. Use two to four steps in either direction. All four recordings must complete in the same driver session with identical front-end paths and timebase. Input numbers identify internal paths only.

### Waiting again after a 16-record timeout

In version 229 or later, select 16 records under hardware edge capture. Before arming, set **Next manual arm** to **After zero edges**. Keep all external leads disconnected from both cards during validation.

If the 40 ms window ends with zero records, check the report. The next button appears only when the driver confirms no events, no DMA and a clean return to idle. It uses the same trigger input, slope, threshold, hysteresis, pre-trigger position and front-end settings for both inputs. Start each wait manually. Each card allows four waits in total. Finish using A before moving to B.

A partial set of 1 to 15 records ends the run with a count. Only a complete set of 16 records that passes DMA and file validation can be replayed. Counts from separate waits cannot be combined.

### Waiting for 16 analog edges on one card

From v196, choose 16 records in hardware edge capture. Select a pre-trigger position and keep the default holdoff. Each arm has a 40 ms window. Through v228, each card can be armed once. If fewer edges arrive, keep the report with the completed count. A verified set produces a `.pxinput` file of about 406 MiB per card. Use the trigger list to visit any of the 16 records and review raw ticks, intervals and estimated levels.

Both cards reached the 16-record timeout without starting waveform DMA. A complete capture of 16 external edges still needs verification. Keep all external cables disconnected from both cards during the current hardware experiments.

### Entering a full-rate record trigger level in mV

In hardware edge records or shared hardware edge, set the span, coupling, termination and vertical offset. Choose the input and slope, then enable “Enter trigger level in mV”. The target is relative to input zero. For a shared edge, A supplies the trigger and B keeps its own receiver settings.

Enter the target and choose “Find nearest”. Check the nominal setpoint, estimated trigger and rearm levels, record count, pre-trigger fraction and holdoff. Only the capture button arms the cards. If no valid match appears, adjust the target, offset or hysteresis. Keep external leads disconnected.

### Full-rate trigger steps

Starting with v224, single-card full-rate records and shared hardware edges use steps of 1/2,000 of the span. At 1 Vpp each step is 0.5 mV. The search covers ±25% of the span. Neighboring steps may select the same comparator code. Check the estimated trigger and rearm levels and the error. Find the nearest setting again after changing the span, position, coupling, termination or hysteresis.

The step applies to the nominal setpoint. Actual trigger accuracy still requires measurement. A stream waiting for an edge uses steps of 1/400 of the span.

### Entering a stream trigger level in mV

In the analog edge wait panel, choose the input, slope and hardware hysteresis. Enable “Enter trigger level in mV”. Card A supplies the edge for a shared start. Enter a signed value with up to three decimal places, such as `101.125` on the 1 Vpp range. Choose “Find nearest” to preview the match. Check the nominal setpoint, estimated error, trigger and rearm levels before arming.

Repeat the lookup after a change of span, path or calibration table. Requests beyond the valid trigger and rearm interval are rejected. Keep all external leads disconnected for these tests.

### Opening long recordings

ScopeDesk and the signed host validate each complete DMA window in memory. Wait for verification of all pages and overlaps before selecting a record. The time needed to open the file depends on size and CPU load. It does not measure the sampling rate.

### Reading extra controller checks

Open a verified stream and select a card for a paired recording. When the driver marked an extra wait during positioning, the panel shows the count of affected windows, the first and last window, and the largest poll count. Window numbers start at one and follow the physical DMA order. They do not count dropped samples.

In a local 16-record file, the panel lists the records after which the driver observed state 14. The check did not add a pulse. Fields are hidden when the recording carries no marks. Streams from v219 or earlier did not record these waits.

### Waiting between records and during a streaming seek

From v219 the driver can wait through one brief state 14 between adjacent local records in a 16-record run. It sends no pulse while waiting. The next record still needs its own progress and readiness checks. If a streaming seek returns `0x53` on the first poll, the driver waits for two valid readings within the original deadline. A repeated exception or timeout stops the run. Playback requires a complete, verified file.

### Checking 16 records with local references

From v197, choose 16 records for the first local acquisition. Disconnect all external cables from both cards. Run A and then B, one arm per card. The driver issues an internal pulse after checking that each slot is ready. The limit is 80 ms per card, with no repeat. Each successful file needs about 406 MiB. Use the trigger list in the `.pxmanual` file to compare pulse intervals. This check does not measure an analog threshold or synchronization between cards.

Both cards completed 16 records in v219. The observation windows were 55.939 ms for A and 57.919 ms for B. The cards armed independently. In the earlier v197 hardware test, only card A completed 16 records. Card B stopped after its eighth local pulse without producing a file. The trigger list requires a complete recording.

### Inspect the clock phase tables

After front-end preparation, expand **Clock phase tables**. Open **Recorded clock phase tables** for an edge or local-reference recording with saved calibration. Each card has its own table digest prefix, VCXO phase DAC zero code and estimated step per code. Missing or invalid coefficients leave the estimate unavailable. Viewing the table does not program the DAC. The difference between two zero codes cannot tell you the delay between cards.

### Comparing four offset runs at one divisor

Version 198 adds dedicated 6, 9 and 15 second clock checks to the native host. They stay outside the normal duration menu. Open a complete recording and select the matching four runs from one card, either rounds 1–4, 5–8 or 9–12. Keep the calibration and front-end files beside each recording. The results show how each column responds to internal offset changes. They do not establish connector identity or voltage accuracy. Earlier files retain their original column definitions.

Both cards completed all 12 rounds in v220. The earlier v198 hardware run completed only the first round on both cards. The interrupted second recording on A cannot be used for a four-run comparison.

### Multiple steps on one arm

In the SD200 internal comparator test, choose 4, 8 or 16 records. Disconnect all external cables and prepare both inputs for high-impedance DC. Versions 239 through 253 require 1 Vpp and 20 MHz. One input, slope and threshold apply to the full sequence. Select a record from the trigger list to inspect its reference point. Incomplete acquisitions have no waveform to reopen. The shared two-card comparator test stays at four records.

### Checking step timestamps

The internal comparator test associates each hardware reference with its sync copy and fine timing. If the event transfer finishes but indexing fails, the stop details show the tag order. Tag 2 is the start, 3 the reference, 7 its sync copy, 5 the fine time and 4 the stop count. Tags alone do not establish a usable waveform.

### Compare internal steps across records

Open a single-card `.pxburst` recording and expand **Compare all … internal steps**. Each ADC column shows the equivalent change in the internal step, the difference from the table prediction in codes, threshold and half-step positions, and transition length. Positions are relative to each record’s hardware reference. The last row compares threshold crossings in the same record. Use the trigger list to inspect a reported record. Ranges require two valid readings. These measurements cannot calibrate timing or jitter.

### Compare four shared references

Open a four-step `.pxjoint` recording and expand the step comparison. Both ADC columns come from the selected input on A. B receives the digital reference and has its own calibration table digest. Four references give six intervals. The panel shows the largest absolute difference between corresponding intervals, in ticks. Matching intervals do not establish the relative sampling phase.

### Read the nine analog start observations

In the signed host, review three observations at baseline, three after the other input changes and three after the selected input changes. From v245 each cursor reading includes the selector readback. Use the complete state and cursor history to judge motion. A change in the low bit alone cannot prove that a trigger occurred. This check returns no waveform.

### Inspect each front-end column

After preparing the two cards, expand **Seven frames by FIFO column**. Each frame contains 24 samples per column. Check the three center means and the change from first to last. Compare the measured step with the calibration table prediction. Changes during the other input’s step use the preceding center frame as their reference. All values are in ADC codes. The short windows cannot establish voltage accuracy or crosstalk.

### Inspect a recorded front-end check

When a recording contains a calibration table and seven-frame check, expand **Recorded front end** in the device pane. Shared recordings display each card separately. Switching records preserves the original check. The seven frames precede acquisition. Refer to the acquisition settings for termination, coupling and offsets used during capture.

### Reference edges and analog start

Choose **Input edge · reference trigger** to retain samples on either side of an edge. The FPGA continues collecting samples after the comparator event. When the cards share a trigger, A provides the reference. Their relative sampling phase is unverified.

Analog start checks and analog stream start are experimental. A stationary cursor means the driver observed no start. Use **Switch to** when available, then review the channel, slope, level and record length. Changing the selection does not arm the device.

### Short record comparator

Keep the cables disconnected. Select matching 1 MΩ DC ranges and bandwidths on both inputs. After checking the front end, choose short edge records. Select the input, slope and level. Review both table-derived DAC values. Capture A before B. Each card saves two internal steps with 2,048 groups per record and the reference at zero-based index 1024. The level changes in 5 mV steps within ±4% of the span and ±40 mV. The 50 and 100 mVpp ranges allow zero only.

### Short record markers

Open a short record, choose a segment and turn on hardware trigger markers. The vertical teal line shows the estimated hardware timestamp. Diamonds mark threshold crossings derived from the board table and means of four adjacent groups. Offsets use zero-based group 1024 as the origin. Negative values indicate earlier crossings. Amber ticks indicate the 10% and 90% levels of the internal step. Unstable crossings are omitted. The internal step does not measure external signal delay.

### Stream transfer timing

Click the speedometer (**Stream timing**) in the time-domain replay toolbar to compare nominal and retained rates. The chart gives MB/s per card. The dual-card preset picker shows the total. A and B share a scale here but use separate clocks. Equal rates do not establish sample alignment. One completed block alone provides no interval for measuring the retained rate.

Hover over the time bar for a breakdown from the driver’s time origin through the end of the last read. The three colors cover time before each read (including waits and cursor checks), other time inside the read, and bus master time. The remaining time is the read deadline minus the last completion time. Verification and redraw follow separately. Simulated files carry a label.

Load a stream or a dual-card manifest and expand Transfer timing. The retained rate includes waiting time and excludes the first block and duplicate bytes. Cursor lead measures how far the writer is past the minimum safe position. Sustained growth indicates a backlog. Each window includes its bus master time. Deadline warnings extrapolate this run's pace. They do not verify longer recordings.

### Front checks in a stream

RAM recordings include front-end evidence. If you save the waveform, keep `A-front.json` or `B-front.json` beside it. For two cards, keep both files and open `AB.pxduo`. The preflight uses FIFO column order. The recording can use a different order, offset or termination. Verified raw ADC codes remain available if the matching front files are missing.

### Requests with the same comparator codes

Starting in v254, the local 4, 8 and 16 record tests support ten ranges and three bandwidths. Disconnect every lead. Use matching settings on both inputs of each card and keep both at 1 MΩ DC. Select the trigger input and slope. The panel shows the requested level, estimated trip and rearm levels, and any other requests that produce the same DAC pair. Switching between those requests leaves the hardware threshold unchanged. In replay, expand the internal step comparison to see the original settings.

### Compare hardware thresholds

Enter the target in mV, choose **Find nearest**, then expand **Compare hardware thresholds**. Two setpoints can share a trip code while using different rearm codes. The rearm level matters when a small signal needs to trigger more than once. The panel lists both kinds of matches and the next available lower and higher trip levels. Repeat the search after changing the input, front end or hysteresis. Comparing estimates does not arm a recording.

### Choose the sender for four shared steps

From v256, select A0 or A1, rising or falling, and a level from −40 to +40 mV in 5 mV steps. Disconnect all leads. Prepare both cards at 1 Vpp, 20 MHz, 1 MΩ and DC coupling. Check A’s trip and rearm values before selecting four shared steps. A changes the internal offset on the selected input. B receives four references over PXI_Trig0. On replay, expand the step comparison to see both ADC columns for that input and the six interval differences.

### View every sample of both stream inputs

Open a single or dual stream with two distinct inputs. In “Stream view”, choose “Two inputs · all samples”. Pair02 alternates L0 and L2. Pair13 alternates L1 and L3. Each trace keeps every code and the index continues across pages. Switching cards selects that card’s scale and time origin. Return to the four raw columns to inspect DMA word order.

Page and selection CSV labels preserve the divisor, column pair and unit. The nominal spacing is the divisor times 0.4 ns. Millivolt estimates need the matching front-end file. The array order matches the NI reader. Physical sampling phase, BNC mapping and voltage accuracy still need an external check.

### Preview both inputs during recording

Turn on “Show two inputs per card”. The 02 trace uses L0 and L2, while 13 uses L1 and L3. Each trace uses 7,680 readings from the latest complete window. The plot retains both extremes of each bin. The table uses the entire window for mean, peak-to-peak, AC RMS and rail counts. Preview refreshes may skip windows. Capture integrity is checked separately.

The preview falls back to four raw columns if the required clock or front-end evidence is missing. Millivolt estimates use the calibration and planned offsets of each card. Check the saved recording after capture. The input pairs do not verify the external BNC mapping.

### Show thresholds on the ADC scale

Enter an input edge target in mV, choose **Find nearest**, then expand **Show thresholds on the ADC scale**. Orange marks the trip level and blue marks rearm. Both estimates depend on the input, range, calibration and offset. The panel gives a fractional position and, within the display span, the nearest integer sample code. An analog comparator detects the edge. Margin measures the distance to the nearer end of the display span and gives no electrical limits. Previewing leaves the device disarmed.

### Export both inputs for the complete stream

Press ⇧⌘M for **In-memory recordings**. Streams with a supported two-input layout offer **Export NPY · A…** or **Export NPY · B…** for separately recorded cards. Choose **Export NPY · A+B…** for a concurrent pair. You can also click **Export complete stream as NPY…** during playback. Select a folder to check the recording and export directly from RAM. You can skip saving the original first.

The export and **Save to disk** have separate progress and cancel buttons. You can export A while continuing on B. Cancellation and name conflicts leave the RAM recording intact. Click **Show NPY export** to see the result. Use **Save to disk** separately to reopen the original recording, verify receipts or resume after quitting.

The new `.pxadc` directory contains `index.json` and one NPY array per selected card. Each row contains two signed little-endian 16-bit ADC codes in the candidate 0/2 and 1/3 layout. Each retained group supplies two rows. All pages are included, with overlapping reads counted once. The index lists the trigger source, divisor, length and available conversion coefficients. Each card keeps its own time origin. A common start does not establish sample alignment.

### Find a page in a long stream

Open a recording, expand **Complete stream** and choose an input. The band runs from the lowest to the highest code on each page. The mean includes every retained sample. Click a position to open its waveform. White marks the current page. Use **Largest p-p** to find the page with the widest range. Blue marks buffer boundaries and orange marks samples at either ADC limit. The corresponding buttons cycle through those pages. Older recordings may show four raw columns. Inspect each card separately.

### Inspect stored calibration records

After loading the calibration tables, select **Read calibration records from cache**. Each card shows separate records for external calibration and self-calibration. The header includes the first eight characters of the table digest. Dates use the stored calendar fields with no time zone conversion. Missing dates are marked. Counts and board temperatures refer to calibration and appear only when available. This action reads the cache without recalibrating the card. Earlier recordings lack these fields.

### Watch full-rate records during transfer

The embedded direct panel shows DMA progress for single-card edge, internal step and fixed-offset acquisitions. Each set of 53 verified pages produces one record preview. The dashed orange line marks the hardware reference. Select “2,048 groups around reference” to inspect the neighboring samples or fit each trace independently. Each bar spans the lowest and highest ADC code in its interval.

The preview is provisional. Wait for the checked file to open in the main plot before measuring or exporting. A timeout without an edge or a failed capture leaves no new complete waveform.

### Share a hardware reference across records

For the internal step test, disconnect all external cables and prepare both cards for 1 Vpp, 20 MHz, high impedance and DC coupling. Choose 4, 8 or 16 records per card. Check the input, slope and threshold on A. Its analog comparator detects the internal steps. B uses its own table for zero offset and receives references over the backplane.

Select AB1 through the last record on replay. Each record has 22 pages with eight ADC columns. The trigger list shows both counters per record. Fine timing is available on A. B supplies coarse ticks. The counters have independent origins. Compare elapsed ticks between the same two records on both cards. This does not measure absolute delay. The eight and sixteen record modes have been tested in simulation.

### Wait for multiple edges at fixed offsets

Disconnect all external leads and prepare both cards. Select the shared hardware edge with fixed offsets. Check the input, slope and threshold on A and the termination, coupling and offsets on both cards. B listens for references on the backplane. Choose 2, 4, 8 or 16 records per card. The wait defaults to 40 ms. From v272, select 100 or 200 ms under **Edge wait limit** and choose a holdoff from the table below. Both cards arm once. Longer waits have only been tested in simulation.

A new waveform appears only after both cards receive all references. On an incomplete wait, inspect the expiry report. Any remaining trace belongs to an earlier recording. Open AB.pxjoint and choose a record from the trigger list to view its eight ADC columns or the voltage estimates computed from each card's table. Eight and sixteen records have been tested in simulation. BNC voltage and phase between cards remain unverified.

### Browse long full-rate records

Open the complete recording, then select a record or jump from the trigger list. ScopeDesk uses validated samples in memory for page changes and estimated voltage views. Keep the source in place. Reopen the file if it is moved, replaced or changed. Full CSV exports of paired recordings verify the complete file digest before and after the operation.

### Wait for less frequent edges

Keep the external cables disconnected. In a single-card hardware edge capture, set **Next manual arm** to **Stop after this capture**. From v269, **Edge wait limit** offers 40, 100 or 200 ms for 1, 2, 4, 8 or 16 records. A longer wait leaves more time for edges to arrive at the same sample rate and record length. If any record is incomplete at the deadline, only the status is saved. Repeated arms retain the 40 ms limit. The two longer settings have only been tested offline.

### Recognize simulated full-rate recordings

A simulation badge or SIM marks a recording with an explicit fixture tag or the matching identifiers of the test devices. The marker follows the selected record, estimated mV view and panel CSV. A stored `directDMA` value describes the recording format. Check the acquisition session and file digest to establish the origin of a measurement. Older CSV files without the marker cannot establish hardware origin.

### Saved windows in segmented recordings

Expand Saved windows and select a bar to open that record at its hardware reference. A triangle marks the current selection. The readout gives the start, the exclusive end and the gap since the previous record. Each card starts at its own first saved group. Coverage is the fraction of the span from the first start to the last end that contains saved samples. Gaps do not establish a missed trigger. Times use the nominal clock.

### Open a recording from Finder

Select one SD200 file and use Open With to choose ScopeDesk or a PXIeHost build that includes ScopeDesk. Wait until the panel is idle. Keep adjacent receipts and data in the same folder. For a two-card stream, select AB.pxduo. Opening checks the complete recording. You can review it without hardware. Changing records or cards during playback does not start an acquisition.

### Export full-rate records

Open a complete recording and select Export all records as NPY below the trigger list. Each card gets an array indexed by record, sample within that record and input. The export keeps every signed ADC code, even when the display shows one page or estimated mV. A shared recording exports both cards together. Sixteen records on each card require about 676 MB.

Each record has 5,279,872 rows. The two columns alternate L0/L1 and L2/L3 respectively. Input order and BNC assignments remain unverified. The index and trigger list include hardware references. Use the card’s `scales` for estimated mV only when present. Analyze records separately and keep the original file for verification.

### Trigger filter comparison

Choose an edge source in the analog preview or open the TRIG connector preview. Expand **Trigger filter comparison** to compare DAC L and DAC H for the unfiltered, HF reject and LF reject paths using the current table. The grid compares codes only. HF rejection inverts the comparator scale, so DAC H can be smaller than DAC L. The TRIG connector cannot combine AC coupling with LF rejection. Input bandwidth has a separate control. Comparing codes leaves the capture configuration intact and sends no commands to the card.

### TRIG connector preview

Click **TRIG** on a two-input 5160 in the chassis diagram. Drag the scale vertically or enter a level in whole mV. An orange dashed line represents a lone requested level. With manual hysteresis, shading shows the available drag range and the purple dashed line shows the requested return level. If changing direction or impedance makes a value invalid, enter a new value or drag again.

With a verified calibration table, the dot marks the request and the solid and dashed lines show the estimated trip and rearm levels. When offline, choose **Open saved table…** and select an archive for the same card label. Check the saved table’s version and digest. Closing the archive restores the current table if available. Otherwise the view returns to requested levels.

This read-only preview leaves termination and the acquisition trigger source unchanged. Select CH0 or CH1 on the right to return to the corresponding input. To trigger from TRIG on a module supporting front-panel routing, open **Hardware trigger** (Shift-Command-T) and select **TRIG**. The recorded traces are still CH 0 and CH 1.

In the SD200 panel for the two-input PXIe-5160, select “Preview analog settings from cache” or open a recording with a calibration table. Expand “TRIG connector · preview” and check the card letter and digest. A saved table supports estimates only. The preview does not establish which trigger a recording used or modify the recording.

Choose 1 MΩ or 50 Ω, DC or AC and an edge. Enter the trip level in whole mV, for example `40`. The ranges are ±5000 mV and ±2500 mV respectively. Use default hysteresis or clear the checkbox and enter a positive whole width. Keep the requested return level within range as well. The estimated separation includes the comparator margin and quantization.

For a rising edge the high threshold trips and a return to the low threshold rearms. For a falling edge the order reverses. “Same trip code” lists equivalent integer settings. The rearm code may still change. “Lower code” and “Higher code” jump to the nearest different trip code. Each card has its own independent controls and table.

The preview is read-only. It leaves termination and arming untouched and adds no waveform channel. The delay coefficient comes from the table. External signals, cabling, sensitivity and trigger accuracy still require physical verification.

### Interleave preview

Full-rate `.pxdepth` and `.pxfast` files open as four raw columns. Choose Interleave preview to inspect two possible sequences. Within each group, Pair01 takes L0 then L1, and Pair23 takes L2 then L3. Each pair has 5,279,872 codes. On page 11 the reference group starts at local index 160,000. Your choice stays in effect when you turn pages or switch records on the same card. Opening a new file restores the four columns.

Correlation with the inputs disconnected supports this ordering. Verification with a known signal is pending. You may see a baseline difference between even and odd codes. CSV exports retain the sample index and both code values. The preview assigns no BNC names or volts. Short records and divided streams retain their four-column layout.

### Edge position within a group

Open a recording with an analog hardware trigger. The panel shows the trigger card, the TDC fraction within the reference group and its nominal time offset. From the second record it also shows the interval since the preceding edge on that card. If a code falls outside the saved table range, the panel shows the raw code and the limit used.

For a single card, select Nominal time axis and then Time zero at estimated edge. Changing records recalculates the origin. Paging keeps the setting and the page CSV uses that origin. For a joint trigger only A has a TDC reading. Both cards keep their own reference groups. The times omit clock error and analog path delay and cannot establish absolute skew between cards.

### Nominal time axis

Select Nominal time axis for cursors, measurements and spectra at the programmed rate. The four columns of a full-rate record share a 0.8 ns group interval. Interleave preview places consecutive candidate codes 0.4 ns apart. Divided streams and short analog captures use the group interval computed from the stored divisor. By default, time zero marks the start of the reference group, or the first retained group for a stream. The header marks the rate as nominal. New recordings open with indices.

For a stream, you can also compare write cursor speed with the Mac clock. Their relative difference cannot calibrate either clock. The fit and table delay do not change the axis. Changing time zero preserves the original samples. CSV exports start with `nominal_time_s` or `sample`. The `_signed10` suffix preserves codes from −512 to 511. ScopeDesk can reopen either file.

## Hardware diagnostics and limits

`ScopeFrame.cached` reads only the current binding's cache through the installed `/Applications/PXIeHost.app/Contents/MacOS/PXIeHost`. The standalone app uses the fixed commands `fifo A normal`, `fifo A pattern`, and `dma-wave A`. Substitute `B` for the second card. A missing host, empty cache, failure status, short read, or pattern mismatch fails the call. It never triggers a new capture or falls back to simulation. Refreshing may return the same frame. MCP cannot pass arbitrary host commands.

FIFO checks cover the card, source, frame number, word count, and `code = (word & 1023) XOR 512` for each word. Different lanes may have different baselines. Periodicity in an interleaved stream need not come from an external signal. Host DMA pattern checks cover complete four-lane periods and the remainder. The display keeps raw words. The full driver workspace documents the experiments in `docs/fifo.md` and `docs/finite.md`.

Normal DMA requires an explicit `normalADC` label from the host, valid transfer and word count, zero in the six low bits, a matching count of distinct codes with at least two values, and exclusion of internal patterns. The default conversion is `Int16(bitPattern: word) >> 6`. Raw-word mode applies the same checks. Bare RAW has unknown provenance and always uses word units. Signed-code CSV headers include `DMA_signed10` or `L0_signed10`. Averages use the `mean-signed10` suffix. These records lack verified voltage calibration, physical channels, and sampling intervals.

Saved host waveform JSON is limited to 1 MiB. The same checks apply as for the cache, with the source marked as a file. Each DMA report covers one slot. `dmaRecord` identifies the hardware record and `slotStartBytes` its start. A single report still opens as file record 1. The app shows card, slot, and source above the plot. The read-only `dma-wave` command reads the first slot. Open the corresponding JSON to review the second.

A 16640-byte DMA report retains the full transfer window, or 2080 points per lane. The app checks both 65536-byte buffer length fields, 2080 returned 64-bit words, and the slot and window boundaries. `slotOffsetBytes` is a 128-byte-aligned offset within the slot. `windowStartBytes` is the slot start plus that offset. For slot 2 starting at 262144 with offset 1920, the window starts at byte 264064. All sample indices stay relative to this transfer. One report lacks the event timestamps needed to locate the trigger, so the app preserves the entire window.

The dual-card status check reads registry information saved by the host. It shows internal patterns, offset response, normal FIFO, and DMA readback separately. The single 96-word action appears only after identity, alignment, pattern, offset-response, and existing normal short-record checks pass on both cards and the target's sequence in this binding is below 64. Disconnect all inputs for this experiment. Each action needs local confirmation and replaces the corresponding normal-record cache. The app checks identity and sequence again, and the host checks the device independently. Failure or timeout never causes an automatic retry. MCP offers cache queries only.

## Offline verification

Run `bash ScopeDesk/test.sh` at the repository root. Acquisition tests use synthetic archives, stand-in host processes, and temporary CSV files. They cover input validation, errors, consistency across pages, damaged digests, index offsets, export and reload, and process timeouts. If historical files from v12…v14, v28, v31, and v35…v45 are present, tests check their formats and compare each raw DMA word to the host report. No physical card is opened.

## Running and recording

After choosing a mode in **Acquire**, click Single (⇧⌘R) or Run (⌘R). Press ⌘R again to stop and retain the last complete frame. Interrupting a single averaged capture discards any incomplete group. Hardware runs require explicit read-only cache monitoring. The app polls every 0.5 s, skips duplicates in history, and stops if the card identity changes or the host reports an error. Hardware offers Sample and Peak only.

| Mode | Behavior and limits |
| --- | --- |
| Sample | Use every input sample on the page. |
| Peak (peak detection) | Group 2…2 million samples and shade the span from minimum to maximum in time. Zooming out can combine whole groups. Hover to inspect extrema and times on the primary channel. Measurements and raw CSV use all samples. Primary-channel peak CSV regroups from the measurement start, retaining source indices and the actual final group length. Peaks missed before sampling cannot be recovered. |
| Average | Average matching channels and page-local indices across 2…256 frames on the first frame's axis. Simulation fixes phase and changes the noise seed. Segmented files use the same offset in each segment. A single segment supplies consecutive equal-length pages. Follow uses new versions only. Verify phase alignment. Raw-code mean CSV keeps fractions with `mean-code` or `mean-word` suffixes. |
| Roll | Keep the most recent 16…2 million points and bypass trigger search. Simulation and ordinary playback append up to 1/8 of the window at a time. Follow appends whole pages. A clock, index, or segment discontinuity clears the old window and increments the reset count. |

AutoScale (⌘U) clears manual gain and offset, restores separate lanes, fits about three primary-channel cycles, and repositions the cursors. With high period jitter it tries wider hysteresis. Without a stable period it shows the full record. For an original input it also sets the software trigger source and midpoint level. The card configuration is unchanged.

Snapshots record peak width, average count, or roll depth. Recording counts input pages before processing. Each average consumes several pages. History and live sharing use the processed display frame.

Ordinary playback reads ahead by segment, up to 2 million samples per channel. It slices small pages from validated data and stops if the source changes before the next batch. Follow checks for updates separately. You can change selections or analysis views while waiting.

When following DMA reports, a change in card, slot, slot offset, or transfer length restarts Roll and stops the current average group. Hover over the window start above the plot for the offset within the slot.

**RF averaging can check only recorded settings.** Average, MCP `scope_average`, and Roll share a frequency-band check. Centers must match. If only one is known, the frames cannot combine. SigMF also requires the same data type. For DDC, checks include inputs and I/Q order, LO and phase, bandwidth, filter settings, original stride, and current decimation. A conflicting frame raises an error before entering the mean. If both centers are unknown, index-based averaging remains available. Verify band and phase alignment yourself, especially for unknown tuning or complex phase lost during math projection.

Average uses local indices and the first frame's time axis and source coordinates. Page starts, absolute times, and parent indices may differ. Ordinary playback can average different segments of the same band. Following a filename also requires stable source, format, and record number. For example, two captures of record 1 can start at different positions, but retuning from 91 to 92 MHz stops the group.

When replaying a [DDC](DDC.md) or projected `M` snapshot in Roll, `sourceFirst` and `inputFirst` point to the first retained sample. `rangeFirst` and `rangeCount` describe the equivalent parent selection covering the whole window. Filter overlap at a page boundary counts once. If a page exceeds capacity, the window retains its tail and updates the starting sample and time.

Roll checks RF continuity using both the rounded start and `startCorrection.residualS`. At 2³² seconds and 1 MS/s, rounding alone can make adjacent pages appear almost a sample apart. Keeping the low part avoids false gaps and preserves phase for later mixing. Roll resets on a changed or lost center, incompatible DDC source strides or parent coordinates, or a different SigMF capture or data type. Separate captures stay separate even with consecutive indices.

For segmented PXCAP playback, CaptureArchive validates the entire archive on first access. On the second cross-segment read, ScopeDesk checks the whole digest and builds a SHA-256 index with one entry per MiB. Subsequent reads check file identity and block digests before retrieving channels and trigger times by segment. Restarting playback repeats validation. Initial verification may temporarily use memory comparable to the entire archive.

- In simulation, Single acquires a page. Run generates successive source indices. The refresh rate caps display updates, while the sample rate defines simulated time. After stopping, recall up to 20 frames in History, subject to 8 million input samples in total.
- In file mode set record number, offset within the record, and page limit. Ordinary playback reads sequentially through the last segment. To follow whole pages from another program, enable following the latest version at that filename and click Follow. The writer should complete and close the new file before atomically replacing the target in the same directory. Keep format and selection settings stable. Missing files, validation failures, or incomplete pages stop the run. Updates between polls may be skipped. Keep a source archive if every version matters.
- In simulation or file mode, enable continuous recording and choose a frame limit and parent folder. ScopeDesk creates a private folder and writes raw input pages as `000001.scope`, `000002.scope`, and so on, retaining all input channels before viewport cropping or derived channels. It refuses to overwrite collisions and stops if free space falls below one frame plus 128 MiB. Each frame has `8 × channels × samples per channel` payload bytes. Open individual snapshots or pass the recording directory to MCP as `--root`.
- Raw CSV retains source time. Triggered records can also use a trigger-relative time CSV. A selection's JSON report includes units, measurements, trigger, cursors, enabled comparisons, and spectral peaks or histogram. FFT can export full-band linear amplitudes to CSV. A snapshot keeps the true interval of one point. A single-row timed CSV cannot recover the sample rate.
- The Analyzer view exports bins, waterfall cells, or zero-span powers by segment. I/Q and VSA export sample readings and symbol errors respectively. Use [SigMF](SigMF.md) for two raw I/Q channels in the current measurement range. Use `.scope` for cascaded DDC metadata and mapping to the original input.
