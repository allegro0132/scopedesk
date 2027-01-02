# ScopeDesk oscilloscope workbench

Open ScopeDesk in Applications. The signed app includes its DriverKit extension. If prompted, choose Enable driver and approve the extension in System Settings.

Check modules in the group bar at the bottom of **Live**. Software trigger starts rolling acquisition on entry. Hardware trigger waits for Single or Continuous. One module forms a group automatically. Use independent capture, a shared trigger or two-module phase sync with a single zoom range and cursor. See [One module or an acquisition group](Docs/Acquisition.md#one-module-or-an-acquisition-group).

With automatic connection enabled, ScopeDesk selects all supported modules on the first scan, initializes them and starts Live. Signal cables can stay connected. New rolling groups default to 20 MS/s (80 MB/s) and 32 MiB per module at 1 Vpp, 20 MHz, DC, 1 MΩ. Stopping, rescanning or waking the Mac does not restart capture.

Automatic setup verifies calibration tables and ADC trims and skips the unloaded bias sweep. Live uses each input’s stored gain and offset to display mV or V. Open **… → Calibration and temperature** to check the EEPROM table, ADC trims and last board temperature with its timestamp. The sensor is read before Live, never during DMA. Stop Live to refresh. A difference greater than 3 °C from the stored self-calibration temperature prompts a check. This does not certify absolute accuracy. In the Live toolbar, choose **Hardware trigger**. Rolling capture stops and its history stays in RAM. Select a card and CH 0, CH 1, TRIG or PFI input, then choose Continuous or Single. To verify all four inputs, stop Live and choose **Hardware → Full self-test**. Disconnect probes, signals, trigger and external clock cables on both cards before confirming. Keep the chassis connected.

Without cards, the device view waits for a connection. Open a recording or use **Debug** for simulated signals. Connecting later or rescanning does not start capture automatically.

If a device check fails, choose **Reset** to release both idle driver sessions. After a reset or reconnection, wait for both cards and choose **Start Live**. A reset is unavailable while DMA resources are held.

## Analyze a running capture

Choose **Live** for a rolling waveform or a fixed sample count, and **Buffer** for hardware-triggered segments. Both use the main ScopeDesk workspace. Choose a plot in the toolbar to open its analysis controls. The switch next to the run buttons in Live selects the software or hardware trigger. **Acquire** shows the hardware trigger status. With v415, a passively prepared module supports **Circular Buffer**, **Stop When Full** and **Single** at all 15 record lengths. The largest record occupies all 2 GiB and rearms after readout. Use **Record Live** to save the records held in memory. **Time** returns to acquisition controls. Select **Bus** next to **Counter** for digital traces, protocol settings and decoded events. Select another analysis tab to switch views. The decode range and analog measurement range are independent. **Hold display** freezes the analysis frame. **Stop** ends acquisition. Export uses the selected frame and measurement range.

With the pointer over a plot, swipe horizontally with three fingers to switch analysis views without interrupting acquisition or recording. Option–Left and Option–Right also work. On Time and Bus plots, pinch to zoom and slide two fingers horizontally to pan the enlarged trace. Double-tap with two fingers to zoom at the pointer or restore the full span. Swipe and Smart Zoom depend on macOS trackpad settings.

On the Time plot, select a channel and slide two fingers vertically to change volts per division. You can also use the zoom buttons under Acquire → Vertical. Manual zoom holds the scale until you select Reset. The hardware input range and original samples stay unchanged.

Choose **Analysis window** above the plot to analyze the latest samples per input. The default is 65,536, with choices from 4,096 up to the memory capacity per input. Shared start uses only samples retained on all modules. Use **History** to see the entire window of the selected module.

### Record in Live

Use **Acquire** to resize the selected module’s RAM window in independent mode, or every module together in shared-start mode. The minimum per card is 1 MiB at 4, 20, 80 or 125 MB/s and 16 MiB at 200 MB/s or higher. Growing preserves existing data. Shrinking asks for confirmation and keeps the newest data. Finish any clip copy or recording before resizing.

**Find triggers** searches raw samples within the analysis window. Spectrum uses that window by default. Above 1,048,576 samples, the spectrum may use regularly spaced samples and show aliasing. Press ⌘0 to see the entire analysis window. Changing this window leaves recording and memory capacity unchanged.

The trigger slider covers the analysis window. The top ↔T handle spans the visible plot. Drag to preview the trigger line, then release to search for a new event. The overview and plot align to the same event. Areas outside the analysis window stay blank. In free run, the overview follows acquisition order.

Drag the plot or overview to change the time offset from the trigger. Live continues updating, with the view limited to the retained samples. An arrow points to an offscreen trigger. Click **Follow latest samples** to clear the offset or **Hold display** to pause the display.

Live uses the analysis window to set the vertical scale and initial trigger level. In free run, enlarge the window to include a complete cycle. Click **50%** to use the midpoint of the levels or **Auto setup once** to set hysteresis and vertical scale as well. Refreshing the display preserves manual trigger levels.

Open **Record Live** to choose a recording type. **Stop recording** closes the recording and leaves Live running. **Stop Live** ends acquisition and finishes any active recording.

| Choice | What ScopeDesk keeps |
| --- | --- |
| Capture history | The measurement range, including the visible window or cursor interval if selected. In **Acquire**, choose a point count and position for raw ADC codes. Save the clip as a `.scope` file before taking another. |
| Timed recording | New samples from the next acknowledged block for the chosen duration. The final block is trimmed to the nearest two-sample group. |
| Record by sample count | Records new data to a `.scope` file until each input reaches the chosen count. Live continues running. |
| Continuous recording | New samples until you stop recording. The file can span many turns of the rolling window. |

Choose a new `.scope` filename. For a shared start with exactly P2 and P3, the file contains all four inputs. For independent sampling or any other group, it contains both inputs on the analysis module selected when recording started. Stopping Live freezes the last frame. Open **History** to review all samples still in RAM for this group. Drag the window, choose a sample count per input and click **Analyze**. Starting the group again or quitting releases this temporary history. To keep a separate group recording, choose **Record Live → Keep group recording on stop** during the run. Then stop Live and save the group as a `.pxgroup` package in **Record Live → View recordings**. ScopeDesk publishes the file when recording stops. Double-click it in Finder, choose **Open**, or select **Open last recording**. Use the slider to seek or **Play** to advance through analysis pages. Playback checks each block as it is read. It does not load the entire recording into memory.

**Export recording** writes the full recording as NPY or CSV. The NPY array has one row per sample time, with two signed 16-bit ADC codes per card, A before B. CSV includes a nominal time column. **Export** in the analysis toolbar saves just the selected range. Selection NPY uses double precision to preserve scaled values. Older single-frame `.scope` snapshots remain readable.

Choose a disk that can sustain the combined input rate. At 200 MB/s per card, two cards need about 24 GB per minute. If the writer falls behind the ring, recording ends at the last common contiguous group. Check for an interruption warning before using the result. The app can still open legacy Stream recordings.

### Continuous PFI 1 output

Use **… → PFI 1 square wave** in Hardware or Live. A+B Live supports independent switches and simultaneous output. If both are on, stopping Live releases both. With a compatible driver, automatic Live supports PFI 1 without a full self-test. Use a 10× high-impedance probe and connect ground first. Disconnect other sources and terminators. Never join outputs or drive a 50 Ω input directly.

The nominal 1 kHz, 50% source can be switched during Live without stopping acquisition. For a single capture, enable output before choosing **Record by sample count**. At 50 MS/s, 262144 points span about 5.24 ms. The driver releases and re-arms the route across acquisition transitions, so phase continuity is not guaranteed. The switch reports driver state, not measured voltage. Edge segments require output off. The original 64 ms test remains available on the PFI 1 jack.

### Single capture in Live

With Live stopped, choose **Live → Record by sample count**. Select 8192, 32768, 65536, 131072, 262144 or 524288 samples per input to start immediately at the selected Live rate. The result opens as a clip and preserves Live history. Save the clip before replacing it. Driver v306 offers 16 single-card rates (1–166.67 MS/s) and eight dual-card rates (1–69.44 MS/s).

### Set up Buffer

Buffer copies the Live connection settings per channel. Adjust them if needed and choose **Start capture**. Live uses 1 MΩ. The 50 Ω and shared edge tests require disconnected cables. Wiring is user-declared. Check ratings and grounding; external levels and triggering remain unverified. Levels refer to the card input, with a separate tip threshold estimate for 10× probes.

**Edge segments** runs at a fixed nominal 2.5 GS/s per input. Live edge alignment supplies the trigger input and slope when available. A calibrated level within range is rounded to the nearest hardware step. Check the displayed trigger settings. Change the segment count, pre-trigger or level directly, or expand **Advanced options** in the sidebar. Use the same start button after editing.

ScopeDesk starts in Live by default. With driver v305, switching to hardware-triggered single-card Buffer stops Live and keeps its history in RAM. Finish the Buffer transfer or wait for the trigger timeout, then choose **Live** and **Restart Live**. Both paths reuse the same verified driver connection with the Live front-end preset. Save any history you need before replacing it. Choose **Hardware** to inspect the controller, ports and input settings.

Change the memory window from the acquisition panel during Live. Recording and clip copying temporarily lock the size. To change the card or rate, stop Live, edit **Next Live capture** and choose **Restart Live**. Save any unsaved history you want to keep first. Use **Hardware** to inspect the devices.

## Start with the device view

Choose [Open acquisition recording…](Docs/Acquisition.md#acquisition-recording-playback-and-input-drafts) in **File** or **Record Live** (⇧⌘O) to review single-card and multi-card recordings and their input settings.

Open [Devices](Docs/Acquisition.md#automatic-discovery-and-device-settings) to inspect the PXIe-8379 or select a connector on a PXIe-5160. See [Four shared internal steps](Docs/Acquisition.md#four-shared-internal-steps) for thresholds, group recording and playback after a stop.

## Interface language

Click the globe in the main window, or press ⌘, to open **Settings > Interface Language**. Choose **System Default**, **English**, or **简体中文** (Simplified Chinese). Changes apply immediately to the workbench and this guide. Your selection is saved for ScopeDesk only. Acquisitions, cursors and analysis settings stay in place.

**System Default** follows the first English or Chinese entry in your macOS language list. All Chinese variants use Simplified Chinese. Other languages fall back to English if there is no match. macOS controls its own menus and file dialogs. Hover over a translated protocol field to see its original MCP key.

## Try an example

| Task | What to do and what to expect |
| --- | --- |
| Waveforms and phase | Choose Debug > Four-Channel Simulator. Use ⌘R to start or stop and ⌘U to autoscale. Switch to XY. A1 leads A0 by about 60°. |
| Spectrum analyzer | Open Debug > RF and Vector > Three carriers and a sweep. Look for about 3.98 dBm at 1 MHz and adjacent channels at −20 and −30 dBc. In Zero span, set the band to 350000…410000 Hz to see when the sweep enters the band twice. |
| I/Q | Choose Debug > RF and Vector > I/Q · AM and FM. Switch the trend between Envelope, Instantaneous frequency, and Phase. The mean frequency is about 125 kHz. |
| IF demodulation | Choose Debug > RF and Vector > 16-QAM · 1 MHz IF, then DDC → VSA. This converts 4 MS/s real samples to 1 MS/s complex baseband. Recover the constellation at 100 ksym/s. The first frame has about +420 Hz offset and 0.29% RMS EVM. |
| Digital multimeter | Choose Debug > Digital Multimeter · Supply Ripple. Switch between DC mean and true AC RMS. Use REL to set zero or HOLD to freeze the reading. |
| Frequency counter | Choose Debug > Frequency Counter · Sweep. Check frequency error with a 1 ms gate. Click an orange outlier to inspect a window outside ±15,000 ppm. |
| Audio | Choose Debug > Audio Test Tone · Harmonics and Noise. A0 has about 1.118% THD. Select H2 and H3 to check the −40 and −46 dBc lines. |
| Digital audio | Choose Debug > Digital Audio > TDM, then Extract PCM → Audio. The fundamentals of PCM0…PCM3 are 750, 1500, 2250, and 3000 Hz. Use Bus word to inspect the word at the cursor or return to its event in Logic. |
| PWM | Choose Debug > PWM Modulation. The first frame contains 80 complete cycles. Apply the 25%–75% limits, show only violations, and click a cycle to locate it in time. |
| Signal integrity | Choose Debug > NRZ Eye and TIE. Inspect the eye at about 25 kbit/s. Use the TIE trend to locate the largest error. Set the mask to 0.96 UI wide and 90% high to see violations. |
| Protocols | Choose Debug > Serial and Automotive > CAN FD. You should see two data frames. Click Auto detect to check the protocol, pins, and rate. Select an event to inspect its fields, bytes, and checks. |
| Agent access | In the MCP panel, click Publish range and copy the configuration to your client. Ask the agent to open the shared snapshot, reuse `analysis`, and fetch samples only near the anomaly. |

Open **Help > Help for Current View** to go directly to the active measurement or protocol. Search the guide by title or body text, and copy commands and example calls from the page.

**Integrated edition**  Signed PXIeHost can include the full ScopeDesk interface. Check for “Direct DriverKit connection” in the device panel. The integrated app calls the driver in the same process. The standalone app can still acquire through the signed local host. The MCP service is built separately.

**SD200 on Mac**  Choose Devices or SD200 in the toolbar to see the chassis, connection state and [input settings](Docs/Acquisition.md#automatic-discovery-and-device-settings). Select CLK IN, CLK OUT, PFI 0 or PFI 1 on the module to review SMB jack functions. PFI 1 can check a saved stream for a 1 kHz square wave with the output disabled. The desktop uses a signed PXIeHost for preparation, full-rate segmented captures, a shared trigger, full-record transfers and decimated continuous recording. Leave both cards disconnected from all inputs, probes, external clocks and trigger cables. Open `vNN-session.json`, `.pxdepth` or `.pxstream` to play back data. The four ADC word positions have no verified BNC mapping, voltage scale or absolute timebase. Matching intervals under a shared backplane trigger cannot establish analog aperture skew. See [direct capture and playback](Docs/Acquisition.md#native-sd200-capture-and-playback). MCP retains read-only access to hardware.

**Analog preparation**  In the signed host, version 103 offers 1, 2, 5 or 10 Vpp per card. Keep all cables disconnected. One action reads both calibration tables, applies ADC trims and tests each front end before you select a trigger. Playback can switch between cards and rounds.

**Manual full-rate rounds**  Version 101 allows up to four rounds per driver binding with all cables disconnected. Capture A and then B. After both succeed, start a new round in a separate folder. Each card records two segments per round.

**Full-rate analog records**  Version 99 captured two full-rate analog records per card using internal bias steps. All 88 pages were checked on replay from the two `.pxfast` files.

**Shared analog edge**  Prepare both cards in the signed host, select the rising edge on A0, then review two records with eight raw DMA columns aligned at each card’s reference. See [shared capture](Docs/Acquisition.md#shared-analog-edge-on-two-cards).

**Analog settings and edge capture**  After both cards are prepared, read each calibration table once. Preview offset and comparator settings using the signed host cache. The disconnected tests use internal bias steps. Version 98 recorded two rising edges on A0 and two falling edges on B1 with the 1 MΩ, DC, 1 Vpp, 20 MHz setting. Open `.pxedge` for short windows or `.pxfast` for full-rate records. See [Acquisition](Docs/Acquisition.md#native-sd200-capture-and-playback).

## Build and launch

Use an Apple Silicon Mac running macOS 13 or later with a full installation of Xcode and its macOS SDK. The build uses Python 3 and its standard library to generate the translation catalog. No third-party Python packages are needed. Run these commands from the repository root. The scripts use `/Applications/Xcode.app` unless you set `DEVELOPER_DIR`.

```sh
bash ScopeDesk/build.sh
open build/ScopeDesk/ScopeDesk.app
```

The app uses a local ad hoc signature and includes `Contents/MacOS/scopedesk-mcp`. The build also produces `build/ScopeDesk/scopedesk-mcp`. To build the server alone, run `bash ScopeDesk/build.sh --mcp-only`. Building leaves PXIeHost and the system extension untouched.

## Make your first measurement

1. Inspect the simulated sine on A0. The default is 1 MS/s with 8192 samples per channel. A0 is 1 kHz and about 2 V peak-to-peak. Click Single for the next page or use ⌘R to start and stop a run. The refresh rate controls screen updates.
2. Click a channel name to select the primary channel. Toggle the eye icon to show or hide a trace. Choose separate lanes or an overlay. Pinch to zoom and drag the plot or the overview below it to pan. Enable cursors and drag the nearest one to read Δt, its reciprocal, and the amplitude difference.
3. In Trigger, select a rising edge, falling edge, positive pulse width, or negative pulse width. Set threshold, hysteresis, pretrigger, delay, and holdoff. Search for triggers and step through the matches. Software triggering operates on samples already acquired.
   After setup each frame uses the selected level. Live keeps the displayed duration unchanged when a trigger is found, lost or reacquired. Capture length sets the number of samples in each trigger record. Dragging ↔T clears delay. Click the percentage to center the event. The 50% button beside Level only adjusts the threshold.

   Select a channel by its label or click its stacked trace. Drag a label or trace vertically to reorder stacked lanes or shift the selected overlay trace. Setup and AutoScale preserve the layout. Open Trigger and drag ↕ on the right to change the level or ↔T at the top to change the trigger position. Each input keeps its settings. One source aligns all traces at a time. Pinch to zoom the time axis. Live retains zoom and pan across frames. Press ⌘0 to restore the full page.

   Choose mV, V, %FS or FS in **Settings → Waveform units** or the globe menu. The saved preference applies to waveforms, cursors, triggers and measurements. Uncalibrated signed 10-bit inputs default to %FS. Changing units preserves recorded samples.

   The Live overview spans all retained data, limited to common history for two cards. Pinch to zoom, drag the selection to inspect any interval, or press ⌘0 to see everything. Choose Follow latest samples to return to the end. The maximum duration is memory per card divided by its data rate.

   Outside the time view, Live analysis uses the entire retained interval for the Record gate and refreshes at most four times per second. Choose Time view or Between cursors to analyze raw samples after zooming in. Bus decoding has its own gate.

   Selections up to two million samples use every raw sample. Longer selections show a peak envelope. Minimum, maximum, mean and RMS include all samples. Timing, spectrum and waveform export use raw samples at the stride shown in the header. To avoid aliasing, zoom in to two million samples or fewer.

   **Trigger → Auto setup once** checks the trigger source first, then the other inputs if needed. It selects an edge or narrow pulse, threshold, hysteresis, holdoff and vertical scale. Page size, horizontal zoom, pan and trigger position stay unchanged. If the current page lacks a stable period, Live checks up to 16 ms of history in the background, capped at one million samples per input. Hold and playback use the current page. If no stable period is found, settings stay unchanged.

   Live keeps the running hardware clock. Setup selects a supported rate for the next start, targeting at least 512 points per cycle and 32 per narrow pulse. You can change it after stopping. The hardware input stays at 1 Vpp. Display zoom cannot recover clipping or aliasing.
4. Set the measurement and export range to the record, the visible time span, or the region between cursors. In FFT, drag horizontally to read band RMS and the strongest bin. Choose Analyzer for segment averaging, two-sided spectra, or power. XY plots paired samples or density from the same frame. Above 32,768 samples it automatically shows the density of the full selection. The histogram also uses the entire selection.
5. In Analyze, choose Pin full page of A0 under Reference waveform. Select A1 and set Max lag to 250 samples. In the default simulation A0 lags A1 by about 167 µs. You can also subtract the signals and analyze or export the difference as M.
6. Use ⌘O to open a file and ⇧⌘R to read once. Export CSV, a lossless snapshot, a measurement report, or FFT amplitudes. Stop a run before switching history frames. Recording uses its own directory. Follow mode observes the latest complete version at each refresh and can skip intermediate updates.

## Acquisition and analysis

- [Acquisition, input formats, and recording](Docs/Acquisition.md) covers simulation, CSV, JSON, PXCAP, RAW, WAV, [SigMF](Docs/SigMF.md), and lossless snapshots. Peak detection retains the value and location of both extrema in each group. Average combines 2…256 frames. Roll keeps up to 2 million recent samples. Replay files page by page or follow updates.
- The [spectrum analyzer](Docs/RFSpectrum.md) offers segment averaging, cross-page HOLD, waterfall, zero span, A/B markers, RBW, power spectral density, occupied bandwidth, and adjacent-channel power ratios. dBm requires a voltage signal in V and a specified load impedance. Verify the voltage calibration and the actual load.
- [Digital downconversion](Docs/DDC.md) mixes, filters, and decimates real IF or complex baseband. [I/Q analysis](Docs/IQ.md) shows the complex trajectory, envelope, and phase. [VSA](Docs/VSA.md) recovers timing and carrier for BPSK, QPSK, 8-PSK, and 16/64/256-QAM at a known symbol rate. Read the constellation, error vectors, EVM, and MER. Decision-directed EVM cannot establish bit correctness.
- [Measurements, filters, correlation, and FFT](Docs/Analysis.md) and [XY Lissajous plots](Docs/XY.md) explain time and frequency measurements, two-channel comparisons, units, and limits.
- [WAV input and export](Docs/WaveAudio.md) supports 1…8 PCM or floating-point channels. Export the measurement range as Float64 WAV, preserving floating-point amplitudes above full scale.
- [Single-tone audio analysis](Docs/Audio.md) provides fundamental fitting, a harmonic table, THD, THD+N, SNR, SINAD, in-band noise, and clipping indications. Use a linear or logarithmic frequency axis, drag to zoom, and select or export harmonics.
- [Digital multimeter and frequency counter](Docs/Meters.md) provides 12 meter modes and 10 frequency and timing modes, window and frame trends, limits, HOLD, REL, and full CSV readings. Current, resistance, continuity, and diode measurements need known external parameters. The software supplies no excitation.
- [PWM and signal integrity](Docs/SignalAnalysis.md) covers duty cycle, frequency, pulse width, 10%–90% edges, slew rate, overshoot, undershoot, noise, NRZ eyes, TIE, and rectangular masks. Export all matching cycles, TIE per edge, and violation intervals. The eye helps diagnose sampled signals and cannot certify protocol compliance. Reproduce the examples with [offline sources](Docs/SignalDemo.md).
- [I²S, LJ, RJ, and TDM](Docs/SerialAudio.md) support independent sampling edge, sync polarity, slot width, and word length. All four long examples contain 1024 PCM frames at 48 kHz.
- [FlexRay](Docs/FlexRay.md) checks header and frame CRCs. [MIL-STD-1553](Docs/MIL1553.md) and [ARINC 429](Docs/ARINC429.md) decode messages and words from one three-level signal or two polarity flags.
- The [logic analyzer](Docs/Logic.md) has 29 protocols and higher-level decoders, threshold and hysteresis controls, ranked candidates, pin assignment, a timeline, first-error navigation, field inspection, and full event CSV export. Check the candidates and pins when multiple protocols share the same electrical signaling.

| Application | Protocols and decoders |
| --- | --- |
| Serial, automotive, industrial | [UART, RS-232, LIN](Docs/Serial.md), [CAN](Docs/CAN.md), [ISO CAN FD](Docs/CANFD.md), [FlexRay](Docs/FlexRay.md), [Modbus RTU, DMX512](Docs/Industrial.md) |
| Avionics | [MIL-STD-1553](Docs/MIL1553.md), [ARINC 429](Docs/ARINC429.md) |
| Peripherals and audio | [I²C, SPI](Docs/Synchronous.md), [1-Wire](Docs/Peripheral.md), [I²S, LJ, RJ, TDM](Docs/SerialAudio.md), [NEC, WS2812](Docs/PulseCodes.md) |
| USB and power | [USB LS, USB FS](Docs/USB.md), [USB-C PD](Docs/PowerDelivery.md) |
| Debug and trace | [SWD, JTAG](Docs/DebugPort.md), [SWO](Docs/TracePort.md) |
| Storage and power management | [SPI Flash](Docs/SPIFlash.md), [I²C registers, SMBus, PMBus](Docs/Management.md) |

## Give an agent access to data

1. Select the channel and measurement range, open MCP, and publish the current range. By default the snapshot contains every input channel in the selection, including hidden traces. If math is enabled, you can publish M alone.
2. Copy the Codex TOML or JSON launch configuration into your client settings. The copied configuration enables `--shared` for the latest local snapshot. The standalone MCP server uses English. The language preference applies to the desktop app. Without arguments the server exposes only simulation. Use `--root` to grant access to a dedicated file directory and `--cache` for hardware caches.
3. For example, ask the agent “Use scopedesk to open the latest shared snapshot. Compare frequency and RMS on A0 and A1. Locate the first rising edge and return only the 32 samples around it. If the timebase is unknown, report sample indices and original units only.”

With **Share the latest frame on next run** enabled, poll with `ifChanged`. Each frame ID identifies an immutable page. A complete snapshot can carry the current measurement range and a suggested call. See [Reusing workbench analysis settings](Docs/MCP.md#reusing-workbench-analysis-settings).

| Tools | Use |
| --- | --- |
| `scope_list`, `scope_open`, `scope_close` | Discover sources, open and release immutable frames, and poll a shared snapshot with `ifChanged`. |
| `scope_measure`, `scope_events` | Read statistics, periods, pulse widths, jitter, and trigger records. |
| `scope_samples`, `scope_average` | Request display bins, fixed-width extrema, paged raw samples, or pointwise means of 2…8 frames. |
| `scope_compare`, `scope_math` | Compare within or across frames and create reusable math channels. |
| `scope_spectrum`, `scope_histogram`, `scope_xy` | Read peaks, band RMS, FFT bins, amplitude distributions, XY density, and phase. |
| `scope_detect`, `scope_decode` | Identify protocols and pins, get decoder arguments, and read statistics, first errors, or event pages. |
| `scope_pcm`, `scope_audio` | Extract slots into a reusable PCM frame and inspect the fundamental, harmonics, THD, THD+N, SNR, and SINAD. |
| `scope_rf`, `scope_ddc` | Read powers, bins, zero-span segments, and waterfall tiles, or convert a selected band into a reusable I/Q frame. |
| `scope_iq`, `scope_vsa` | Read envelope, phase, frequency offset, and EVM summaries. Page individual columns of samples, decisions, ideal symbols, and errors. |
| `scope_dmm`, `scope_counter` | Read the latest window, statistics, and trends. Set range, deviation, or a second channel. Page selected columns and locate source samples. |
| `scope_pwm`, `scope_integrity` | Read limits, jitter, eye and mask statistics, and request trends, anomalous cycles, TIE, or violation intervals. |

See [MCP configuration, examples, and limits](Docs/MCP.md) for all 24 tools. Sharing uses local stdio without a listening network port. Revoking sharing deletes the published snapshot on this Mac. Clients may retain data they already read.

## Verification

Run these commands from the repository root with Python 3 available. The tests use synthetic inputs, temporary files, a simulated host, and optional historical reports in the workspace. They do not access a physical card.

```sh
bash ScopeDesk/test.sh
build/ScopeDesk/test-Analysis --large
build/ScopeDesk/test-Multimeter --large
build/ScopeDesk/test-FrequencyCounter --large
build/ScopeDesk/test-LogicAnalysis --large
build/ScopeDesk/test-FlexRay --extended
build/ScopeDesk/test-MIL1553 --large
build/ScopeDesk/test-WaveAudio --large
build/ScopeDesk/test-Audio --large
build/ScopeDesk/test-IQ --large
build/ScopeDesk/test-RFSpectrum --large
build/ScopeDesk/test-DDC --large
build/ScopeDesk/test-SigMF --large
build/ScopeDesk/test-VSA --large
build/ScopeDesk/test-VSA --sweep
python3 ScopeDesk/Tests/rf_session.py --large
python3 ScopeDesk/Tests/rf_reference.py
python3 ScopeDesk/Tests/manual_examples.py
build/ScopeDesk/test-PWM --large
build/ScopeDesk/test-Integrity --large
build/ScopeDesk/test-SignalExport --large
python3 ScopeDesk/Tests/audio_reference.py --matrix
python3 ScopeDesk/Tests/mcp_session.py --large
```

The first command includes round trips between the app and a standalone MCP process. It checks trigger and cursor ranges, raw samples, math, every FFT bin, all protocol example events, PCM from all four audio buses, WAV, harmonics, meter and counter windows, PWM cycles, eye masks, per-edge TIE, and snapshot suggestions. Rerun `python3 ScopeDesk/Tests/roundtrip.py` against the built server. The `--large` cases exercise processing and exporting 2 million samples. The last command also reports actual stdio response sizes and timing.

RF tests use independently generated SigMF and a direct DFT to check mixing, decimation, spectral lines, and adjacent channels. `--sweep` covers 720 signals across six modulations. The desktop round trip compares every spectrum and waterfall point, each zero-span segment, and exported I/Q, VSA, and source positions with MCP. `manual_examples.py` replays 56 example calls to all 24 tools, using isolated sessions without device or file access.

`--matrix` uses independently generated signals for 80 digital audio configurations. It varies word length, sampling edge, sync polarity, slot width, sample rate, and slot order, and starts partway through a frame to check PCM-to-word mapping.

With Codex CLI installed, run `python3 ScopeDesk/Tests/codex_config.py` to verify launch settings. `bash ScopeDesk/Tests/render.sh` renders offscreen AppKit previews in both languages under `build/ScopeDesk/screens/en/` and `build/ScopeDesk/screens/zh-Hans/`.

## Source layout

Paths below are relative to `ScopeDesk/`.

- `App/` contains SwiftUI windows, acquisition controls, references, history, and export. The manual single-shot hardware path builds only into the local app.
- `Acquisition/` handles simulation, files, and host caches. `Core/` handles indexing, trigger search, and atomic snapshots. `Analysis/` uses Accelerate for FFTs and long correlations.
- `RF/` implements spectral measurements, DDC design and filtering, I/Q statistics, symbol synchronization, error measurements, and RF test sources.
- `Logic/` digitizes levels, detects protocols, decodes frames, and assembles transactions. The bundled guide includes protocol details and limitations. `Manual/en/` holds the English guide. The Simplified Chinese sources are `README.md` and `Docs/`.
- `Localization/` provides the language catalog and selection logic. `Protocol/` handles MCP stdio sessions. `Server/` validates arguments, restricts file access, caches frames, and dispatches tools.
- The workbench reuses `Scope.swift`, `Acquisition.swift`, `Waveform.swift`, `CaptureQueue.swift`, and `CaptureArchive.swift` from the repository root. It builds independently of DriverKit artifacts.
