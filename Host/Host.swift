import Foundation

struct ReplayReport: Encodable {
    struct Record: Encodable {
        let firstSample: Int
        let samples: Int
        let triggerSample: Int?
        let measurements: [String: Measurement]
    }

    let source = "file"
    let fileStartS: Double
    let sampleIntervalS: Double
    let records: [Record]

    init(_ waveform: Waveform, windows: [Waveform.Window], triggered: Bool) {
        fileStartS = waveform.startS
        sampleIntervalS = waveform.intervalS
        records = windows.map {
            Record(firstSample: $0.range.lowerBound, samples: $0.range.count,
                   triggerSample: triggered ? $0.reference : nil, measurements: waveform.measurements($0))
        }
    }
}

@main
enum PXIeHost {
    static var usage: String {
        var help = """
    PXIeHost                           Open the Mac control panel
    PXIeHost activate | deactivate     Manage the DriverKit extension
    PXIeHost status [--require-capabilities|--require-inventory|--require-alignment]  Inspect the local chassis, both boards and board capabilities
    PXIeHost example [finite|continuous]   Print settings for full-rate segmented or decimated continuous capture
    PXIeHost plan [settings.json]      Validate sample and trigger settings without writing to hardware
    Validate 5160 front-end ranges and virtual bus codes without writing to hardware
    Calculate port and transfer budgets for the local board pair
    PXIeHost firmware 5162.cfg         Verify the 5160 main image offline without writing to the board
    PXIeHost window-info <vNN-session.json|*.raw> [A1|A2|B1|B2|AL|BL|AR|BR|AS|BS]
    PXIeHost pair-export <vNN-session.json> out.csv    Export raw codes for two segments per board from a shared trigger
    PXIeHost window-export <vNN-session.json|*.raw> out.csv [A1|A2|B1|B2|AL|BL|AR|BR|AS|BS]
    PXIeHost joint-levels AB.pxjoint                 Verify fixed-offset shared-trigger records and calculate levels for 2, 4, 8 or 16 segments with each board's calibration, retaining termination and coupling
    PXIeHost listener-levels AB.pxjoint              Verify the full set and calculate levels for 2, 4, 8 or 16 segments using receiver B's fixed zero and calibration. Requires v127 or later
    PXIeHost duo-clock AB.pxduo                       Compare board write-pointer rates over a common interval without inferring phase
    PXIeHost duo-codes AB.pxduo                       Verify board inventory, alternating transfer timing and full-record statistics for each board's four ADC lanes
    PXIeHost stream-response <round1.pxstream> <round2.pxstream> <round3.pxstream> <round4.pxstream>    Identify internal input lanes by comparing four offset runs on one board
    PXIeHost stream-probe <*.pxstream|AB.pxduo>         Check each lane for a 1 kHz square wave in playback. Leaves output disabled
    PXIeHost stream-levels <*.pxstream|AB.pxduo>        Verify adjacent front-end and ADC trim receipts. Records with divisors 750, 1250 or 6250 or complete dual-input clock evidence can show calibrated mV. Internal steps show raw codes only
    PXIeHost stream-start-levels <A|B.pxstream | A|B-no-start.json | AB.pxduo | AB-no-start.json>   Verify edge-wait thresholds using calibration from v211. Verify both boards as a set on v213
    PXIeHost stream-codes input.pxstream              Show mean, AC RMS, total RMS and range-limit hits per lane in a verified stream
    PXIeHost stream-info input.pxstream               Verify each window, the stop state and the full-file digest
    PXIeHost stream-export input.pxstream out.csv      Export all four lanes of deduplicated raw codes
    PXIeHost depth-info input.pxdepth            Verify a complete full-rate recording, events and four short windows
    PXIeHost depth-raw input.pxdepth output.raw  Export four lanes of raw words without alignment padding
    PXIeHost depth-pair A1.pxdepth B1.pxdepth out.csv  Export full-length paired segments grouped by estimated reference position
    PXIeHost stream-budget <*.pxstream|AB.pxduo>    Report transfer rate, write-pointer headroom and window read times per board
    PXIeHost stream-clock <*.pxstream>        Compare write-pointer progress against the Mac clock without calibration
    PXIeHost step-ranges <*.pxburst|*.pxjoint>  Compare internal-step crossings and equivalent changes per lane and all six shared-trigger segment intervals
    PXIeHost step-audit <*.pxedge|*.pxfast|*.pxburst|*.pxjoint>  Recalculate internal-step thresholds, equivalent changes and calibration deviations from a saved record
    PXIeHost lanes-return <*.pxreturn>  Verify return DAC, latch time and post-reference crossing
    PXIeHost lanes-timing <*.pxinput|*.pxpassive|*.pxfast|*.pxburst|*.pxjoint|*.pxedge>  Export analog trigger fractions within each group and adjacent segment intervals. Board A only for dual-board records
    PXIeHost lanes-levels <*.pxinput|*.pxpassive|*.pxmanual>  Calculate calibrated segment levels, RMS, limit codes and sample crossings for fixed-offset records
    PXIeHost lanes-audit <*.pxdepth|*.pxfast|*.pxburst|*.pxjoint|*.pxstream|*.pxduo|*.pxinput|*.pxpassive|*.pxmanual|*.pxreturn>  Check each board's four-lane correlations at five group lags in a saved record
    PXIeHost lanes-export <vNN-session.json|*.pxstream|*.pxdepth|*.pxedge|*.pxfast|*.pxburst|*.pxjoint|*.pxduo|*.pxinput|*.pxpassive|*.pxmanual|*.pxreturn> <new-directory>  Export four or eight lanes of signed raw codes for ScopeDesk
    Playback and export read local files only. window-export retains onboard word indexes. pair-export aligns each pair to its reference position.
    PXIeHost archive-info input.pxcap [record]
    PXIeHost archive-export input.pxcap out.csv [record [first [count]]]
    PXIeHost archive-raw input.pxcap out.csv [record [first [count]]]
    pxcap requires full-file verification. Segment numbers start at 1 and sample indexes at 0. Read up to 2,000,000 samples per request. raw returns signed codes. export requires calibration.
    PXIeHost analyze input [settings.json]
    PXIeHost export input out.csv [settings.json [record]]
    Use a CSV with time_s or Binary16 JSON with gain. Record numbering starts at 1.
    """
        #if PXIE_TOPAZ_CLIENT
        let roles = TopazClient.allCases.map(\.name).joined(separator: "|")
        help += "\nPXIeHost fpga-query \(roles)            Test authorized access to the selected board"
        help += "\nPXIeHost fpga-recheck \(roles)          Recheck the current configuration done bit and Ohio signature"
        #if PXIE_DMA_MAP
        #if PXIE_DMA_LINK
        #if PXIE_DMA_STAMP
        #if PXIE_TOPAZ_A && PXIE_TOPAZ_B
        help += "\nPXIeHost joint-input-disconnected <A-ID> <B-ID> <directory> 0|1 rising|falling <mV> [<offset0> <offset1>] [ac0|ac1|ac01] [50r0|50r1|50r01] [h1|h5|h10] [B <offset0> <offset1> [ac0|ac1|ac01] [50r0|50r1|50r01]] [4r|8r|16r] [pre25|pre50|pre75] [hold2500us|hold5000us|hold10000us|hold20000us] [wait100ms|wait200ms]    With cables disconnected, use A's hardware edge over PXI_Trig0 to trigger both boards. Defaults to two segments and 40 ms. An incomplete run saves timeout evidence only. Maximum holdoff depends on segment count and wait time"
        help += "\nPXIeHost joint-series-disconnected <A-ID> <B-ID> <directory> 1|2|3|4 0|1 rising|falling mV    With cables disconnected, request one four-segment set by round. Use a new directory"
        help += "\nPXIeHost joint-burst-disconnected <A-ID> <B-ID> <directory> [0|1 rising|falling mV [4r|8r|16r]]    With cables disconnected, arm once and trigger both boards from A's comparator over PXI_Trig0. Defaults to four segments per board, 1 Vpp and 20 MHz on both boards, and A0 rising at 0 mV. Supports ±40 mV in 5 mV steps"
        help += "\nPXIeHost joint-edge-once <A-ID> <B-ID> <directory> [0|1 rising|falling mV]    With cables disconnected, trigger two segments per board using A's analog edge over PXI_Trig0 and write AB.pxjoint"
        help += "\nPXIeHost prepare-disconnected <A-ID> <B-ID> <new-directory>    Prepare both boards with cables disconnected and save the report"
        help += "\nPXIeHost deferred-disconnected A|B <0xID>    Start event DMA after both segments stop"
        help += "\nPXIeHost pair-timed-disconnected <A-ID> <B-ID>    Use a shared trigger with cables disconnected and transfer events from both boards in order"
        help += "\nPXIeHost pair-events-disconnected <A-ID> <B-ID>    Capture two shared-reference segments with cables disconnected and transfer B's events after completion"
        help += "\nPXIeHost pair-trigger-disconnected <A-ID> <B-ID>    With cables disconnected, test A triggering B twice over PXI_Trig0 using onboard recording only"
        help += "\nPXIeHost listen-disconnected A|B <0xID>    Check PXI_Trig0 wait state with cables disconnected. Receive only, without DMA"
        help += "\nPXIeHost save-cache <finite|shared|continuous> <round> <new-directory>    Read both board caches and save after complete verification"
        help += "\nPXIeHost acquire-disconnected <finite|shared|continuous> <round> <A_ID> <B_ID> <new-directory>    Capture once after preparation with external cables disconnected"
        help += "\nPXIeHost depth-rest-disconnected A1|A2|B1|B2 <A-ID> <B-ID> <vNN-session.json> <deep-record-directory>    Read sequentially from the specified next segment through B2. Ctrl-C stops between segments"
        help += "\nPXIeHost depth-read-disconnected A1|A2|B1|B2 <A-ID> <B-ID> <vNN-session.json> <deep-record-directory>    Read the current segment after a shared trigger without rearming"
        help += "\nUse 20s-pxi0, 150s-pxi0 and 900s-pxi0 only with an isolated chassis and idle PXI_Trig0. A sends one start trigger to B. A duration alone selects independent starts."
        help += "\nPXIeHost duo-stream-disconnected | duo-front-disconnected <A-ID> <B-ID> <empty-directory> [4s|10s|16s|20s|20s-pxi0|150s-pxi0|900s-pxi0|30s|40s|45s|60s|120s|150s|180s|300s|900s]    Capture both boards in parallel with cables disconnected and alternate transfers. Default 8 s. Divisors by duration in seconds are 1250 for 4/10/30/45/180, 2500 for 8/60, 5000 for 16/120, 6250 for 20/150/900 and 12500 for 40/300. Ctrl-C waits for both current logical windows to finish. duo-front also accepts [A n0 n1 [acX] [50rY]] [B n0 n1 [acX] [50rY]]"
        help += "\nPXIeHost stream-disconnected A|B 1 <A-ID> <B-ID> <recording-directory> 1 wide   Verify 326 wide windows with cables disconnected. Both front ends use 1 Vpp, 20 MHz, 1 MΩ DC and zero offset"
        help += "\nPXIeHost stream-disconnected A|B 20|40 <A-ID> <B-ID> <recording-directory> 1 wait 0|1 rising|falling <mV> [h1|h5|h10]   Wait for an analog edge with cables disconnected. Threshold spans ±25% of the selected range in 0.25% steps. Optional hysteresis is 1%, 5% or 10%. With no edge, save only the stop report."
        help += "\nPXIeHost stream-disconnected A|B 1|2|3|4|8|10|12|16|18|20|30|40|45|60|120|150|180|300|900 <A-ID> <B-ID> <recording-directory> [round] [finite1|finite2|depth|front [offset-steps0 offset-steps1 [ac0|ac1|ac01] [50r0|50r1|50r01]]]    Stream to disk with cables disconnected. Ctrl-C requests early stop. The 3 s and 18 s profiles use divisor 750 and provide raw codes only. The 45 s and 180 s profiles use divisor 1250 and 900 s uses 6250. These three profiles allow wraps and end the round. B must use A's duration and directory. Start A in a new directory."
        help += "\nPXIeHost read-pair-disconnected <A-ID> <B-ID> <new-directory>    Transfer four segments after both boards have events, without rearming"
        help += "\n    shared uses round 1, full rate and two segments per board, triggered by A over the backplane. finite selects round 1 or 2, with two segments per board in sequence. continuous uses round 1 and 264 windows per board in sequence."
        #endif
        help += "\nPXIeHost stream-blocks \(roles) [out.raw]   Read saved stream windows, verify them and export deduplicated sample groups"
        help += "\nPXIeHost record-events \(roles) [1|2]    Read saved onboard trigger events"
        help += "\nPXIeHost dma-wave \(roles) [out.raw]   Verify the read-only cache and export raw bytes"
        help += "\nPXIeHost finite \(roles) [1|2]    Read onboard record counts and stop state"
        help += "\nPXIeHost edge-record-cache \(roles)   Read cached analog edge results, events and both waveform segments"
        help += "\nPXIeHost front-test-cache|edge-test-cache \(roles)    Verify the saved front-end and hardware trigger reports"
        help += "\nPXIeHost input-cache A|B   Read fixed-offset capture results"
        help += "\nPXIeHost input-disconnected A|B <A-ID> <B-ID> 0|1 rising|falling <mV> [<offset0> <offset1>] [ac0|ac1|ac01] [50r0|50r1|50r01] [h1|h5|h10] [1r|4r|8r|16r] [pre25|pre50|pre75] [hold2500us|hold5000us|hold10000us|hold20000us] [arm1…4|series1…4|wait100ms|wait200ms] <directory>   Arm once with cables disconnected and wait for 1, 2, 4, 8 or 16 edges. Default wait is 40 ms, with longer waits for single arms only. arm retries only when there are no segments to continue. series captures again only after saving the set. Up to four manual attempts. 16r disallows holdoff overrides. Timeout returns only a report"
        help += "\nFixed-offset and shared-trigger levels use 0.25% range steps within ±25%. Enter decimal mV, such as 0.125 mV steps for 50 mVpp."
        help += "\nPXIeHost sense-cache A|B   Read the completed analog comparator quiet check"
        help += "\nPXIeHost sense-disconnected A|B <A-ID> <B-ID> 0|1 rising|falling <mV>   Check quiet state and recovery with cables disconnected"
        help += "\nPXIeHost adc-trim-cache \(roles)       Read ADC trim and register readback"
        help += "\nPXIeHost calibration-cache \(roles)   Read verified cached values without accessing EEPROM"
        help += "\nPXIeHost desk-calibration-history \(roles)   Read cached external and self-calibration dates, counts and temperatures"
        help += "\nPXIeHost dma-stamp \(roles)       Read the transfer test cache and raw timestamps"
        #endif
        help += "\nPXIeHost dma-link \(roles)        Read the descriptor fetch check cache"
        #endif
        help += "\nPXIeHost dma-map \(roles)        Read the mapping check cache without starting DMA"
        #endif
        #if PXIE_RESPONSE
        help += "\nPXIeHost response \(roles)    Read the seven-frame offset test cache and each path's response"
        #endif
        #if PXIE_FIFO
        help += "\nPXIeHost fifo \(roles) pattern|normal [out.csv]    Inspect or export cached internal-pattern or normal-mode raw short records without accessing BARs"
        #endif
        for role in TopazClient.allCases {
            help += "\nPXIeHost \(role.command) <0xID>    Configure board \(role.name)'s volatile FPGA once. Writes preset registers"
            #if PXIE_SURVEY
            help += "\nPXIeHost \(role.surveyCommand) <0xID>    Read board \(role.name)'s status and capability table once. Temporarily switches EEPROM windows at page boundaries"
            #endif
            #if PXIE_DMA_MAP
            #if PXIE_DMA_LINK
            #if PXIE_DMA_STAMP
            help += "\nPXIeHost \(role.streamCommand) <0xID>   Disconnect inputs and arm \(PXIeStreamBlocks) overlapping windows once with temporary bus mastering"
            help += "\nPXIeHost \(role.repeatCommand) <0xID>  After the first round passes, disconnect inputs and arm again with temporary bus mastering"
            help += "\nPXIeHost \(role.liveCommand) <0xID>  Disconnect inputs and read only the first \(PXIeWaveBytes)-byte window while waiting for reference, with temporary bus mastering"
            help += "\nPXIeHost \(role.recordSecondCommand) <0xID>   After the first round passes, disconnect inputs and capture two more segments with temporary bus mastering"
            help += "\nPXIeHost \(role.waveSecondCommand) <0xID> <1|2>   Disconnect inputs and transfer the selected second-round segment with temporary bus mastering"
            help += "\nPXIeHost \(role.waveCommand) <0xID> <1|2>   Disconnect inputs and transfer \(PXIeWaveBytes) bytes of raw ADC words per segment with temporary bus mastering"
            help += "\nPXIeHost \(role.recordCommand) <0xID>      Disconnect inputs and arm two \(["internal pattern","normal ADC"][PXIeRecordNormalADC]) segments with events and temporary bus mastering. Limit \(PXIeEventBytes) bytes"
            help += "\nPXIeHost \(AnalogTest.front.command(role.name)) <0xID> [input0-range [bandwidth [input1-range bandwidth]]]    Run a seven-frame test with cables disconnected at 1 MΩ DC. Ten ranges from 50 to 50000 mVpp and 20, 175 or 300 MHz bandwidth. Defaults to 1000 and 20. Identical inputs return one set"
            help += "\nPXIeHost \(FullAnalogTrial.command(role.name)) <A-ID> <B-ID> <directory> [0|1 rising|falling threshold-mV]    Capture two full-rate analog-triggered segments with cables disconnected. Threshold −40 to 40 mV in 5 mV steps. Defaults to A0 rising or B1 falling at 0 mV. Writes .pxfast"
            help += "\nPXIeHost full-edge-\(role.name.lowercased())-round-<2|3|4> <A-ID> <B-ID> <new-round-directory> [0|1 rising|falling threshold-mV]    Continue full-rate self-test with cables disconnected, in A then B order"
            help += "\nPXIeHost \(AnalogCapture.command(role.name)) <0xID> [0|1 rising|falling mV]    Run an internal step with cables disconnected and transfer two segments at ÷1250. Defaults to A0 rising or B1 falling at 0 mV"
            help += "\nPXIeHost \(AnalogTest.edge.command(role.name)) <0xID>    Test two analog hardware edge segments with cables disconnected and no software reference pulse"
            help += "\nPXIeHost \(TomicTrimReport.command(role.name)) <0xID>    Disconnect external cables and apply and read back each board's ADC calibration once, A then B"
            help += "\nPXIeHost \(role.calibrationCommand) <0xID>       After preparation, read each board's fixed calibration region once, A then B"
            help += "\nPXIeHost \(role.stampCommand) <0xID>       Disconnect inputs, enable temporary bus mastering and capture one internal event with up to 40 timestamp bytes over DMA"
            #endif
            help += "\nPXIeHost \(role.linkCommand) <0xID>       Temporarily enable bus mastering for one terminal descriptor fetch with both data streams disabled"
            #endif
            help += "\nPXIeHost \(role.mapCommand) <0xID>        Check driver buffer mapping and state without starting DMA"
            #endif
            #if PXIE_RESPONSE
            help += "\nPXIeHost \(role.responseCommand) <0xID>    Run one fixed seven-frame offset response test with inputs disconnected"
            #endif
            #if PXIE_TOMIC
            help += "\nPXIeHost \(role.startCommand) <0xID>      Start board \(role.name)'s clock, front end and onboard memory with BNC cables disconnected"
            #if PXIE_FIFO
            help += "\nPXIeHost \(role.alignCommand) <0xID>    Align the ADC and verify 96 internal test codes with BNC cables disconnected"
            help += "\nPXIeHost \(role.previewCommand) <0xID>    Trigger a 96-word preview, up to 64 frames per board. Keep inputs disconnected"
            #else
            help += "\nPXIeHost \(role.alignCommand) <0xID>        Check board \(role.name)'s clock and run one internal ADC pattern alignment"
            #endif
            #endif
        }
        #endif
        #if PXIE_NATIVE_DESK
        help += "\nPXIeHost desk                         Open the bundled ScopeDesk with direct local driver access"
        help += "\nPXIeHost module-status                Inspect the published module inventory without opening a driver connection"
        help += "\nPXIeHost desk-trigger                 Open the Live hardware trigger window without arming a card"
        help += "\nPXIeHost desk-live-bus <source port ID service> <listener port ID service> 0|1 rising|falling <mV> <points> normal [pre<percent>] [holdoff] [pair] [band175|band300] [div<N>]    Start Normal for a ready pair with matching input filters. Use align-disconnected-normal [band175|band300] only for a short single record with all cables disconnected and PXI_Trig0 reserved"
        help += "\nPXIeHost module-prepare-live <port> <0xentryID> <serviceID>    Same passive 1 Vpp DC, 20 MHz, 1 MΩ startup as Live. No output or front-end self-test."
        help += "\nPXIeHost module-prepare-disconnected <port> <0xentryID> <serviceID> [band175|band300]    Prepare 1 Vpp DC, 1 MΩ with all cables removed. Defaults to 20 MHz."
        help += "\nPXIeHost module-reset <port> <0xentryID> <serviceID>    Release a single idle module"
        help += "\nPXIeHost module-test-pfi1 <port> <0xentryID> <serviceID> high-z    1 kHz for up to 4 s on a passive idle module. Open or high impedance only, no other source. Ctrl-C stops."
        help += "\nPXIeHost module-output <port> <0xentryID> <serviceID> pfi1-1k|clk-out    Up to 4 s on one idle 5160. High-impedance loads only. Ctrl-C stops."
        help += "\nPXIeHost module-adc-balance-disconnected <port> <0xentryID> <serviceID>    Unplug ALL cables. 50 ohms internal sine and conditional ADC core mapping. No stored trims."
        help += "\nPXIeHost module-adc-map-disconnected <port> <0xentryID> <serviceID>    Unplug ALL cables first. Identify ADC cores from reversible offset steps, FIFO and DMA."
        help += "\nPXIeHost module-adc-burst-disconnected <port> <0xentryID> <serviceID>    Unplug ALL cables first. 50 ohms. Screen the internal source, then read 1024 extra independent FIFO frames if present."
        help += "\nPXIeHost module-adc-tone-disconnected <port> <0xentryID> <serviceID>    Unplug ALL cables first. Both inputs switch to 50 ohms. Read 8 internal FIFO frames, no trims."
        help += "\nPXIeHost module-temperature <port> <0xentryID> <serviceID>    Read the local sensor on an idle, initialized 5160"
        help += "\nPXIeHost module-clock-check <port> <0xentryID> <serviceID> pxi10|clk10|sample <Hz>    Temporary clock selection with automatic PXI_Clk10 restore"
        help += "\nPXIeHost module-live <port> <0xentryID> <serviceID> <rate key> <window MiB> <500..60000 ms> [ch0|ch1] [--levels]    Independent rolling RAM capture. Keys through 667 match dual MB/s. Single input halves traffic. Single only: 833/1000/1111 for 208.33/250/277.78 MS/s. 1250 is a short throughput diagnostic (312.5 MS/s, may stop early). Optional last-page levels."
        help += "\nPXIeHost group-live <sourcePort> <0xentryID> <serviceID> <listenerPort> <0xentryID> <serviceID> <per-card MB/s> <MiB> <500..60000 ms>    PXI_Trig0, two RAM rings, DMA receipts only"
        help += "\nPXIeHost live-ref <port> <0xentryID> <serviceID> 0|1 rising|falling <mV> 4096|16384|65536 <1..1000 arms>    Hardware reference, ±250 mV in 2.5 mV steps"
        help += "\nPXIeHost live-ref-hold <port> <0xentryID> <serviceID> 0|1 rising|falling <mV> 4096|16384|65536 <1..1000 arms>    Up to 4 s per arm. Ctrl-C requests STOP."
        help += "\nPXIeHost live-ref-clock <port> <0xentryID> <serviceID> 0|1 rising|falling <mV> 4096|16384|65536 1 pre<percent> clk10|sample <Hz>    Check CLK IN, arm once, restore PXI_Clk10."
        help += OneChannelCLI.help+OneChannelCLI.referenceHelp+OneChannelCLI.stepHelp
        help += "\nPXIeHost live-pilot <source port ID service> <listener port ID service> prepare-disconnected|clk-out-open-disconnected|clk-out-common-10x|external-common-100mhz|external-common-100mhz-ch1-open|external-open-disconnected|bus-stability-disconnected|clock-align-disconnected [hold-60s|hold-300s|hold-900s]|home"
        help += "\nPXIeHost live-phase-home <port ID service>"
        help += "\nPXIeHost live-clock-pair-disconnected <source port ID service> <listener port ID service> <1..64 shared pulses>"
        help += "\nPXIeHost live-clock-test-disconnected <source port ID service> <listener port ID service> source|listener <1..64 internal timing pulses>"
        help += "\nPXIeHost live-phase-test-disconnected <source port ID service> <listener port ID service> center|pilot|home"
        help += "\nPXIeHost live-bus <source port ID service> <listener port ID service> 0|1|trig rising|falling <mV> <points> <1..1000 groups> pre<percent> [width] [holdoff] [pair] [reject-hf|reject-lf] [band175|band300] [div<N>] [--save <directory>]    Long groups use the passive 20 MHz front. At 268435456 and 536870624 points a pair needs two hardware arms. Select 268435168 for the largest single-arm pair. div and --save select the Multi-Record engine even at short depths. live-bus-records selects that engine explicitly."
        help += "\nUse live-bus-test-disconnected with both modules disconnected, CH 0 or 1, -40 mV rising or +40 mV falling, up to 64 arms. Use live-bus-dma-disconnected for the same test with a barrier before DMA. All reserve PXI_Trig0 exclusively."
        help += "\nPXIeHost live-ref-fast <port> <0xentryID> <serviceID> 0|1|trig|pfi0|pfi1|pfi0-tdc rising|falling <mV|ttl> 4096|16384|65536 <1..1000 arms>    Ctrl-C requests STOP."
        help += "\nDisconnected inputs only: live-ref-stream accepts disconnected-50r:0|1|01 before the buffer policy. live-bus-records accepts disconnected-50r:<source>:<listener> before --save, using none, 0, 1 or 01 per card."
        help += "\nPXIeHost live-ref-stream <port> <0xentryID> <serviceID> 0|1|trig|pfi0|pfi1|pfi0-tdc rising|falling <mV|ttl> <points> <1..600 seconds> [pre<percent>] [width] [holdoff] [pair] [reject-hf|reject-lf] [div<N> | [band20|band175|band300] adc0|adc1] [circular|fill|fill:<records>] [--save <parent directory>]    FPGA multi-record, 4096, 16384, 65536 or any power of two from 262144 to 268435456, 268435168 or 536870624 points per channel (536870912 selects the same maximum, excluding 288 guard samples). adc0 or adc1 samples only that input at nominal 5 GS/s with a local edge. Double the listed point counts. circular overwrites the oldest record. fill stops at slot capacity or the requested count. Defaults to circular, in memory. --save exports retained records only after stop."
        help += "\nFront I/O requires pre<percent>. Use ttl for a digital input. TRIG uses 25 mV steps. Append [reject-hf|reject-lf] [out0:EVENT|out1:EVENT] [clk-out] [band175|band300] last. Without outputs and at 20 MHz, live-ref-fast also takes a final div<N> for 2.5 GS/s divided by N. Match the prepared bandwidth, including for disconnected benchmarks. Outputs are active during acquisition only."
        help += "\nEVENT is advance-ready, start-ready, started, done, end-record, arm-ready, reference-ready, acquisition-running, acquisition-active or reference-trigger. The last requires CH 0/1, TRIG or pfi0-tdc."
        help += "\nPXIeHost live-ref-span-disconnected <port> <0xentryID> <serviceID> 0|1 rising|falling <-60..60 mV> 4096|16384|65536 1 [band175|band300]    Full internal offset transition with all cables disconnected. Wide filters require 65536 points and default hysteresis."
        help += "\nPXIeHost module-self-calibrate-disconnected <port> <0xentryID> <serviceID> [band175|band300]    All cables removed. Verify four ADC lanes and four comparator directions, with calibration bound to this service only."
        help += "\nPXIeHost module-adc-calibrate-disconnected <port> <0xentryID> <serviceID> [band175|band300]    All cables removed. ADC-only check with five internal levels. No EEPROM writes."
        help += "\nPXIeHost live-ref-fit-disconnected <port> <0xentryID> <serviceID> 0|1 rising|falling [band175|band300]    Nine disconnected steps. Report fit diagnostics without saving a correction."
        help += "\nPXIeHost live-ref-calibrate-disconnected <port> <0xentryID> <serviceID> [0|1 rising|falling] [5gs|band175|band300 [at-40|at-20|at0|at20|at40]]    5gs requires the selected comparator and manual preparation at 20 MHz. Its correction is separate. Verify a comparator with 54 internal steps (60 for a wide falling edge). On a wide falling edge an optional exact mV target uses 42 new steps and applies only at that target."
        help += "\nPXIeHost live-ref-bench-disconnected <port> <0xentryID> <serviceID> 0|1 rising|falling <-40 rising or 40 falling> 4096|16384|65536 <1..64>    Repeated internal steps with all cables disconnected."
        help += "\nAppend pre<percent> after the arm count to select a short FPGA record and the trigger position, from pre0 to pre100 in steps of 0.1, such as pre12.5. Disconnected tests take pre25, pre50 or pre75. Omit for the original long hardware depth."
        help += "\nOn passive or full-span arms append h1, h5 or h10 after the count or position to request 1%, 5% or 10% hysteresis plus calibrated margin. Default 2.5% plus margin."
        help += "\nFor live-ref-fast or live-ref-bench-disconnected append [hold2500us|hold5000us|hold10000us|hold20000us] pair after position and optional width for 2 records of 4096, 16384 or 65536 points. A partial pair is discarded. Use incomplete only for a one-arm disconnected bench STOP test."
        help += "\nPXIeHost live-ref-test-disconnected <port> <0xentryID> <serviceID> 0|1 rising|falling <-40 rising or 40 falling> 4096|16384|65536 1   One internal offset transition with all external lines disconnected"
        help += "\nPXIeHost group-check <settings.json>  Resolve a ScopeDesk group and report requested rates, RAM and published readiness without arming"
        help += "\nPXIeHost group-buffer-test-disconnected <source port> <0xentryID> <serviceID> <listener port> <0xentryID> <serviceID>    All cables removed. Two internal CH 0 steps and dual Buffer readback into RAM."
        help += "\nPXIeHost group-info <file.pxgroup>    Verify a saved Live or Buffer group offline and list its physical tracks"
        help += "\nPXIeHost group-phase <file.pxgroup> <live|segment> <broadband|Hz> [--all] P9.01 [P0.23 ...]    Check delay or phase offline. One Buffer input measures ADC interleaving. Segment numbers start at 1."
        help += "\nPXIeHost desk-ram-stream-disconnected <A-ID> <B-ID> \(BulkRate.allCases.map(\.token).joined(separator:"|"))|1s-wide|seconds [--save]   Disconnect all cables and prepare both boards for 1 Vpp, 20 MHz, high-impedance DC. Stream to memory and measure speed, A then B. Only --save writes a recording after stop."
        help += "\nPXIeHost desk-ram-stream-disconnected <A-ID> <B-ID> duo-<seconds> [--save]   Same preparation, with simultaneous streaming. duo-20-pxi0, duo-150-pxi0 and duo-900-pxi0 explicitly request a shared start."
        help += "\nPXIeHost desk-pfi1-burst <A-ID> <B-ID> A|B|AB open|coax-ch0|coax-ch1|p6139b-open|p6139b-ch0|p6139b-ch1 [--save]   Use matching high-impedance DC settings on all four inputs. Direct connection uses 10 Vpp and 20 MHz. P6139B uses 1 Vpp and 20 or 300 MHz, with a 10× probe when connected. Do not use 50 Ω termination or external sources. Capture A then B to memory. Selected boards output for about 64 ms."
        help += "\nThe older desk-front-stream-disconnected and desk-monitor-disconnected commands write to a recording directory. For memory-only capture, use desk-ram-stream-disconnected or ScopeDesk continuous streaming."
        help += "\nPXIeHost desk-analog-prepare-disconnected <A-ID> <B-ID> <A0 mVpp> <MHz> <A1 mVpp> <MHz> <B0 mVpp> <MHz> <B1 mVpp> <MHz>   Verify the calibration table, ADC trim and four high-impedance DC inputs directly from ScopeDesk, with cables disconnected and trigger disarmed"
        help += "\nPXIeHost desk-front-stream-disconnected A|B <A-ID> <B-ID> 20s-edge|40s-edge [board A session UUID] 0|1 rising|falling <mV> [h1|h5|h10]   Experimental analog START. With cables disconnected, wait for the pointer to move. Retain both high-impedance DC input settings. Threshold spans ±25% in 0.25% steps. Optional hysteresis is 1%, 5% or 10%."
        help += "\nPXIeHost desk-front-stream-disconnected A|B <A-ID> <B-ID> 40s-ch0-rise|40s-ch1-rise|40s-ch0-fall|40s-ch1-fall [board A session UUID]   Experimental analog START. With cables disconnected, use an internal step to try starting a 40 s stream at 1 Vpp, 20 MHz, high-impedance DC. Rising −40 mV or falling +40 mV. Raw codes only."
        help += "\nPXIeHost desk-monitor-disconnected A|B <A-ID> <B-ID> 1|2|8|12|16|40|60|120|300 [board A session UUID] [offset-steps0 offset-steps1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   Stream both inputs of one board with cables disconnected and report the last ScopeDesk preview readings and envelope. Raw codes only if clock or calibration evidence is missing."
        help += "\nPXIeHost desk-monitor-disconnected A|B <A-ID> <B-ID> 1s-wide [board A session UUID]   Verify ScopeDesk D500 wide windows and preview with cables disconnected, once per board in round 1"
        help += "\nPXIeHost desk-front-stream-disconnected A|B <A-ID> <B-ID> <seconds> [board A session UUID] [offset-steps0 offset-steps1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   Stream from a fixed front end in ScopeDesk with cables disconnected. At 10 Vpp, high-impedance DC, 20 MHz, verify 5 s independently and run four rounds each at 6, 9 and 15 s"
        help += "\nPXIeHost desk-return-disconnected A|B <A-ID> <B-ID>   Run a 2 Vpp high-impedance DC return test with cables disconnected and two local reference segments"
        help += "\nPXIeHost desk-manual-repeat-disconnected A|B <A-ID> <B-ID> <2|3|4> [n0 n1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   Continue local-reference capture in rounds, A then B"
        help += "\nPXIeHost desk-burst-disconnected A|B <A-ID> <B-ID> [0|1 rising|falling mV [4r|8r|16r]]   ScopeDesk comparator self-test with a single arm and four segments by default. Disconnect all cables and set both inputs to matching high-impedance DC ranges and bandwidths. Threshold is limited to ±4% of range or ±40 mV, whichever is smaller, in 5 mV steps. Defaults to A0 rising or B1 falling at 0 mV"
        help += "\nPXIeHost desk-manual-slots-disconnected A|B <A-ID> <B-ID> 4r|8r|16r [n0 n1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   ScopeDesk local reference with cables disconnected. Arm once with no continuation"
        help += "\nPXIeHost desk-manual-disconnected A|B <A-ID> <B-ID> [n0 n1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   ScopeDesk two-segment local-reference capture at fixed offsets of n/32 of range, each n from −4 to 4. Omit offsets for centered DC. ac0, ac1 and ac01 select AC coupling. 50r0, 50r1 and 50r01 select 50 Ω, limited to 50 mVpp through 5 Vpp with zero offset required at 5 Vpp. Disconnect external cables"
        help += "\nPXIeHost desk-joint-input-disconnected <A-ID> <B-ID> 0|1 rising|falling <mV> [<offset0> <offset1>] [ac0|ac1|ac01] [50r0|50r1|50r01] [h1|h5|h10] [B <offset0> <offset1> [ac0|ac1|ac01] [50r0|50r1|50r01]] [4r|8r|16r] [pre25|pre50|pre75] [hold2500us|hold5000us|hold10000us|hold20000us] [wait100ms|wait200ms]   ScopeDesk direct fixed-offset shared trigger with cables disconnected. Defaults to two segments and 40 ms. Maximum holdoff depends on segment count and wait time"
        help += "\nPXIeHost desk-input-disconnected A|B <A-ID> <B-ID> 0|1 rising|falling <mV> [<offset0> <offset1>] [ac0|ac1|ac01] [50r0|50r1|50r01] [h1|h5|h10] [1r|4r|8r|16r] [pre25|pre50|pre75] [hold2500us|hold5000us|hold10000us|hold20000us] [arm1…4|series1…4|wait100ms|wait200ms]   ScopeDesk fixed-offset capture of 1, 2, 4, 8 or 16 segments. Default 40 ms. Longer waits are for single arms only. arm retries only when there are no segments to continue. series captures again only after saving a full set. Up to four manual attempts. 16r uses default holdoff"
        help += "\nPXIeHost desk-tick-disconnected A|B <A-ID> <B-ID>   ScopeDesk direct internal reference counter test. Disconnect all cables"
        help += "\nPXIeHost desk-joint-gate-disconnected <A-ID> <B-ID> <0|1> <rising|falling> <-40…40 mV, step 5>   Test analog start with both boards disconnected. Route A's comparator to B over PXI_Trig0 without DMA"
        help += "\nPXIeHost joint-gate-cache AB                         Read the dual-board analog start report"
        help += "\nPXIeHost desk-start-pair-disconnected <A-ID> <B-ID>   Test dual-board start with cables disconnected. A sends one PXI_Trig0 pulse without waveform or event DMA"
        help += "\nPXIeHost start-pair-cache AB                         Read the dual-board start test report"
        help += "\nPXIeHost desk-tone-disconnected A|B <A-ID> <B-ID>   Select internal TestTone input in ScopeDesk with all cables disconnected. Mutually exclusive with the counter test"
        help += "\nPXIeHost tick-cache A|B   Read the last internal reference test result"
        help += "\nPXIeHost desk-sense-disconnected A|B <A-ID> <B-ID> 0|1 rising|falling <mV>   Run ScopeDesk direct quiet check with cables disconnected"
        help += "\nPXIeHost duo-front-disconnected <A-ID> <B-ID> <empty-directory> <20s-pxi0-edge|150s-pxi0-edge|900s-pxi0-edge> <0|1> <rising|falling> <mV>    Validate each input's range and bandwidth, centered DC at 1 MΩ, with cables disconnected. A's comparator threshold is range-limited to ±40 mV in 5 mV steps. B listens on PXI_Trig0. With no edge, write AB-no-start.json and skip waveform DMA"
        help += "\nPXIeHost desk-acquire-disconnected duo-front <A-ID> <B-ID> 20s-pxi0-step <0|1> <rising|falling>    Dual-board internal step self-test. Disconnect all external cables and keep PXI_Trig0 idle. Set both boards to 1 Vpp, 20 MHz, centered high-impedance DC. A centers the other input first and checks for no edge, then centers the selected input, rising at −40 mV or falling at +40 mV. B only listens. Transfer raw codes only when an edge arrives. Also accepted after the empty directory in duo-front-disconnected."
        help += "\nPXIeHost desk-acquire-disconnected duo-front <A-ID> <B-ID> <20s-pxi0-edge|150s-pxi0-edge|900s-pxi0-edge> <0|1> <rising|falling> <mV>    Same dual-board edge test using the ScopeDesk direct recording directory"
        help += "\nPXIeHost desk-acquire-disconnected duo-front <A-ID> <B-ID> <20s-pxi0-level|150s-pxi0-level|900s-pxi0-level> <0|1> <rising|falling> <-100…100> <auto|h1|h5|h10>    A's trigger level steps are 1/400 of the selected input range. Select automatic, 1%, 5% or 10% hysteresis. Out-of-range reset is rejected. Optional settings are [A step0 step1 [ac0|ac1|ac01] [50r0|50r1|50r01]] [B step0 step1 [ac0|ac1|ac01] [50r0|50r1|50r01]]. Offset steps are 1/32 of each input range. 50 Ω supports up to 5 Vpp and requires zero offset at 5 Vpp. Also accepted after the empty directory in duo-front-disconnected."
        help += "\nPXIeHost desk-acquire-disconnected duo-next <A-ID> <B-ID> 2|3|4    Manually capture another round within the same binding after a complete archive of independently started 20 s streams. Keep cables disconnected and all inputs centered at 1 Vpp, 20 MHz, high-impedance DC. Archive each round separately. Early stop ends the sequence."
        help += "\nPXIeHost desk-acquire-disconnected duo|duo-front <A-ID> <B-ID> [4s|10s|16s|20s|20s-pxi0|150s-pxi0|900s-pxi0|30s|40s|45s|60s|120s|150s|180s|300s|900s]    Verify dual-board streaming with cables disconnected. duo-front uses verified front ends and accepts the same A/B offset, coupling and termination options. Saves AB.pxduo and two .pxstream files"
        help += "\nPXIeHost desk-acquire-disconnected joint-series <A-ID> <B-ID> 1|2|3|4 0|1 rising|falling mV    Continue dual-board capture with cables disconnected, one four-segment set per call"
        help += "\nPXIeHost desk-acquire-disconnected joint-burst <A-ID> <B-ID> [0|1 rising|falling mV [4r|8r|16r]]    Shared-trigger internal step test with cables disconnected. Defaults to four segments per board"
        help += "\nPXIeHost desk-acquire-disconnected joint|edge-a|edge-b|full-a|full-b <0xA> <0xB> [sessionUUID] [0|1 rising|falling mV]  Two-segment self-test with cables disconnected. Use full-a-2, full-b-2 and so on through round 4. Only full-b requires A's session UUID for that round. Short, full-rate and shared-reference captures accept input, slope and threshold, limited to ±4% of range and ±40 mV, in 5 mV steps"
        help += "\nPXIeHost record-windows <file>         List recorded segment time ranges, reference points and gaps by board"
        help += "\nPXIeHost record-origin <file>          Verify the full-rate archive and identify fixture device IDs. The file alone cannot authenticate a physical board"
        help += "\nPXIeHost trigger-list <file>           Export a CSV of segment reference counts from a complete full-rate archive without opening hardware"
        help += "\nPXIeHost desk-record-threshold A|B 0|1 rising|falling mV auto|h1|h5|h10 [center0 center1 [ac0|ac1|ac01] [50r0|50r1|50r01]]  Preview calibrated full-rate thresholds in steps of 1/2000 of range. Multiple settings may use the same trigger code. Read-only, without arming"
        help += "\nPXIeHost desk-record-threshold-adc    Same arguments as desk-record-threshold. Estimate trigger and return positions on the ADC axis and display headroom without arming"
        help += "\nPXIeHost desk-threshold-adc    Same arguments as desk-threshold. Estimate single-board stream trigger and return positions on the ADC axis and display headroom without arming"
        help += "\nPXIeHost desk-record-threshold-steps    Same arguments as desk-record-threshold. Show equivalent code settings and adjacent lower and higher trigger levels without arming"
        help += "\nPXIeHost desk-threshold-steps    Same arguments as desk-threshold. Show equivalent code settings and adjacent stream trigger levels without arming"
        help += "\nPXIeHost desk-threshold A|B 0|1 rising|falling mV [auto|h1|h5|h10]  Preview single-board stream trigger thresholds using current front-end calibration without arming"
        help += "\nPXIeHost desk-stream-map <*.pxstream|AB.pxduo> A|B [--fixture]   Summarize lane code ranges and limit hits by actual page length. Locate recording extrema and wrap pages in playback"
        help += "\nPXIeHost desk-record-arrays FILE OUT.pxsegments [--fixture]   Export all full-rate segments, the trigger list and one dual-input NPY per board"
        help += "\nPXIeHost desk-stream-arrays <*.pxstream|AB.pxduo> OUT.pxadc [--fixture]   Export raw dual-input codes and metadata for the whole stream, one NPY per board, in playback"
        help += "\nPXIeHost desk-interleave-use reference-file input-file 0|1 reference-Hz [new-directory.pxphase | segment page [--mv]] [--third|--fifth]    Correct a waveform on that input using a reference captured with the same binding and front end."
        help += "\nPXIeHost desk-interleave recording 0|1 reference-Hz [whole-cycle-offset [new-directory.pxphase | segment page [--mv|--open-mv|--tip10-mv]]] [--third|--fifth]   Correct full-rate interleaving and dual-board phase with a shared source. Use input 0 for dual-board playback. --third also uses the third harmonic of a strong 50–166 MHz reference. --fifth checks both the third and fifth harmonics of a strong 50–100 MHz reference."
        help += "\nPXIeHost desk-stream-pairs <*.pxstream|AB.pxduo> A|B <page> codes|nominal|mv|nominal-mv [--fixture]   Export both inputs for one page as CSV. Explicitly select nominal times or estimated mV. Playback only"
        help += "\nPXIeHost desk-analog-paths           List analog reference trigger and experimental START paths for the current binding without arming"
        help += "\nPXIeHost trig-bnc calibration.json A|B 50|1000000 dc|ac rising|falling level-mV [auto|hysteresis-mV]    Preview both TRIG comparators and front-end settings offline without connecting to devices"
        help += "\nPXIeHost desk-trig-bnc A|B 50|1000000 dc|ac rising|falling level-mV [auto|hysteresis-mV]    Calculate a TRIG preview from this board's cache without switching termination or arming"
        help += "\nPXIeHost desk-front-detail A|B       Check cached seven-frame front-end results by FIFO lane after both boards are prepared, without arming"
        help += "\nPXIeHost front-detail recording      Extract the seven-frame pre-capture check. Stream recordings require adjacent front-end JSON. Open dual-board recordings from the manifest"
        help += "\nPXIeHost front-detail calibration.json front-end.json    Verify seven-frame response, offset and threshold DAC values for the same board offline"
        help += "\nPXIeHost desk-live <A-ID> <B-ID> A|B|AB 4|20|80|125|200|250|263|270|278|400|500|526|556|588|625|667 <MiB per board> <milliseconds or 0> [new-directory.pxlive]    Requires v293 or later, v296 for 556 and 625. AB requires v298 and a shared PXI_Trig0 start at 4, 20, 80 or 200 MB/s per board. v300 adds 250 and 278 for single and dual boards and 526 and 588 for single boards. v303 adds 263 and 270 to both modes. Use 1 Vpp high-impedance DC at 20 MHz on both inputs. Use 0 to capture until Ctrl-C. Per-board buffer is 1–2048 MiB (16 MiB minimum for large DMA blocks) in powers of two. Memory only by default."
        help += "\nPXIeHost desk-link                    Inspect driver bindings and host access for both boards without PCI access"
        help += "\nPXIeHost desk-clock <A-ID> <B-ID> <1 open|2 same-initial|3 same-shifted|4 same-verify|5…7 measure> [previous round UUID]   Use a dedicated chassis and shared reference. Four rounds of A1 internal steps with matching 1 MΩ DC, 1 Vpp and 300 or 20 MHz settings. Disconnect all cables in round 1. In rounds 2–4, keep both 10× probes on the same 100 MHz point via A0 and B1. After verification, up to three measurement rounds are allowed. Instead of measure, use same-return to repeat the same point, split-a0-b1-10x in round 5 or 6 for separate points, or swap-a0-b1-10x immediately afterward to swap probe tips."
        help += "\nPXIeHost desk-clock <A-ID> <B-ID> <1 pfi1-open|2 pfi1-initial|3 pfi1-shifted|4 pfi1-verify|5…7 pfi1-return or measure> [previous round UUID]   v304 dual-probe test. All four inputs use 1 Vpp, 1 MΩ DC, 300 MHz. Disconnect all external cables for group 1. Once it passes and output is off, use an adapter to measure board A PFI 1 with two 10× probes on A0 and B1. Connect shield ground before signal. Keep board B PFI 1, A1 and B0 disconnected. Board A briefly outputs only for pfi1-* steps. After measure, the current binding cannot output again."
        help += "\nPXIeHost desk-interleave AB.pxjoint 0 1000 0 [new-directory.pxphase]    Replay the PFI 1 reference chain verified in group 4. Retain earlier raw records and omit harmonic options."
        help += "\nPXIeHost desk-p6139b-pair <A-ID> <B-ID> <1 open|2 same-a0-b1-10x|3 split-a0-b1-10x|4 swap-a0-b1-10x> [previous round UUID]    v292, dedicated chassis and PXI_Trig0. Only A0 and B1 receive. A1 runs an unloaded internal step at 1 MΩ, 1 Vpp, DC, 20 MHz. Rounds 2–4 require the previous UUID."
        help += "\nPXIeHost desk-p6139b-buffer <A-ID> <B-ID> <1 open|2…4 only-a0-10x>    v292 receive-only test. Disconnect all cables for round 1, then connect only A CH0 to a P6139B 10× probe. All four inputs require 1 MΩ, 1 Vpp, DC, 300 MHz and zero offset. Leave PFI and all other ports disconnected. Save two segments per board per round."
        help += "\nPXIeHost desk-check [--cache]          Check the bundled ScopeDesk. --cache verifies the current analog capture cache"
        help += "\nPXIeHost panel                        Open the original NI SD200 diagnostics panel"
        #endif
        return help
    }

    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        #if PXIE_NATIVE_DESK
        if args.first=="desk-live-bus" {
            do {try DeskBusStartup.prepare(args)}
            catch {
                FileHandle.standardError.write(Data(("PXIeHost: "+error.scopeDescription+"\n").utf8))
                exit(1)
            }
            ScopeDeskApp.main()
            return
        }
        if args.isEmpty || args == ["desk"] || args == ["desk-trigger"] || args.first?.hasPrefix("-psn_") == true {
            ScopeDeskApp.main()
            return
        }
        if args == ["panel"] {
            FleetNative.legacy.scope {ScopeApp.main()}
            return
        }
        ScopeStrings.shared.language = .english
        #else
        if args.isEmpty || args.first?.hasPrefix("-psn_") == true {
            ScopeApp.main()
            return
        }
        #endif
        do {
            #if PXIE_NATIVE_DESK
            exit(try FleetNative.legacy.scope {try run(args)})
            #else
            exit(try run(args))
            #endif
        } catch {
            let description = (error as? ScopeError)?.message ?? String(describing: error)
            FileHandle.standardError.write(Data(("PXIeHost: " + description + "\n").utf8))
            exit(1)
        }
    }

    static func emit<T: Encodable>(_ value: T) throws {
        FileHandle.standardOutput.write(try json(value) + Data([10]))
    }

    #if PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
    static func interruptibleStream<T>(_ body:(StreamStop)throws->T) rethrows -> T {
        let stop=StreamStop()
        let old=Darwin.signal(SIGINT,SIG_IGN)
        let source=DispatchSource.makeSignalSource(signal:SIGINT,queue:.global(qos:.userInitiated))
        source.setEventHandler {stop.request()}
        source.resume()
        defer {source.cancel(); Darwin.signal(SIGINT,old)}
        return try body(stop)
    }
    #endif

    static func run(_ args: [String]) throws -> Int32 {
        let urls = args.dropFirst().map { URL(fileURLWithPath: $0) }
        switch (args[0], args.count) {
        #if PXIE_NATIVE_DESK
        case ("module-status",1):
            let scan=try Chassis.scanForDesk()
            try emit(FleetInspection.Status(scan.chassis,other:scan.other))
        case ("module-prepare-live",4),("module-prepare-disconnected",4...5),("module-reset",4):
            try emit(LiveRefCLI.prepare(args))
        case ("module-test-pfi1",5):
            guard args[4]=="high-z" else {throw ScopeError("PFI 1 requires a high-impedance input and no other source.")}
            let id=try LiveRefCLI.pin(args)
            try interruptibleStream {try LiveRefRun.testSquare(id,stop:$0,generation:FleetNative.coordinator.generation,panel:false)}
            let scan=try Chassis.scanForDesk()
            try emit(FleetInspection.Status(scan.chassis,other:scan.other))
        case ("live-ref-stream",9...21):
            try emit(interruptibleStream {try RecordRingCLI.run(args,stop:$0)})
        case (OneChannelCLI.stepCommand,6):
            try emit(interruptibleStream {try OneChannelCLI.step(args,stop:$0)})
        case (OneChannelCLI.referenceCommand,6...9):
            try emit(interruptibleStream {try OneChannelCLI.reference(args,stop:$0)})
        case (OneChannelCLI.command,12...13):
            try emit(interruptibleStream {try OneChannelCLI.run(args,stop:$0)})
        case ("live-ref-fit-disconnected",6...7):
            try emit(interruptibleStream {try LiveRefCLI.training(args,stop:$0)})
        case ("live-ref-calibrate-disconnected",4...8):
            try emit(interruptibleStream {try LiveRefCLI.calibrate(args,stop:$0)})
        case ("group-buffer-test-disconnected",7):
            try emit(LiveRefCLI.testBuffer(args))
        case ("module-output",5):
            guard let source=PanelOutput.Source(rawValue:args[4]) else {throw ScopeError("Use pfi1-1k or clk-out.")}
            let id=try LiveRefCLI.pin(args)
            try emit(interruptibleStream {try LiveRefRun.output(id,source,stop:$0,generation:FleetNative.coordinator.generation)})
        case ("module-adc-balance-disconnected",4):
            let id=try LiveRefCLI.pin(args)
            guard let result=try interruptibleStream({ stop in
                try LiveRefRun.adcBalance(id,stop:stop,generation:FleetNative.coordinator.generation) {_ in}
            }) else {throw ScopeError("ADC check stopped")}
            try emit(result)
        case ("module-adc-map-disconnected",4):
            let id=try LiveRefCLI.pin(args)
            try emit(interruptibleStream {try LiveRefRun.adcMap(id,stop:$0,generation:FleetNative.coordinator.generation)})
        case ("module-adc-tone-disconnected",4):
            let id=try LiveRefCLI.pin(args)
            try emit(LiveRefRun.adcTone(id,extend:false,generation:FleetNative.coordinator.generation).screen)
        case ("module-adc-burst-disconnected",4):
            let id=try LiveRefCLI.pin(args)
            try emit(LiveRefRun.adcTone(id,extend:true,generation:FleetNative.coordinator.generation))
        case ("module-temperature",4):
            let id=try LiveRefCLI.pin(args)
            try emit(LiveRefRun.temperature(id,generation:FleetNative.coordinator.generation))
        case ("module-clock-check",6):
            guard let source=ClockCheck.Source(rawValue:args[4]),let hz=Int(args[5]),String(hz)==args[5],
                  let request=ClockCheck.Request(source,hz) else {
                throw ScopeError("Use pxi10 or clk10 with 10000000, or sample with 1250000000 to 2500000000 Hz.")
            }
            let id=try LiveRefCLI.pin(args)
            try emit(LiveRefRun.checkClock(id,request,generation:FleetNative.coordinator.generation))
        case ("module-self-calibrate-disconnected",4...5),("module-adc-calibrate-disconnected",4...5):
            let band=try LiveRefCLI.calibrationBand(args)
            let id=try LiveRefCLI.pin(args)
            let full=args[0]=="module-self-calibrate-disconnected"
            let count=full ? NativeBoardCalibration.count(band):LiveRefDC.count
            try emit(interruptibleStream { stop in
                try LiveRefRun.selfCalibrate(id,full:full,stop:stop,generation:FleetNative.coordinator.generation,bandMHz:band) {n in
                    if n%6==0 || n==count {
                        FileHandle.standardError.write(Data("\(id.label)  \(n) / \(count)\n".utf8))
                    }
                }
            })
        case ("module-live",7...9):
            let levels=args.last=="--levels"
            let request=levels ? Array(args.dropLast()):args
            let record=try interruptibleStream {try LiveRefCLI.rolling(request,stop:$0)}
            if levels {try emit(LiveRefCLI.levels(record))}
            else {try emit(record.receipt)}
        case ("group-live",10):
            try emit(interruptibleStream {try LiveRefCLI.rollingPair(args,stop:$0)})
        case ("live-pilot",8...9):
            try emit(interruptibleStream {try LivePilot.cli(args,stop:$0)})
        case ("live-phase-home",4):
            try emit(LivePhaseRun.restoreOne(try LiveRefCLI.pin(args),generation:FleetNative.coordinator.generation))
        case ("live-clock-pair-disconnected",8):
            try emit(ClockBridgeReport.cli(args))
        case ("live-clock-test-disconnected",9):
            try emit(SyncPulseReport.cli(args))
        case ("live-phase-test-disconnected",8):
            try emit(LivePhaseRun.cli(args))
        case ("live-bus",13...21),("live-bus-records",13...22),("live-bus-pfi1-10x",13...21),("live-bus-test-disconnected",13...18),("live-bus-dma-disconnected",13...18):
            if args[0]=="live-bus-pfi1-10x" || args[0]=="live-bus-records" ||
                (args[0]=="live-bus" && ((Int(args[10]) ?? 0)>65536 || args.contains("--save") || args.last?.hasPrefix("div")==true)) {
                try emit(interruptibleStream {try RecordGroupCLI.run(args,stop:$0)})
            } else {
                try emit(interruptibleStream {try LiveBusCLI.run(args,stop:$0)})
            }
        case ("live-ref",9...11),("live-ref-hold",9...11),("live-ref-clock",12),("live-ref-fast",9...18),("live-ref-test-disconnected",9...10),
             ("live-ref-span-disconnected",9...11),("live-ref-bench-disconnected",9...15):
            try emit(interruptibleStream {try LiveRefCLI.run(args,stop:$0)})
        case ("group-check",2):
            try emit(FleetInspection.check(FleetProfile.load(urls[0]),on:Chassis.scanForDesk().chassis))
        case ("group-info",2):
            try emit(FleetInspection.Recording(FleetArchive.open(urls[0])))
        case ("group-phase",5...260):
            try emit(FleetInspection.Phase(FleetArchive.open(urls[0]),arguments:Array(args.dropFirst(2))))
        case (StreamMemory.pipeCommand,7...22),(SD200PreviewPipe.command,7...22),
             (SD200PreviewPipe.forwardCommand,7...22):
            try interruptibleStream {try SD200MemoryHost.run(args,stop:$0)}
        case (SD200Live.command,7...8):
            try emit(interruptibleStream {try SD200Live.run(args,stop:$0)})
        case (SD200RAMStream.command,4...5),(SD200RAMStream.probeCommand,5...6):
            try emit(interruptibleStream {try SD200RAMStream.run(args,stop:$0)})
        case (SD200ClockSession.command,5...6):
            try emit(SD200ClockSession.run(args))
        case (SD200DualProbeRequest.command,5...6):
            try emit(SD200DualProbeRequest.run(args))
        case (SD200PassiveProbeRequest.command,5):
            try emit(SD200PassiveProbeRequest.run(args))
        case (SD200PrepareAnalogRequest.command,11):
            try emit(SD200PrepareAnalogRequest.run(args))
        case ("desk-front-stream-disconnected",5...10),("desk-monitor-disconnected",5...10):
            try emit(SD200FrontStreamRequest.run(args))
        case ("desk-burst-disconnected",4),("desk-burst-disconnected",7),("desk-burst-disconnected",8):
            try emit(SD200BurstRequest.run(args))
        case ("desk-manual-slots-disconnected",5),("desk-manual-slots-disconnected",7...9),
             ("desk-manual-disconnected",4),("desk-manual-disconnected",6...8),("desk-return-disconnected",4),
             ("desk-manual-repeat-disconnected",5),("desk-manual-repeat-disconnected",7...9):
            try emit(SD200ManualRequest.run(args))
        case ("desk-joint-input-disconnected",6...20):
            try emit(SD200JointInputRequest.run(args))
        case ("desk-input-disconnected",7...16):
            try emit(SD200InputRequest.run(args))
        case ("desk-joint-gate-disconnected",6):
            try emit(SD200GateRequest.run(args))
        case ("desk-start-pair-disconnected",3):
            try emit(SD200LaunchRequest.run(args))
        case ("desk-tick-disconnected",4),("desk-tone-disconnected",4):
            try emit(SD200TickRequest.run(args))
        case ("desk-comparator-start-disconnected",7):
            try emit(SD200ComparatorRequest.run(args))
        case ("desk-sense-disconnected",7):
            try emit(SD200SenseRequest.run(args))
        case ("desk-acquire-disconnected",4...19) where args[1]=="duo" || args[1]=="duo-front" || args[1]=="duo-next":
            try emit(interruptibleStream {try SD200DeskAcquisition.runDuo(args,stop:$0)})
        case ("desk-acquire-disconnected",4...8):
            try emit(SD200DeskAcquisition.run(args))
        case ("record-windows",2):
            guard let saved=SD200SavedWindows(try SD200Recording.open(urls[0])) else {
                throw ScopeError("A full-rate archive with complete segment counts is required")
            }
            try emit(saved)
        case ("record-origin",2):
            guard let report=SD200RecordOrigin(try SD200Recording.open(urls[0])) else {
                throw ScopeError("A full-rate recording with segment events is required")
            }
            try emit(report)
        case ("trigger-list",2):
            guard let list=SD200TriggerList(try SD200Recording.open(urls[0])) else {
                throw ScopeError("A full-rate recording with complete segment timestamps is required")
            }
            FileHandle.standardOutput.write(Data(list.csv().utf8))
        case ("desk-stream-map",3...4):
            guard args.count==3 || args[3]=="--fixture", ["A","B"].contains(args[2]),
                  ["pxduo","pxstream"].contains(urls[0].pathExtension.lowercased()) else {throw ScopeError(usage)}
            let item=try SD200Recording.open(urls[0]).selecting(args[2])
            guard let file=item.streamFile,file.report.card==args[2],
                  file.report.origin==(args.count==4 ? "fixture":"directDMA") else {throw SD200Recording.invalid}
            try emit(file.overview)
        case ("desk-record-arrays",3...4):
            guard args.count==3 || args[3]=="--fixture" else {throw ScopeError(usage)}
            let item=try SD200Recording.open(urls[0])
            try emit(SD200RecordArrays.export(item,to:urls[1],fixture:args.count==4))
        case ("desk-stream-arrays",3...4):
            guard args.count==3 || args[3]=="--fixture" else {throw ScopeError(usage)}
            let item=try SD200Recording.open(urls[0])
            try emit(SD200StreamArrays.export(item,to:urls[1],fixture:args.count==4))
        case ("desk-interleave-use",5...9):
            let selection=Array(args[2...4])+["0"]+Array(args.dropFirst(5))
            try FileHandle.standardOutput.write(contentsOf:DeskAperture.cli(selection,pilot:urls[0]))
        case ("desk-interleave",4...9):
            try FileHandle.standardOutput.write(contentsOf:DeskAperture.cli(Array(args.dropFirst())))
        case ("desk-stream-pairs",5...6):
            let data=try SD200Recording.streamPairCSV(urls[0],arguments:Array(args.dropFirst(2)))
            try FileHandle.standardOutput.write(contentsOf:data)
        case ("desk-analog-paths",1):
            try emit(SD200Native.analogPaths())
        case ("trig-bnc",7...8):
            guard let request=TomicBNCRequest(arguments:Array(args.dropFirst(2))) else {throw ScopeError(usage)}
            try emit(TomicBNCPreview.archived(boundedFile(urls[0],maxMiB:1),request:request))
        case ("desk-trig-bnc",6...7):
            guard let request=TomicBNCRequest(arguments:Array(args.dropFirst())) else {throw ScopeError(usage)}
            try emit(SD200Native.previewBNC(request))
        case ("desk-front-detail",2):
            try emit(SD200Native.frontDetail(args[1]))
        case ("front-detail",2):
            try emit(SD200Recording.frontDetail(at:urls[0]))
        case ("front-detail",3):
            try emit(FrontDiagnostics.archived(table:boundedFile(urls[0],maxMiB:1),
                                               front:boundedFile(urls[1],maxMiB:1)))
        case ("desk-record-threshold",6...10), ("desk-record-threshold-steps",6...10), ("desk-record-threshold-adc",6...10):
            guard let request=RecordThresholdRequest(arguments:Array(args.dropFirst())) else {throw ScopeError(usage)}
            let (steps,adc)=try SD200Native.previewThresholdSteps(request.trigger,position:request.position,acquisition:.records)
            if args[0]=="desk-record-threshold-adc" {
                guard let adc else {throw SD200Plan.changed}
                try emit(adc)
            } else if args[0]=="desk-record-threshold-steps" {try emit(steps)} else {try emit(steps.selected)}
        case ("desk-threshold",5...6), ("desk-threshold-steps",5...6), ("desk-threshold-adc",5...6):
            guard let request=ThresholdRequest(arguments:Array(args.dropFirst())) else {throw ScopeError(usage)}
            let (steps,adc)=try SD200Native.previewThresholdSteps(request)
            if args[0]=="desk-threshold-adc" {
                guard let adc else {throw SD200Plan.changed}
                try emit(adc)
            } else if args[0]=="desk-threshold-steps" {try emit(steps)} else {try emit(steps.selected)}
        case ("desk-link",1):
            try emit(SD200Native.link())
        case ("desk-check",1...2):
            guard args.count==1 || args[1]=="--cache" else { throw ScopeError(usage) }
            try emit(SD200DeskCheck(includeCache:args.count==2))
        #endif
        case ("activate", 1), ("deactivate", 1):
            let delegate = ExtensionRequest { message, code in
                FileHandle.standardOutput.write(Data((message + "\n").utf8))
                if let code { exit(code) }
            }
            delegate.submit(activate: args[0] == "activate")
            withExtendedLifetime(delegate) { dispatchMain() }
        case ("status", 1...2), ("preflight", 1...2):
            if args[0] == "status", args.count == 2,
               !["--require-capabilities", "--require-inventory", "--require-alignment"].contains(args[1]) {
                throw ScopeError(usage)
            }
            let chassis = try Chassis.scan()
            if args[0] == "preflight" {
                let settings = try urls.first.map(ScopeSettings.load) ?? ScopeSettings()
                try emit(Preflight(chassis, settings.plan()))
            } else { try emit(chassis) }
            if !chassis.errors.isEmpty { return 2 }
            if !chassis.probeOK { return 3 }
            if (args[0] == "preflight" || args.count == 2) && !chassis.capabilitiesOK { return 4 }
            if args[0] == "status" && args.last == "--require-alignment" && !chassis.adcAlignmentOK { return 8 }
            if args[0] == "status" && args.last == "--require-inventory" && !chassis.inventoryOK { return 7 }
        case ("example", 1):
            try emit(ScopeSettings())
        case ("example", 2):
            guard let mode = AcquisitionMode(rawValue: args[1]) else { throw ScopeError(usage) }
            try emit(ScopeSettings.preset(mode))
        case ("firmware", 2):
            try emit(FirmwareReport.inspect(urls[0]))
        #if PXIE_TOPAZ_CLIENT
        #if PXIE_FIFO
        #if PXIE_RESPONSE
        #if PXIE_DMA_MAP
        #if PXIE_DMA_LINK
        #if PXIE_DMA_STAMP
        #if PXIE_TOPAZ_A && PXIE_TOPAZ_B
        case (PairedAnalogTrial.inputCommand,7...21):
            let chassis=try Chassis.scan()
            guard let preset=try TomicFrontPreset(snapshot:TopazClient.a.target(chassis,cold:false).probe),
                  let (choice,listener,depth,origin,holdoff,deadline)=PairedAnalogTrial.inputPlan(Array(args.dropFirst(4)),preset:preset) else {throw ScopeError(usage)}
            try emit(TopazClient.jointInput(ids:Array(args[1...2]),folder:URL(fileURLWithPath:args[3],isDirectory:true),choice:choice,listener:listener,origin:origin,holdoff:holdoff,depth:depth,deadline:deadline))
        case (PairedAnalogTrial.seriesCommand,8):
            guard let pass=PairedAnalogTrial.seriesArgument(args[4]),
                  let trigger=FullTriggerChoice(arguments:Array(args.suffix(3))),
                  trigger.sharedSteps(version:TopazClient.version) else {throw ScopeError(usage)}
            let ids=Array(args[1...2]),folder=URL(fileURLWithPath:args[3],isDirectory:true)
            try emit(TopazClient.pairedBurst(ids:ids,folder:folder,trigger:trigger,stepDepth:.four,pass:pass))
        case (PairedAnalogTrial.burstCommand,4),(PairedAnalogTrial.burstCommand,7),(PairedAnalogTrial.burstCommand,8):
            let (trigger,depth)=try PairedAnalogTrial.stepArguments(Array(args.dropFirst(4)),version:TopazClient.version)
            let ids=Array(args[1...2]),folder=URL(fileURLWithPath:args[3],isDirectory:true)
            try emit(TopazClient.pairedBurst(ids:ids,folder:folder,trigger:trigger,stepDepth:depth))
        case (PairedAnalogTrial.command,4),(PairedAnalogTrial.command,7):
            let choice:FullTriggerChoice
            if args.count==4 {choice = .standard("A")}
            else if let selected=FullTriggerChoice(arguments:Array(args[4...])) {choice=selected}
            else {throw ScopeError(usage)}
            let ids=Array(args[1...2]),folder=URL(fileURLWithPath:args[3],isDirectory:true)
            try emit(TopazClient.pairedEdge(ids:ids,folder:folder,trigger:choice))
        case ("prepare-disconnected",4):
            let plan=try NativePrepare.selected(Chassis.scan())
            guard plan.ids==["A":args[1],"B":args[2]],let dir=urls.last else {
                throw ScopeError("Provide the current registry IDs for the boards on ports 2 and 3")
            }
            print(try plan.run(directory:dir).path)
        case ("deferred-disconnected",3):
            guard let role=TopazClient(rawValue:args[1]) else {throw ScopeError(usage)}
            let report=try role.timed(confirmation:args[2],deferred:true)
            try emit(report)
            if !report.verified {return 21}
        case ("pair-trigger-disconnected",3), ("pair-events-disconnected",3), ("pair-timed-disconnected",3):
            let result=try TopazClient.referenceTrial(args[1],args[2],events:args[0]=="pair-events-disconnected",joint:args[0]=="pair-timed-disconnected")
            try emit(result)
            if !result.verified { return 20 }
        case ("listen-disconnected",3):
            guard let role=TopazClient(rawValue:args[1]) else { throw ScopeError(usage) }
            let result=try role.listen(confirmation:args[2])
            try emit(result)
            if !result.verified { return 19 }
        case ("depth-read-disconnected",6), ("depth-rest-disconnected",6):
            let plan=try DepthRequest.selected(Chassis.scan())
            guard plan.label==args[1],plan.ids==["A":args[2],"B":args[3]] else {
                throw ScopeError("Provide both current board IDs and the next segment number")
            }
            if args[0]=="depth-rest-disconnected" {
                let stop=StreamStop()
                let old=Darwin.signal(SIGINT,SIG_IGN)
                let source=DispatchSource.makeSignalSource(signal:SIGINT,queue:.global(qos:.userInitiated))
                source.setEventHandler {stop.request()}
                source.resume()
                defer {source.cancel(); Darwin.signal(SIGINT,old)}
                let files=try plan.runRemaining(manifest:urls[3],directory:urls[4],stop:stop)
                try emit(files.map(\.report))
                if files.last?.report.label != "B2" {return 130}
            } else {
                let file=try plan.run(manifest:urls[3],directory:urls[4])
                try emit(file.report)
            }
        #if PXIE_NATIVE_DESK
        case (DuoRecording.nextCommand,5):
            let dir=URL(fileURLWithPath:args[3],isDirectory:true)
            let root=try SD200Plan.root()
            let status=try InstrumentStatus.scan()
            guard dir.deletingLastPathComponent().standardizedFileURL.path==root.path,
                  dir.resolvingSymlinksInPath().path==dir.path,
                  UUID(uuidString:dir.lastPathComponent)?.uuidString==dir.lastPathComponent,
                  let n=Int(args[4]),String(n)==args[4],(2...Int(PXIeDuoRepeatLimit)).contains(n),
                  status.cards.map(\.identity)==Array(args[1...2])
            else {throw SD200Plan.changed}
            let previous=try DeskDuoSession.previous(n,status:status,in:root)
            let pair=try interruptibleStream {try TopazClient.pairedStream(ids:Array(args[1...2]),folder:dir,
                stop:$0,conditioned:true,seconds:20,pass:n,previous:previous)}
            guard case .waveform(let record)=pair,record.index.round==n else {throw SD200Plan.changed}
            try emit(record.index)
        #endif
        case (DuoRecording.command,4...5),(DuoRecording.frontCommand,4...19):
            guard let (seconds,paths,start,edge,level,step)=DuoPositions.capture(Array(args.dropFirst(4)),conditioned:args[0]==DuoRecording.frontCommand)
            else {throw ScopeError(usage)}
            let dir=URL(fileURLWithPath:args[3],isDirectory:true)
            let pair=try interruptibleStream {try TopazClient.pairedStream(ids:Array(args[1...2]),folder:dir,stop:$0,
                               conditioned:args[0]==DuoRecording.frontCommand,seconds:seconds,positions:paths,sharedStart:start,gateKey:step?.key ?? edge?.key ?? level?.key)}
            switch pair {
            case .waveform(let record): try emit(record.index)
            case .quiet(let proof): try emit(proof)
            }
        case ("stream-disconnected",6...12):
            guard let seconds=Int(args[2]),String(seconds)==args[2],RingReport.limit(seconds)>0,
                  TopazClient(rawValue:args[1]) != nil else {throw ScopeError(usage)}
            let dir=urls[4]
            let stepKey:Int?
            if args.count>=8 && args[7]=="step" {
                guard args.count==9,seconds==40,let key=RingStep.tokenKey(args[8]) else {throw ScopeError(usage)}
                stepKey=key
            } else {stepKey=nil}
            let chassis=try Chassis.scan()
            let waitKey:Int?
            if args.count>=8 && args[7]=="wait" {
                guard (11...12).contains(args.count),chassis.cards.count==2,
                      RingStep.waitSelector(seconds,version:TopazClient.version) != nil,
                      let choice=RingStep.inputChoice(Array(args.dropFirst(8)),board:chassis.cards[args[1]=="A" ? 0:1].probe)
                else {throw ScopeError(usage)}
                waitKey=choice.key
            } else {waitKey=nil}
            let wide=args.count==8 && args[7]=="wide"
            let bulk=args.count==8 ? BulkRate(token:args[7]):nil
            let plan=try RingRequest.selected(chassis,card:args[1],seconds:seconds,stepKey:stepKey,waitKey:waitKey,doubleWindow:wide,bulk:bulk)
            guard plan.ids==["A":args[3],"B":args[4]] else {throw ScopeError("Provide both board IDs for the current chassis")}
            guard String(plan.round)==(args.count>=7 ? args[6]:"1") else {throw ScopeError("Specify recording round \(plan.round)")}
            guard let position=TomicPosition(arguments:Array(args.dropFirst(waitKey != nil ? args.count:stepKey==nil ? 8:9))),
                  position == .zero || plan.finiteSource==PXIeRingAfterFront,
                  plan.priorArgument==(args.count>=8 ? args[7]:nil) else {
                throw ScopeError("Previous capture mismatch. \(plan.priorDescription). End the command for this round with \(plan.round) \(plan.priorArgument ?? "")")
            }
            let file=try interruptibleStream {try plan.capture(directory:dir,stop:$0,position:position)}
            try emit(file.report)
        case ("read-pair-disconnected",4):
            guard let directory=urls.last else { throw ScopeError(usage) }
            let plan=try DirectRequest.selected(Chassis.scan(),mode:.finite,pass:.first,cached:false,shared:true,readPair:true)
            guard plan.ids==["A":args[1],"B":args[2]] else {throw ScopeError("Provide both board IDs")}
            let file=try plan.run(directory:directory)
            try emit(["manifest":file.path,"mode":"shared","round":"1","source":"directDMA"])
        case ("save-cache", 4), ("acquire-disconnected", 6):
            let cached=args[0]=="save-cache"
            let shared=args[1]=="shared"
            guard let mode=AcquisitionMode(rawValue:shared ? "finite":args[1]), let index=Int(args[2]), String(index)==args[2],
                  let pass=FinitePass(rawValue:index), mode == .finite || pass == .first,
                  let directory=urls.last else { throw ScopeError(usage) }
            let plan=try DirectRequest.selected(Chassis.scan(),mode:mode,pass:pass,cached:cached,shared:shared)
            guard cached || plan.ids==["A":args[3],"B":args[4]] else {
                throw ScopeError("Provide the current registry IDs for the boards on ports 2 and 3")
            }
            let file=try plan.run(directory:directory)
            try emit(["manifest":file.path,"mode":args[1],"round":String(index),
                      "source":cached ? "driverCache":"directDMA"])
        #endif
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.streamCommand == name }):
            guard let role=TopazClient.allCases.first(where:{ $0.streamCommand==name }) else { throw ScopeError(usage) }
            let report=try role.streamBlocks(confirmation:args[1])
            try emit(report)
            if !report.verified { return 18 }
        case ("stream-blocks", 2), ("stream-blocks", 3):
            guard let role=TopazClient(rawValue:args[1]) else { throw ScopeError(usage) }
            let report=try role.streamBlocks()
            try emit(report)
            if !report.verified { return 18 }
            if args.count==3 { try report.data().write(to:urls[1],options:.withoutOverwriting) }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.repeatCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.repeatCommand == name }) else { throw ScopeError(usage) }
            let report=try role.liveWindow(confirmation:args[1],pass:2)
            try emit(report)
            if !report.verified { return 17 }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.liveCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.liveCommand == name }) else { throw ScopeError(usage) }
            let report=try role.liveWindow(confirmation:args[1])
            try emit(report)
            if !report.verified { return 17 }
        case ("record-events", 2), ("record-events", 3):
            guard let role=TopazClient(rawValue:args[1]),let pass=FinitePass(rawValue:args.count==3 ? Int(args[2]) ?? 0 : 1)
            else { throw ScopeError(usage) }
            let report=try role.recordEvents(pass:pass)
            try emit(report)
            if !report.verified { return 16 }
        case ("dma-wave", 2), ("dma-wave", 3):
            guard let role = TopazClient(rawValue: args[1]) else { throw ScopeError(usage) }
            let report = try role.wave()
            try emit(report)
            if args.count==3 && report.transferVerified {
                try report.data().write(to:urls[1],options:.withoutOverwriting)
            }
            if !report.payloadQualified { return 15 }
        case (let name, 3) where TopazClient.allCases.contains(where: { $0.waveCommand == name || $0.waveSecondCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.waveCommand == name || $0.waveSecondCommand == name }),
                  ["1","2"].contains(args[2]), let record=Int(args[2])
                else { throw ScopeError(usage) }
            let report = try role.wave(confirmation: args[1],record:record,pass:name==role.waveCommand ? .first : .second)
            try emit(report)
            if !report.payloadQualified { return 15 }
        case ("finite", 2), ("finite", 3):
            guard let role=TopazClient(rawValue:args[1]),let pass=FinitePass(rawValue:args.count==3 ? Int(args[2]) ?? 0 : 1)
            else { throw ScopeError(usage) }
            let report=try role.finite(pass:pass)
            try emit(report)
            if !report.verified { return 14 }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.recordCommand == name || $0.recordSecondCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.recordCommand == name || $0.recordSecondCommand == name })
                else { throw ScopeError(usage) }
            let report = try role.timed(confirmation: args[1],pass:name==role.recordCommand ? .first : .second)
            try emit(report)
            if !report.verified { return 14 }
        case (let key,let n) where (n==4 || n==7) && TopazClient.allCases.contains(where:{FullAnalogTrial.commandRound(key,$0.name) != nil}):
            guard let role=TopazClient.allCases.first(where:{FullAnalogTrial.commandRound(key,$0.name) != nil}),
                  let round=FullAnalogTrial.commandRound(key,role.name) else {
                throw ScopeError(usage)
            }
            let choice:FullTriggerChoice
            if n==4 { choice = .standard(role.name) }
            else if let selected=FullTriggerChoice(arguments:Array(args[4...])) { choice=selected }
            else { throw ScopeError(usage) }
            try emit(role.fullEdge(ids:Array(args[1...2]),folder:URL(fileURLWithPath:args[3],isDirectory:true),
                                   trigger:choice,round:round))
        case (let key,2) where key==AnalogCapture.cache || TopazClient.allCases.contains(where:{AnalogCapture.command($0.name)==key}),
             (let key,5) where TopazClient.allCases.contains(where:{AnalogCapture.command($0.name)==key}):
            let cached = key==AnalogCapture.cache
            guard let role = cached ? TopazClient(rawValue:args[1]) :
                    TopazClient.allCases.first(where:{AnalogCapture.command($0.name)==key})
            else { throw ScopeError(usage) }
            let trigger=args.count==5 ? FullTriggerChoice(arguments:Array(args.suffix(3))) : nil
            guard args.count==2 || trigger != nil else { throw ScopeError(usage) }
            let capture = try role.edgeRecording(confirmation:cached ? nil : args[1],trigger:trigger)
            // Preserve the initial diagnostic output even if integrity
            // verification rejects a partial transfer or an absent edge.
            try emit(capture)
            guard let _ = try? capture.verified() else { return 22 }
        case (let key, 2) where AnalogTest.allCases.contains(where:{ $0.cacheCommand == key }):
            guard let test = AnalogTest.allCases.first(where:{ $0.cacheCommand == key }),
                  let role = TopazClient(rawValue:args[1]) else { throw ScopeError(usage) }
            let report = try role.analogTest(test)
            try emit(report)
            if !report.passed { return 21 }
        case (let key, let n) where ((2...4).contains(n) || n==6) && AnalogTest.allCases.contains(where: { test in
            TopazClient.allCases.contains(where:{ test.command($0.name) == key })
        }):
            guard let role = TopazClient.allCases.first(where:{ c in
                AnalogTest.allCases.contains(where:{ $0.command(c.name) == key })
            }), let test = AnalogTest.allCases.first(where:{ $0.command(role.name) == key })
            else { throw ScopeError(usage) }
            let span=n>=3 ? TomicProfile.testRanges.first(where:{String($0)==args[2]}):nil
            let band=n>=4 ? TomicFrontPreset.bands.first(where:{String($0)==args[3]}):nil
            guard n==2 || (test == .front && span != nil && (n==3 || band != nil)) else {throw ScopeError(usage)}
            var second:TomicFrontPreset?
            if n==6 {
                guard let x=TomicProfile.testRanges.first(where:{String($0)==args[4]}),
                      let y=TomicFrontPreset.bands.first(where:{String($0)==args[5]}),
                      let setting=TomicFrontPreset(rangeMV:x,bandMHz:y),x != span || y != band
                else {throw ScopeError(usage)}
                second=setting
            }
            let report = try role.analogTest(test,confirmation:args[1],rangeMV:span,bandMHz:band,secondPreset:second)
            try emit(report)
            if !report.passed { return 21 }
        case (LaunchPair.cache,2) where args[1]=="AB":
            try emit(TopazClient.launchPair())
        case (LaunchPair.command,3):
            try emit(TopazClient.launchPair(ids:Array(args[1...2])))
        case (TickReport.cache,2):
            guard let role=TopazClient(rawValue:args[1]) else {throw ScopeError(usage)}
            try emit(role.tickReport())
        case (TickReport.command,4),(TickReceiver.tone.command,4):
            guard let role=TopazClient(rawValue:args[1]),
                  let source=TickReceiver.allCases.first(where:{$0.command==args[0]}) else {throw ScopeError(usage)}
            try emit(role.tickReport(ids:Array(args[2...3]),receiver:source))
        case (BurstReport.cache,2):
            guard let role=TopazClient(rawValue:args[1]) else {throw ScopeError(usage)}
            try emit(role.burstCache())
        case (BurstReport.command,5),(BurstReport.command,8),(BurstReport.command,9):
            let (edge,depth)=try BurstReport.arguments(Array(args.dropFirst(4).dropLast()),version:TopazClient.version)
            guard let role=TopazClient(rawValue:args[1]) else {throw ScopeError(usage)}
            try emit(role.receiveBurst(ids:Array(args[2...3]),folder:URL(fileURLWithPath:args[args.count-1],isDirectory:true),trigger:edge,depth:depth))
        case (ManualReport.cache,2):
            guard let role=TopazClient(rawValue:args[1]) else {throw ScopeError(usage)}
            try emit(role.manualCache())
        case (ManualReport.repeatCommand,6),(ManualReport.repeatCommand,8...10):
            guard let role=TopazClient(rawValue:args[1]),let round=Int(args[5]),
                  (2...PXIeFullPasses).contains(round),String(round)==args[5],
                  let position=TomicPosition(arguments:Array(args.dropFirst(6))) else {throw ScopeError(usage)}
            try emit(role.receiveManual(ids:Array(args[2...3]),folder:URL(fileURLWithPath:args[4],isDirectory:true),
                                        position:position,round:round))
        case (ManualReport.slotsCommand,6),(ManualReport.slotsCommand,8...10):
            guard let role=TopazClient(rawValue:args[1]),let depth=ManualReport.slotCount(args[5]),
                  let position=TomicPosition(arguments:Array(args.dropFirst(6))) else {throw ScopeError(usage)}
            try emit(role.receiveManual(ids:Array(args[2...3]),folder:URL(fileURLWithPath:args[4],isDirectory:true),
                                        position:position,depth:depth))
        case (ManualReport.command,5),(ManualReport.command,7...9),(ManualReport.stepCommand,5):
            guard let role=TopazClient(rawValue:args[1]),
                  let position=TomicPosition(arguments:Array(args.dropFirst(5))) else {throw ScopeError(usage)}
            try emit(role.receiveManual(ids:Array(args[2...3]),folder:URL(fileURLWithPath:args[4],isDirectory:true),
                                        change:args[0]==ManualReport.stepCommand,position:position))
        case (InputReport.cache,2):
            guard let role=TopazClient(rawValue:args[1]) else {throw ScopeError(usage)}
            try emit(role.inputCache())
        case (InputReport.command,8...17):
            let chassis=try Chassis.scan()
            guard let role=TopazClient(rawValue:args[1]),
                  let preset=try TomicFrontPreset(snapshot:role.target(chassis,cold:false).probe),
                  let (choice,depth,origin,arm,holdoff,series,deadline)=InputDepth.parse(Array(args.dropFirst(4).dropLast()),preset:preset) else {throw ScopeError(usage)}
            try emit(role.receiveInput(ids:Array(args[2...3]),choice:choice,
                                       folder:URL(fileURLWithPath:args.last!,isDirectory:true),depth:depth,origin:origin,arm:arm,holdoff:holdoff,series:series,deadline:deadline))
        case (JointGate.cache,2) where args[1]=="AB":
            try emit(TopazClient.jointGate())
        case (JointGate.command,6):
            guard let choice=FullTriggerChoice(arguments:Array(args[3...5])) else {throw ScopeError(usage)}
            try emit(TopazClient.jointGate(ids:Array(args[1...2]),choice:choice))
        case (ComparatorStart.cache,2):
            guard let role=TopazClient(rawValue:args[1]) else {throw ScopeError(usage)}
            try emit(role.comparatorStart())
        case (ComparatorStart.command,7):
            guard let role=TopazClient(rawValue:args[1]),
                  let choice=FullTriggerChoice(arguments:Array(args[4...6])) else {throw ScopeError(usage)}
            try emit(role.comparatorStart(ids:Array(args[2...3]),choice:choice))
        case (SenseReport.cache,2):
            guard let role=TopazClient(rawValue:args[1]) else {throw ScopeError(usage)}
            try emit(role.senseReport())
        case (SenseReport.command,7):
            let chassis=try Chassis.scan()
            guard let role=TopazClient(rawValue:args[1]),
                  let span=try role.target(chassis,cold:false).probe["AnalogRangeMV"],
                  let choice=SenseChoice.decode(Array(args[4...6]),rangeMV:span) else {throw ScopeError(usage)}
            try emit(role.senseReport(ids:Array(args[2...3]),choice:choice))
        case (TomicTrimReport.cache,2):
            guard let role=TopazClient(rawValue:args[1]) else { throw ScopeError(usage) }
            let report=try role.adcTrim()
            try emit(report)
            if !report.passed { return 22 }
        case (let key,2) where TopazClient.allCases.contains(where:{ TomicTrimReport.command($0.name)==key }):
            guard let role=TopazClient.allCases.first(where:{ TomicTrimReport.command($0.name)==key })
            else { throw ScopeError(usage) }
            let report=try role.adcTrim(confirmation:args[1])
            try emit(report)
            if !report.passed { return 22 }
        case (CalibrationHistory.cache, 2):
            guard let role = TopazClient(rawValue:args[1]) else { throw ScopeError(usage) }
            try emit(role.calibrationHistory())
        case ("calibration-cache", 2):
            guard let role = TopazClient(rawValue:args[1]) else { throw ScopeError(usage) }
            let report = try role.calibration()
            try emit(report)
            if !report.verified { return 20 }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.calibrationCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.calibrationCommand == name })
            else { throw ScopeError(usage) }
            let report = try role.calibration(confirmation:args[1])
            try emit(report)
            if !report.verified { return 20 }
        case ("dma-stamp", 2):
            guard let role = TopazClient(rawValue: args[1]) else { throw ScopeError(usage) }
            let report = try role.stamp()
            try emit(report)
            if !report.verified { return 13 }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.stampCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.stampCommand == name })
                else { throw ScopeError(usage) }
            let report = try role.stamp(confirmation: args[1])
            try emit(report)
            if !report.verified { return 13 }
        #endif
        case ("dma-link", 2):
            guard let role = TopazClient(rawValue: args[1]) else { throw ScopeError(usage) }
            let report = try role.link()
            try emit(report)
            if !report.verified { return 12 }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.linkCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.linkCommand == name })
                else { throw ScopeError(usage) }
            let report = try role.link(confirmation: args[1])
            try emit(report)
            if !report.verified { return 12 }
        #endif
        case ("dma-map", 2):
            guard let role = TopazClient(rawValue: args[1]) else { throw ScopeError(usage) }
            let report = try role.mapping()
            try emit(report)
            if !report.verified { return 11 }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.mapCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.mapCommand == name })
                else { throw ScopeError(usage) }
            let report = try role.mapping(confirmation: args[1])
            try emit(report)
            if !report.verified { return 11 }
        #endif
        case ("response", 2):
            guard let role = TopazClient(rawValue: args[1]) else { throw ScopeError(usage) }
            let report = try role.response()
            try emit(report)
            if !report.verified { return 10 }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.responseCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.responseCommand == name })
                else { throw ScopeError(usage) }
            let report = try role.response(confirmation: args[1])
            try emit(report)
            if !report.verified { return 10 }
        #endif
        case ("fifo", 3...4):
            guard let role = TopazClient(rawValue: args[1]), ["normal", "pattern"].contains(args[2])
                else { throw ScopeError(usage) }
            let record = try role.cached(normal: args[2] == "normal")
            if args.count == 4 { try record.csv().write(to: urls[2], options: .withoutOverwriting) }
            else { try emit(record) }
            if !record.verified { return 9 }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.previewCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.previewCommand == name })
                else { throw ScopeError(usage) }
            let report = try role.single(args[1])
            try emit(report)
            if !report.verified { return 9 }
        #endif
        case ("fpga-query", 2), ("fpga-recheck", 2):
            guard let role = TopazClient(rawValue: args[1]) else { throw ScopeError(usage) }
            if args[0] == "fpga-query" {
                try emit(role.queryTarget())
            } else {
                let report = try role.recheck()
                try emit(report)
                if !report.verified { return 6 }
            }
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.command == name }):
            guard let role = TopazClient.allCases.first(where: { $0.command == name }) else { throw ScopeError(usage) }
            let report = try role.configureOnce(args[1])
            try emit(report)
            if !report.verified { return 5 }
        #if PXIE_SURVEY
        case (let name, 2) where TopazClient.allCases.contains(where: { $0.surveyCommand == name }):
            guard let role = TopazClient.allCases.first(where: { $0.surveyCommand == name })
                else { throw ScopeError(usage) }
            let report = try role.surveyOnce(args[1])
            try emit(report)
            if !report.verified { return 7 }
        #endif
        #if PXIE_TOMIC
        case (let name, 2) where TopazClient.allCases.contains(where: {
            $0.startCommand == name || $0.alignCommand == name
        }):
            guard let role = TopazClient.allCases.first(where: { $0.startCommand == name || $0.alignCommand == name })
                else { throw ScopeError(usage) }
            let report = try role.prepareOnce(args[1], align: role.alignCommand == name)
            try emit(report)
            if !report.verified { return 8 }
        #endif
        #endif
        case ("depth-info",2), ("depth-raw",3):
            let file=try DepthFile.open(urls[0])
            if args[0]=="depth-raw" {try file.exportRaw(urls[1])}
            try emit(file.report)
        case ("depth-pair",4):
            let a=try DepthFile.open(urls[0])
            let b=try DepthFile.open(urls[1])
            try a.exportPair(b,to:urls[2])
            try emit([a.report,b.report])
        case ("stream-budget",2):
            if urls[0].pathExtension.lowercased()=="pxduo" {
                let pair=try DuoRecording.open(urls[0])
                try emit([pair.a.budget,pair.b.budget])
            } else {
                try emit([RingFile.open(urls[0]).budget])
            }
        case ("stream-clock",2):
            try emit(RingFile.open(urls[0]).clock)
        case ("step-ranges",2):
            let result:BurstRanges?
            switch urls[0].pathExtension.lowercased() {
            case "pxburst": result=try BurstRanges(BurstFile.open(urls[0]))
            case "pxjoint": result=try BurstRanges(PairedAnalogFile.open(urls[0]))
            default: result=nil
            }
            guard let ranges=result else {throw ScopeError("Select a complete single-board or dual-board segmented internal-step recording")}
            try emit(ranges)
        case ("step-audit",2):
            try emit(LaneExport.inspectSteps(urls[0]))
        case ("lanes-return",2):
            guard let result=try ReturnFile.open(urls[0]).returnResponse else {throw ManualReport.invalid}
            try emit(result)
        case ("lanes-timing",2):
            try emit(LaneExport.timing(urls[0]))
        case ("lanes-levels",2):
            try emit(LaneExport.levels(urls[0]))
        case ("lanes-audit",2):
            try emit(LaneAudit.inspect(urls[0]))
        case ("lanes-export",3):
            try emit(LaneExport.write(urls[0],to:urls[1]))
        case ("joint-levels",2):
            guard urls[0].pathExtension.lowercased()=="pxjoint",
                  let values=try PairedAnalogFile.open(urls[0]).pairedLevels else {throw PairedAnalogFile.invalid}
            try emit(values)
        case ("listener-levels",2):
            guard urls[0].pathExtension.lowercased()=="pxjoint",
                  let value=try PairedAnalogFile.open(urls[0]).listenerLevels
            else {throw ScopeError("A dual-board recording with the receiver's fixed front-end report is required")}
            try emit(value)
        case ("duo-clock",2):
            try emit(DuoClock(DuoRecording.open(urls[0])))
        case ("duo-codes",2):
            try emit(DuoRecording.open(urls[0]).codeReport())
        case ("stream-response",5):
            try emit(StreamResponse(urls))
        case ("stream-probe",2):
            try emit(StreamProbe.read(urls[0]))
        case ("stream-start-levels",2):
            try emit(StreamStartLevels.read(urls[0]))
        case ("stream-levels",2):
            try emit(StreamLevels.read(urls[0]))
        case ("stream-codes",2):
            try emit(RingFile.open(urls[0]).levels)
        case ("stream-info",2), ("stream-export",3):
            let file=try RingFile.open(urls[0])
            if args[0]=="stream-export" {try file.export(urls[1])}
            try emit(file.report)
        case ("pair-export", 3):
            try SharedWindow.export(urls[0],to:urls[1])
        case ("window-info", 2...3), ("window-export", 3...4):
            let exporting=args[0]=="window-export"
            let extra=exporting ? 3 : 2
            let window=try DMAWindow.open(urls[0],selection:args.count>extra ? args[extra] : nil)
            if exporting { try window.csv().write(to:urls[1],options:.withoutOverwriting) }
            try emit(window.summary)
        case ("archive-info", 2...3):
            let record = args.count>2 ? Int(args[2]) ?? 0 : 1
            try emit(CaptureArchive.inspect(urls[0],record:record))
        case ("archive-export", 3...6), ("archive-raw", 3...6):
            let record = args.count>3 ? Int(args[3]) ?? 0 : 1
            let limit = args.count>5 ? Int(args[5]) ?? 0 : Waveform.maxSamples
            guard let first = args.count>4 ? UInt64(args[4]) : UInt64(0) else {
                throw ScopeError("The starting sample within a segment must be a nonnegative integer")
            }
            let data = try CaptureArchive.raw(urls[0],record:record,first:first,limit:limit)
            let out: Data
            if args[0]=="archive-raw" {
                out=data.csv()
            } else {
                let wave=try data.calibrated()
                out=wave.export(wave.whole,relative:false)
            }
            try out.write(to:urls[1],options:.withoutOverwriting)
        case ("front-plan", 1...2):
            let settings = try urls.first.map(ScopeSettings.load) ?? ScopeSettings()
            try emit(FrontEndPlan(settings))
        case ("plan", 1...2):
            let settings = try urls.first.map(ScopeSettings.load) ?? ScopeSettings()
            try emit(settings.plan())
        case ("analyze", 2...3), ("export", 3...5):
            let exporting = args[0] == "export"
            let config = exporting ? 2 : 1
            let settings = urls.count > config ? try ScopeSettings.load(urls[config]) : nil
            let triggered = settings?.mode == .finite
            let waveform = try Waveform.load(urls[0])
            let records = try settings.map(waveform.windows) ?? [waveform.whole]
            if exporting {
                let number = args.count == 5 ? Int(args[4]) ?? 0 : 1
                guard (1...records.count).contains(number) else { throw ScopeError("Record number out of range.") }
                try waveform.export(records[number - 1], relative: triggered)
                    .write(to: urls[1], options: .withoutOverwriting)
            } else {
                try emit(ReplayReport(waveform, windows: records, triggered: triggered))
            }
        case ("help", 1), ("--help", 1), ("-h", 1):
            print(usage)
        default:
            throw ScopeError(usage)
        }
        return 0
    }
}
