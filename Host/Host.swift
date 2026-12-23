import Foundation
import SystemExtensions

final class ExtensionRequest: NSObject, OSSystemExtensionRequestDelegate {
    private let update: (String, Int32?) -> Void

    init(update: @escaping (String, Int32?) -> Void) { self.update = update }

    func submit(activate: Bool) {
        guard let id = Bundle.main.bundleIdentifier else {
            update("请运行 /Applications 中已签名的 PXIeHost.app", 1)
            return
        }
        let identifier = id + ".probe"
        let request = activate
            ? OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: identifier, queue: .main)
            : OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: identifier, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension old: OSSystemExtensionProperties,
                 withExtension new: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        update("请在系统设置的「通用 → 登录项与扩展 → PXIeHost」中批准。", nil)
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        update(result == .completed ? "扩展请求完成。双卡实际绑定请用 status 确认。" : "系统报告重启后生效，请用 status 复查。", 0)
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        update(String(describing: error as NSError), 1)
    }
}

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
    PXIeHost                           打开 Mac 面板
    PXIeHost activate | deactivate     管理 DriverKit 扩展
    PXIeHost status [--require-capabilities|--require-inventory|--require-alignment]  读取本机机箱、双卡和板卡能力
    PXIeHost example [finite|continuous]   输出设置，finite 为全速多段，continuous 为降采样连续流
    PXIeHost plan [settings.json]      预检采样和触发配置，不写硬件
    PXIeHost front-plan [settings.json] 预检 5160 前端档位与虚拟总线编码，不写硬件
    PXIeHost preflight [settings.json] 结合本机双卡计算端口与传输预算
    PXIeHost firmware 5162.cfg         离线核验 5160 所用的主映像，不写板卡
    PXIeHost window-info <vNN-session.json|*.raw> [A1|A2|B1|B2|AL|BL|AR|BR|AS|BS]
    PXIeHost pair-export <vNN-session.json> out.csv    共用触发，两卡两段原始码
    PXIeHost window-export <vNN-session.json|*.raw> out.csv [A1|A2|B1|B2|AL|BL|AR|BR|AS|BS]
    PXIeHost joint-levels AB.pxjoint                 复核固定偏置共触发记录，按各卡校准表计算 2、4、8 或 16 段电平，保留各路端接与耦合
    PXIeHost listener-levels AB.pxjoint              复核整组后按接收卡 B 的固定零点计算 2、4、8 或 16 段表算电平，需要 v127 及以上
    PXIeHost duo-clock AB.pxduo                       在共同时间段比较两卡写指针速度，不推断相位
    PXIeHost duo-codes AB.pxduo                       同时核对双卡清单、交替回传时间和每卡四列 ADC 整段统计
    PXIeHost stream-response <轮1.pxstream> <轮2.pxstream> <轮3.pxstream> <轮4.pxstream>    用四轮偏置对照识别同卡内部输入
    PXIeHost stream-probe <*.pxstream|AB.pxduo>         核对各列是否符合 1 kHz 方波，仅回放，不启用输出
    PXIeHost stream-levels <*.pxstream|AB.pxduo>        核对同目录前端与 ADC 微调回执，分频 750、1250、6250 或有完整双输入时钟回执的记录可输出表算毫伏。机内阶跃仅显示原始码
    PXIeHost stream-start-levels <A|B.pxstream、A|B-no-start.json、AB.pxduo 或 AB-no-start.json>   v211 起复核等待边沿的表算门限。v213 双卡必须整组验证
    PXIeHost stream-codes input.pxstream              逐列统计已验收的连续流，均值、交流及总有效值、量程边界命中次数
    PXIeHost stream-info input.pxstream               核验每窗、停机状态和全文件摘要
    PXIeHost stream-export input.pxstream out.csv      导出去重后的全部四列原始码
    PXIeHost depth-info input.pxdepth            核对完整全速记录、事件和四段短窗
    PXIeHost depth-raw input.pxdepth output.raw  导出不含对齐余量的四列原始字
    PXIeHost depth-pair A1.pxdepth B1.pxdepth out.csv  导出同段双卡全长对照，按估计参考位置分组
    PXIeHost stream-budget <*.pxstream|AB.pxduo>    统计回传速率、写指针余量和读窗耗时，按卡输出
    PXIeHost stream-clock <*.pxstream>        只读比较写指针与 Mac 计时，未校准
    PXIeHost step-ranges <*.pxburst|*.pxjoint>  逐列比较机内阶跃的过阈位置、等效变化量和共触发的六组段间隔
    PXIeHost step-audit <*.pxedge|*.pxfast|*.pxburst|*.pxjoint>  只读复算机内阶跃的门限、等效变化和校准表偏差
    PXIeHost lanes-return <*.pxreturn>  复核回程 DAC、锁存时间及参考后穿越
    PXIeHost lanes-timing <*.pxinput|*.pxpassive|*.pxfast|*.pxburst|*.pxjoint|*.pxedge>  导出模拟触发的组内分数及相邻段间隔，双卡记录仅 A
    PXIeHost lanes-levels <*.pxinput|*.pxpassive|*.pxmanual>  固定偏置各段的表算电平、RMS、边界码和采样穿越位置
    PXIeHost lanes-audit <*.pxdepth|*.pxfast|*.pxburst|*.pxjoint|*.pxstream|*.pxduo|*.pxinput|*.pxpassive|*.pxmanual|*.pxreturn>  只读复核每卡四列在五个组间距的相关性
    PXIeHost lanes-export <vNN-session.json|*.pxstream|*.pxdepth|*.pxedge|*.pxfast|*.pxburst|*.pxjoint|*.pxduo|*.pxinput|*.pxpassive|*.pxmanual|*.pxreturn> <新目录>  输出 ScopeDesk 可读的四列或八列有符号原始码
    波形回放和导出仅读本地文件。window-export 保留板载字序号，pair-export 以每个参考位置为零配对。
    PXIeHost archive-info input.pxcap [record]
    PXIeHost archive-export input.pxcap out.csv [record [first [count]]]
    PXIeHost archive-raw input.pxcap out.csv [record [first [count]]]
    pxcap 须通过全文件校验。段号从 1 起，段内点号从 0 起，一次至多 200 万点。raw 为有符号码，export 需要标定。
    PXIeHost analyze input [settings.json]
    PXIeHost export input out.csv [settings.json [record]]
    input 为带 time_s 列的 CSV 或带增益的 Binary16 JSON。record 从 1 起算。
    """
        #if PXIE_TOPAZ_CLIENT
        let roles = TopazClient.allCases.map(\.name).joined(separator: "|")
        help += "\nPXIeHost fpga-query \(roles)            仅测试与指定卡的授权连接"
        help += "\nPXIeHost fpga-recheck \(roles)          复核本次配置的完成位和 Ohio 标识"
        #if PXIE_DMA_MAP
        #if PXIE_DMA_LINK
        #if PXIE_DMA_STAMP
        #if PXIE_TOPAZ_A && PXIE_TOPAZ_B
        help += "\nPXIeHost joint-input-disconnected <A-ID> <B-ID> <目录> 0|1 rising|falling <mV> [<偏置0> <偏置1>] [ac0|ac1|ac01] [50r0|50r1|50r01] [h1|h5|h10] [B <偏置0> <偏置1> [ac0|ac1|ac01] [50r0|50r1|50r01]] [4r|8r|16r] [pre25|pre50|pre75] [hold2500us|hold5000us|hold10000us|hold20000us] [wait100ms|wait200ms]    断线，A 硬件边沿经 PXI_Trig0 触发双卡，默认两段，未满仅保存到期证据。默认等待 40 ms，释抑上限随段数和等待档变化"
        help += "\nPXIeHost joint-series-disconnected <A-ID> <B-ID> <目录> 1|2|3|4 0|1 rising|falling mV    断线时按轮次显式申请一组四段，须使用新目录"
        help += "\nPXIeHost joint-burst-disconnected <A-ID> <B-ID> <目录> [0|1 rising|falling mV [4r|8r|16r]]    断线时一次武装，A 的比较器经 PXI_Trig0 共触发两卡，默认各四段，限两卡 1 Vpp 20 MHz，默认 A0 上升 0 mV，可设 ±40 mV，步长 5 mV"
        help += "\nPXIeHost joint-edge-once <A-ID> <B-ID> <目录> [0|1 rising|falling mV]    仅断线，A 模拟边沿经 PXI_Trig0 共触发两卡各两段，生成 AB.pxjoint"
        help += "\nPXIeHost prepare-disconnected <A-ID> <B-ID> <新目录>    断线状态下准备双卡并保存报告"
        help += "\nPXIeHost deferred-disconnected A|B <0xID>    两段均停止后才启动事件 DMA"
        help += "\nPXIeHost pair-timed-disconnected <A-ID> <B-ID>    断线共用触发，依次回传两卡事件"
        help += "\nPXIeHost pair-events-disconnected <A-ID> <B-ID>    断线双段共用参考，B 在完成后回传事件"
        help += "\nPXIeHost pair-trigger-disconnected <A-ID> <B-ID>    断线测试 A 经 PXI_Trig0 触发 B 两次，仅板载记录"
        help += "\nPXIeHost listen-disconnected A|B <0xID>    断线测试 PXI_Trig0 等待状态，只接收，无 DMA"
        help += "\nPXIeHost save-cache <finite|shared|continuous> <轮次> <新目录>    只读两卡缓存，完整校验后保存"
        help += "\nPXIeHost acquire-disconnected <finite|shared|continuous> <轮次> <A_ID> <B_ID> <新目录>    已准备且外部线缆断开时采集一次"
        help += "\nPXIeHost depth-rest-disconnected A1|A2|B1|B2 <A-ID> <B-ID> <vNN-session.json> <长记录目录>    从指定的下一段依序读到 B2，Ctrl-C 在段间停止"
        help += "\nPXIeHost depth-read-disconnected A1|A2|B1|B2 <A-ID> <B-ID> <vNN-session.json> <长记录目录>    共用触发后读取当前段，不再武装"
        help += "\n20s-pxi0、150s-pxi0、900s-pxi0 仅限机箱隔离且 PXI_Trig0 空闲。A 发一次开始触发，B 接收。纯时长参数使用独立启动。"
        help += "\nPXIeHost duo-stream-disconnected | duo-front-disconnected <A-ID> <B-ID> <空目录> [4s|10s|16s|20s|20s-pxi0|150s-pxi0|900s-pxi0|30s|40s|45s|60s|120s|150s|180s|300s|900s]    断线双卡并行采集，交替回传。默认 8 秒。4/10/30/45/180 秒分频 1250，8/60 秒分频 2500，16/120 秒分频 5000，20/150/900 秒分频 6250，40/300 秒分频 12500。Ctrl-C 等两卡的当前逻辑窗口完整回传后停止。duo-front 可追加 [A n0 n1 [acX] [50rY]] [B n0 n1 [acX] [50rY]]"
        help += "\nPXIeHost stream-disconnected A|B 1 <A-ID> <B-ID> <录制目录> 1 wide   断线分步验证 326 个大窗口，双卡前端均为 1 Vpp、20 MHz、1 MΩ 直流零偏置"
        help += "\nPXIeHost stream-disconnected A|B 20|40 <A-ID> <B-ID> <录制目录> 1 wait 0|1 rising|falling <mV> [h1|h5|h10]   断线等待模拟边沿，门限为所选通道量程的 −25% 至 +25%，步长 0.25%，可选回差为量程的 1%、5% 或 10%。无沿只保存停机报告。"
        help += "\nPXIeHost stream-disconnected A|B 1|2|3|4|8|10|12|16|18|20|30|40|45|60|120|150|180|300|900 <A-ID> <B-ID> <录制目录> [轮次] [finite1|finite2|depth|front [偏置步数0 偏置步数1 [ac0|ac1|ac01] [50r0|50r1|50r01]]]    断线连续写盘，Ctrl-C 请求提前停止。3/18 秒为分频 750，只提供原始码。45、180 秒为分频 1250，900 秒为分频 6250。这三档允许跨界，完成 A 后 B 须选相同时长，结束后不能续轮。A 新建目录，B 选择同一目录。"
        help += "\nPXIeHost read-pair-disconnected <A-ID> <B-ID> <新目录>    已有双卡事件后回传四段，不重新武装"
        help += "\n    shared 为第 1 轮，未分频，A 经背板共同触发两卡两段。finite 为 1 或 2 轮中的一轮，各卡先后两段。continuous 为第 1 轮，各卡先后 264 窗。"
        #endif
        help += "\nPXIeHost stream-blocks \(roles) [out.raw]   读取已保存的连续窗口，核验后按组去重导出"
        help += "\nPXIeHost record-events \(roles) [1|2]    只读已保存的板载触发事件"
        help += "\nPXIeHost dma-wave \(roles) [out.raw]   核对只读缓存，导出原始字节"
        help += "\nPXIeHost finite \(roles) [1|2]    只读板载记录的计数与停机状态"
        help += "\nPXIeHost edge-record-cache \(roles)   只读本次模拟边沿、事件和两段波形缓存"
        help += "\nPXIeHost front-test-cache|edge-test-cache \(roles)    复核本次已保存的前端和硬件触发报告"
        help += "\nPXIeHost input-cache A|B   只读固定偏置接收结果"
        help += "\nPXIeHost input-disconnected A|B <A-ID> <B-ID> 0|1 rising|falling <mV> [<偏置0> <偏置1>] [ac0|ac1|ac01] [50r0|50r1|50r01] [h1|h5|h10] [1r|4r|8r|16r] [pre25|pre50|pre75] [hold2500us|hold5000us|hold10000us|hold20000us] [arm1…4|series1…4|wait100ms|wait200ms] <目录>   断线，一次武装等待 1、2、4、8 或 16 个边沿。默认 40 ms，延长等待仅限单次武装。arm 仅无段可续时再等，series 仅整组保存后再采。最多手动四次。16r 无 hold。超时只返回报告"
        help += "\n固定偏置接收与共触发电平按触发输入量程的 0.25% 步进，限 ±25%，使用十进制 mV，例如 50 mVpp 档为 0.125 mV 步进"
        help += "\nPXIeHost sense-cache A|B   只读已完成的模拟比较器静默检查"
        help += "\nPXIeHost sense-disconnected A|B <A-ID> <B-ID> 0|1 rising|falling <mV>   断线，检查静默和恢复"
        help += "\nPXIeHost adc-trim-cache \(roles)       只读 ADC 微调和寄存器读回报告"
        help += "\nPXIeHost calibration-cache \(roles)   读取已校验的数值缓存，不访问 EEPROM"
        help += "\nPXIeHost desk-calibration-history \(roles)   读取缓存中的外校和自校日期、次数及温度"
        help += "\nPXIeHost dma-stamp \(roles)       只读回传测试缓存及原始时间戳"
        #endif
        help += "\nPXIeHost dma-link \(roles)        只读取链检查缓存"
        #endif
        help += "\nPXIeHost dma-map \(roles)        只读映射检查缓存，不触发 DMA"
        #endif
        #if PXIE_RESPONSE
        help += "\nPXIeHost response \(roles)    只读 7 帧偏置测试缓存和各支路的响应"
        #endif
        #if PXIE_FIFO
        help += "\nPXIeHost fifo \(roles) pattern|normal [out.csv]    查询或导出缓存的内部图样或正常模式原始短记录，不访问 BAR"
        #endif
        for role in TopazClient.allCases {
            help += "\nPXIeHost \(role.command) <0xID>    单次易失性配置 \(role.name) 卡 FPGA，会写入预定寄存器"
            #if PXIE_SURVEY
            help += "\nPXIeHost \(role.surveyCommand) <0xID>    单次读取 \(role.name) 卡状态及能力表，仅在跨页时临时切换 EEPROM 窗口"
            #endif
            #if PXIE_DMA_MAP
            #if PXIE_DMA_LINK
            #if PXIE_DMA_STAMP
            help += "\nPXIeHost \(role.streamCommand) <0xID>   断开输入，一次武装 \(PXIeStreamBlocks) 个重叠窗口，临时主控"
            help += "\nPXIeHost \(role.repeatCommand) <0xID>  首轮均通过后，断开输入再武装一次，临时主控"
            help += "\nPXIeHost \(role.liveCommand) <0xID>  断开输入，等待参考期间只读首个 \(PXIeWaveBytes) 字节窗口，临时主控"
            help += "\nPXIeHost \(role.recordSecondCommand) <0xID>   首轮全通过后，断开输入再采两段，临时主控"
            help += "\nPXIeHost \(role.waveSecondCommand) <0xID> <1|2>   断开输入，回传第二轮指定段，临时主控"
            help += "\nPXIeHost \(role.waveCommand) <0xID> <1|2>   断开输入，按段回传 \(PXIeWaveBytes) 字节 ADC 原始字，临时主控"
            help += "\nPXIeHost \(role.recordCommand) <0xID>      断开输入，一次武装两段\(["内部图样","正常 ADC"][PXIeRecordNormalADC])及事件，临时主控、限 \(PXIeEventBytes) 字节"
            help += "\nPXIeHost \(AnalogTest.front.command(role.name)) <0xID> [输入0量程 [带宽 [输入1量程 带宽]]]    断线 1 MΩ 直流七帧测试。量程 50 至 50000 mVpp 共十档，带宽 20、175 或 300 MHz。默认 1000 和 20。两路相同只传一组"
            help += "\nPXIeHost \(FullAnalogTrial.command(role.name)) <A-ID> <B-ID> <目录> [0|1 rising|falling 门限mV]    断线全速模拟触发两段，门限 -40 到 40，步进 5，默认 A0 上升 B1 下降 0 mV，输出 .pxfast"
            help += "\nPXIeHost full-edge-\(role.name.lowercased())-round-<2|3|4> <A-ID> <B-ID> <新一轮目录> [0|1 rising|falling 门限mV]    按 A、B 顺序继续断线全速自检"
            help += "\nPXIeHost \(AnalogCapture.command(role.name)) <0xID> [0|1 rising|falling mV]    断线机内阶跃，÷1250 两段 DMA。默认 A0 上升、B1 下降，0 mV"
            help += "\nPXIeHost \(AnalogTest.edge.command(role.name)) <0xID>    断线模拟硬件边沿双段测试，无软件参考脉冲"
            help += "\nPXIeHost \(TomicTrimReport.command(role.name)) <0xID>    外部断线，按 A、B 各应用一次本卡 ADC 校准并读回"
            help += "\nPXIeHost \(role.calibrationCommand) <0xID>       准备完成后按 A、B 各读一次固定校准区"
            help += "\nPXIeHost \(role.stampCommand) <0xID>       断开输入，临时主控，一次内部事件与最多 40 字节时间戳 DMA"
            #endif
            help += "\nPXIeHost \(role.linkCommand) <0xID>       临时打开总线主控，一次终止链读取，两路数据流保持关闭"
            #endif
            help += "\nPXIeHost \(role.mapCommand) <0xID>        检查驱动缓冲映射和状态，不启动 DMA"
            #endif
            #if PXIE_RESPONSE
            help += "\nPXIeHost \(role.responseCommand) <0xID>    输入断开，执行一次固定 7 帧偏置响应测试"
            #endif
            #if PXIE_TOMIC
            help += "\nPXIeHost \(role.startCommand) <0xID>      启动 \(role.name) 卡时钟、前端及板载存储，须断开 BNC"
            #if PXIE_FIFO
            help += "\nPXIeHost \(role.alignCommand) <0xID>    对齐 ADC 并核对 96 个内部测试码，须断开 BNC"
            help += "\nPXIeHost \(role.previewCommand) <0xID>    触发一帧 96 字预览，每卡至多 64 帧，输入保持断开"
            #else
            help += "\nPXIeHost \(role.alignCommand) <0xID>        检查 \(role.name) 卡时钟并执行一次 ADC 内部测试对齐"
            #endif
            #endif
        }
        #endif
        #if PXIE_NATIVE_DESK
        help += "\nPXIeHost desk                         启动内置 ScopeDesk，直接连接本机驱动"
        help += "\nPXIeHost desk-ram-stream-disconnected <A-ID> <B-ID> \(BulkRate.allCases.map(\.token).joined(separator:"|"))|1s-wide|秒数 [--save]   全断线，两卡已准备为 1 Vpp、20 MHz 高阻直流。先 A 后 B 在内存收流并测速。仅 --save 在停机后保存。"
        help += "\nPXIeHost desk-ram-stream-disconnected <A-ID> <B-ID> duo-<秒数> [--save]   同上，双卡同时收流。duo-20-pxi0、duo-150-pxi0 和 duo-900-pxi0 显式请求共享启动。"
        help += "\nPXIeHost desk-pfi1-burst <A-ID> <B-ID> A|B|AB open|coax-ch0|coax-ch1|p6139b-open|p6139b-ch0|p6139b-ch1 [--save]   四路须同档直流高阻。直连 10 Vpp、20 MHz。P6139B 专用 1 Vpp、20 或 300 MHz，接线时须用 10× 探头。禁止 50 Ω 端接和外部源。先 A 后 B 采到内存，指定卡输出约 64 ms。"
        help += "\n旧版 desk-front-stream-disconnected 和 desk-monitor-disconnected 仍会写入录制目录。仅收至内存时用 desk-ram-stream-disconnected 或 ScopeDesk 的连续流。"
        help += "\nPXIeHost desk-analog-prepare-disconnected <A-ID> <B-ID> <A0 mVpp> <MHz> <A1 mVpp> <MHz> <B0 mVpp> <MHz> <B1 mVpp> <MHz>   断线，ScopeDesk 直连校准表、ADC 微调和四路高阻直流验证，不武装触发器"
        help += "\nPXIeHost desk-front-stream-disconnected A|B <A-ID> <B-ID> 20s-edge|40s-edge [A 的会话 UUID] 0|1 rising|falling <mV> [h1|h5|h10]   实验性模拟 START，断线等待指针移动。沿用本卡两路高阻直流设置，门限为所选通道量程的 −25% 至 +25%，步长 0.25%，可选回差为量程的 1%、5% 或 10%。"
        help += "\nPXIeHost desk-front-stream-disconnected A|B <A-ID> <B-ID> 40s-ch0-rise|40s-ch1-rise|40s-ch0-fall|40s-ch1-fall [A 的会话 UUID]   实验性模拟 START，断线机内阶跃尝试启动 40 秒流，1 Vpp、20 MHz、高阻直流。上升 −40 mV，下降 +40 mV。仅原始码。"
        help += "\nPXIeHost desk-monitor-disconnected A|B <A-ID> <B-ID> 1|2|8|12|16|40|60|120|300 [A 的会话 UUID] [偏置步数0 偏置步数1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   断线单卡双输入连续流，另返回 ScopeDesk 最后一窗的预览读数和包络。时钟或校准依据不足时只显示原始码。"
        help += "\nPXIeHost desk-monitor-disconnected A|B <A-ID> <B-ID> 1s-wide [A 的会话 UUID]   ScopeDesk 断线验证 D500 大窗口和预览，每卡限首轮一次"
        help += "\nPXIeHost desk-front-stream-disconnected A|B <A-ID> <B-ID> <秒> [A 的会话 UUID] [偏置步数0 偏置步数1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   ScopeDesk 断线固定前端连续流。10 Vpp、直流、20 MHz 高阻时，5 秒独立核对，6、9、15 秒按档各四轮核对"
        help += "\nPXIeHost desk-return-disconnected A|B <A-ID> <B-ID>   断线 2 Vpp 高阻直流回程测试，两段本地参考"
        help += "\nPXIeHost desk-manual-repeat-disconnected A|B <A-ID> <B-ID> <2|3|4> [n0 n1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   本地参考续采，逐轮先 A 后 B"
        help += "\nPXIeHost desk-burst-disconnected A|B <A-ID> <B-ID> [0|1 rising|falling mV [4r|8r|16r]]   ScopeDesk 比较器自测，一次武装，默认四段。断开全部线缆，本卡两路高阻直流，量程和带宽相同。门限不超过量程的 4% 或 ±40 mV 中较小值，步长 5 mV。默认 A0 上升、B1 下降，0 mV"
        help += "\nPXIeHost desk-manual-slots-disconnected A|B <A-ID> <B-ID> 4r|8r|16r [n0 n1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   ScopeDesk 本地参考，断线，一次武装，不续采"
        help += "\nPXIeHost desk-manual-disconnected A|B <A-ID> <B-ID> [n0 n1 [ac0|ac1|ac01] [50r0|50r1|50r01]]   ScopeDesk 固定偏置本地参考双段采集，偏置为量程的 n/32，各取 −4…4。直流居中时省略。ac0、ac1 或 ac01 指定交流耦合输入。50r0、50r1 或 50r01 指定 50 Ω 输入，限 50 mVpp 至 5 Vpp，5 Vpp 时该输入只允许零偏置，外部接线须断开"
        help += "\nPXIeHost desk-joint-input-disconnected <A-ID> <B-ID> 0|1 rising|falling <mV> [<偏置0> <偏置1>] [ac0|ac1|ac01] [50r0|50r1|50r01] [h1|h5|h10] [B <偏置0> <偏置1> [ac0|ac1|ac01] [50r0|50r1|50r01]] [4r|8r|16r] [pre25|pre50|pre75] [hold2500us|hold5000us|hold10000us|hold20000us] [wait100ms|wait200ms]   ScopeDesk 直连，固定偏置共触发，须断线，默认两段。默认等待 40 ms，释抑上限随段数和等待档变化"
        help += "\nPXIeHost desk-input-disconnected A|B <A-ID> <B-ID> 0|1 rising|falling <mV> [<偏置0> <偏置1>] [ac0|ac1|ac01] [50r0|50r1|50r01] [h1|h5|h10] [1r|4r|8r|16r] [pre25|pre50|pre75] [hold2500us|hold5000us|hold10000us|hold20000us] [arm1…4|series1…4|wait100ms|wait200ms]   ScopeDesk 固定偏置 1、2、4、8 或 16 段接收。默认 40 ms，延长等待仅限单次武装。arm 仅无段可续时再等，series 仅整组保存后再采。最多手动四次。16r 使用默认保持时间"
        help += "\nPXIeHost desk-tick-disconnected A|B <A-ID> <B-ID>   ScopeDesk 直连内部参考计数器，仅在全部断线时执行"
        help += "\nPXIeHost desk-joint-gate-disconnected <A-ID> <B-ID> <0|1> <rising|falling> <-40…40 mV，步长 5>   双卡断线模拟开始，A 比较器经 PXI_Trig0 到 B，无 DMA"
        help += "\nPXIeHost joint-gate-cache AB                         只读双卡模拟开始回执"
        help += "\nPXIeHost desk-start-pair-disconnected <A-ID> <B-ID>   双卡断线开始试验，A 只发一次 PXI_Trig0，无波形或事件 DMA"
        help += "\nPXIeHost start-pair-cache AB                         只读双卡开始试验回执"
        help += "\nPXIeHost desk-tone-disconnected A|B <A-ID> <B-ID>   ScopeDesk 只选内部 TestTone 接收，全部断线，与计数器试验互斥"
        help += "\nPXIeHost tick-cache A|B   读取上次内部参考测试结果"
        help += "\nPXIeHost desk-sense-disconnected A|B <A-ID> <B-ID> 0|1 rising|falling <mV>   ScopeDesk 直连断线静默检查"
        help += "\nPXIeHost duo-front-disconnected <A-ID> <B-ID> <空目录> <20s-pxi0-edge|150s-pxi0-edge|900s-pxi0-edge> <0|1> <rising|falling> <mV>    四路分别预检量程和带宽，DC / 1 MΩ 居中，保持断线。A 的比较器门限随所选输入量程限制，最大 ±40 mV，步进 5 mV。B 监听 PXI_Trig0。无沿保存 AB-no-start.json，零波形 DMA"
        help += "\nPXIeHost desk-acquire-disconnected duo-front <A-ID> <B-ID> 20s-pxi0-step <0|1> <rising|falling>    双卡机内阶跃自检。所有外线断开，PXI_Trig0 空闲。两卡须为 1 Vpp、20 MHz、直流高阻居中。A 先回中另一输入，确认无沿，再回中指定输入，上升 −40 mV 或下降 +40 mV。B 只监听。波形仅原始码，无沿不传波形。同样可接在 duo-front-disconnected 空目录之后。"
        help += "\nPXIeHost desk-acquire-disconnected duo-front <A-ID> <B-ID> <20s-pxi0-edge|150s-pxi0-edge|900s-pxi0-edge> <0|1> <rising|falling> <mV>    同上，使用 ScopeDesk 直连目录"
        help += "\nPXIeHost desk-acquire-disconnected duo-front <A-ID> <B-ID> <20s-pxi0-level|150s-pxi0-level|900s-pxi0-level> <0|1> <rising|falling> <-100…100> <auto|h1|h5|h10>    A 的触发电平以所选通道量程的 1/400 为一步，迟滞选自动或 1%、5%、10%，复位过界时拒绝。可追加 [A 步0 步1 [ac0|ac1|ac01] [50r0|50r1|50r01]] [B 步0 步1 [ac0|ac1|ac01] [50r0|50r1|50r01]]。偏置每步为该输入量程的 1/32。50 Ω 仅限 5 Vpp 以内，5 Vpp 时偏置为零。也可在 duo-front-disconnected 的空目录参数后使用。"
        help += "\nPXIeHost desk-acquire-disconnected duo-next <A-ID> <B-ID> 2|3|4    仅同一绑定内、双卡独立 20 秒完整归档后手动再采一轮。外线保持断开，四路 1 Vpp、20 MHz、直流高阻居中。每轮单独归档，提前停止即结束。"
        help += "\nPXIeHost desk-acquire-disconnected duo|duo-front <A-ID> <B-ID> [4s|10s|16s|20s|20s-pxi0|150s-pxi0|900s-pxi0|30s|40s|45s|60s|120s|150s|180s|300s|900s]    双卡断线连续流验证，duo-front 使用各卡已验证前端，支持相同的 A/B 偏置、耦合和端接参数，保存 AB.pxduo 和两个 .pxstream"
        help += "\nPXIeHost desk-acquire-disconnected joint-series <A-ID> <B-ID> 1|2|3|4 0|1 rising|falling mV    断线时双卡续采，每次仅一组四段"
        help += "\nPXIeHost desk-acquire-disconnected joint-burst <A-ID> <B-ID> [0|1 rising|falling mV [4r|8r|16r]]    仅断线，两卡内部阶跃共触发，默认各四段"
        help += "\nPXIeHost desk-acquire-disconnected joint|edge-a|edge-b|full-a|full-b <0xA> <0xB> [sessionUUID] [0|1 rising|falling mV]  断线双段自检。后续轮次使用 full-a-2、full-b-2 等，至第 4 轮。仅 full-b 需要本轮 A 的会话 UUID。短记录、全速和共享参考均可选输入、方向和门限，限量程的 ±4% 且不超过 ±40 mV，步长 5 mV"
        help += "\nPXIeHost record-windows <文件>         逐卡列出已存分段的时间范围、参考点和段间空白"
        help += "\nPXIeHost record-origin <文件>          校验全速档案并识别测试设备标识，文件本身无法认证实卡来源"
        help += "\nPXIeHost trigger-list <文件>           从一份完整全速档案输出分段参考计数 CSV，不打开硬件"
        help += "\nPXIeHost desk-record-threshold A|B 0|1 rising|falling mV auto|h1|h5|h10 [中心0 中心1 [ac0|ac1|ac01] [50r0|50r1|50r01]]  按校准表预览全速记录的门限，步长为量程的 1/2000。实际触发码可能相同。只读，不武装"
        help += "\nPXIeHost desk-record-threshold-adc    参数同 desk-record-threshold。查表估算触发、回程在 ADC 轴上的位置和显示余量，不武装"
        help += "\nPXIeHost desk-threshold-adc    参数同 desk-threshold。查表估算单卡流的触发、回程在 ADC 轴上的位置和显示余量，不武装"
        help += "\nPXIeHost desk-record-threshold-steps    参数同 desk-record-threshold。查看同码设置和较低、较高的相邻可用触发电平，不武装"
        help += "\nPXIeHost desk-threshold-steps    参数同 desk-threshold。查看单卡流的同码设置及相邻电平，不武装"
        help += "\nPXIeHost desk-threshold A|B 0|1 rising|falling mV [auto|h1|h5|h10]  按当前前端校准表预览单卡流触发门限，不武装"
        help += "\nPXIeHost desk-stream-map <*.pxstream|AB.pxduo> A|B [--fixture]   按真实页长汇总各路的原始码范围和上下限计数，定位全程极值及跨界页，仅回放"
        help += "\nPXIeHost desk-record-arrays FILE OUT.pxsegments [--fixture]   导出全速记录的所有分段、触发列表和每卡一份双输入 NPY"
        help += "\nPXIeHost desk-stream-arrays <*.pxstream|AB.pxduo> OUT.pxadc [--fixture]   导出整段双输入原始码和元数据，每卡一个 NPY 文件，仅回放"
        help += "\nPXIeHost desk-interleave-use 参考文件 待测文件 0|1 参考频率Hz [新目录.pxphase | 段号 页码 [--mv]] [--third|--fifth]    用同一绑定、相同前端的参考记录校正该输入的任意波形。"
        help += "\nPXIeHost desk-interleave 录制文件 0|1 参考频率Hz [整周期偏移 [新目录.pxphase | 段号 页码 [--mv|--open-mv|--tip10-mv]]] [--third|--fifth]   全速交织校正及同源双卡相位补偿。双卡输入选 0，仅回放。--third 额外使用 50 至 166 MHz 强参考的三次谐波。--fifth 同时复核 50 至 100 MHz 强参考的三次、五次谐波。"
        help += "\nPXIeHost desk-stream-pairs <*.pxstream|AB.pxduo> A|B <页码> codes|nominal|mv|nominal-mv [--fixture]   逐码导出所选卡一页的两路 CSV，标称时轴和估算毫伏须显式选择，仅回放"
        help += "\nPXIeHost desk-analog-paths           列出当前绑定可选的模拟参考触发和实验性 START 路径，只读，不武装"
        help += "\nPXIeHost trig-bnc 校准表.json A|B 50|1000000 dc|ac rising|falling 电平mV [auto|迟滞mV]    离线预览 TRIG 的两只比较器和前端参数，不连接设备"
        help += "\nPXIeHost desk-trig-bnc A|B 50|1000000 dc|ac rising|falling 电平mV [auto|迟滞mV]    从同卡缓存计算 TRIG 预览，不切换端接，不武装"
        help += "\nPXIeHost desk-front-detail A|B       按 FIFO 列核对两卡准备后已有的七帧前端缓存，不武装"
        help += "\nPXIeHost front-detail 记录文件      提取采集前的七帧检查。连续流需同目录的前端 JSON，双卡从清单打开"
        help += "\nPXIeHost front-detail 校准表.json 前端.json    离线复核同卡七帧响应、偏置与门限 DAC"
        help += "\nPXIeHost desk-live <A-ID> <B-ID> A|B|AB 4|20|80|125|200|250|263|270|278|400|500|526|556|588|625|667 <每卡 MiB> <毫秒或 0> [新目录.pxlive]    v293 起，556 和 625 档需 v296。AB 需 v298，经 PXI_Trig0 共同启动，每卡 4、20、80、200 MB/s。v300 起单卡和 AB 增加 250、278，单卡另增 526、588 档。v303 起单卡和 AB 支持 263、270 档。双输入 1 Vpp 高阻 DC 20 MHz。0 表示采到 Ctrl+C。每卡 16–1024 MiB，按 2 倍递增。默认只用内存。"
        help += "\nPXIeHost desk-link                    查询双卡驱动绑定和宿主访问权限，无 PCI 访问"
        help += "\nPXIeHost desk-clock <A-ID> <B-ID> <1 open|2 same-initial|3 same-shifted|4 same-verify|5…7 measure> [上轮 UUID]   专用机箱，共用参考。四轮 A1 机内阶跃，双卡同档 1 MΩ、DC、1 Vpp、300 或 20 MHz。第 1 轮全断开，第 2–4 轮固定双 10× 同点 100 MHz，A0、B1。校验通过后允许三轮测量。measure 可替换为 same-return 同点复测、第 5 或 6 轮 split-a0-b1-10x 两点分接、紧接分接的 swap-a0-b1-10x 探尖对调。"
        help += "\nPXIeHost desk-clock <A-ID> <B-ID> <1 pfi1-open|2 pfi1-initial|3 pfi1-shifted|4 pfi1-verify|5…7 pfi1-return 或 measure> [上轮 UUID]   v304 双探头，四路 1 Vpp、1 MΩ、直流、300 MHz。第 1 组外线全断。通过且输出关闭后，双 10× 探头 A0、B1 经转接头共测 A 卡 PFI 1，先接屏蔽地，再接信号。B 卡 PFI 1、A1、B0 保持断开。仅 pfi1-* 时 A 卡短时输出。measure 后本次绑定不再输出。"
        help += "\nPXIeHost desk-interleave AB.pxjoint 0 1000 0 [新目录.pxphase]    回放已通过第 4 组复测的 PFI 1 参考链。保留前几组原始记录，不加谐波选项。"
        help += "\nPXIeHost desk-p6139b-pair <A-ID> <B-ID> <1 open|2 same-a0-b1-10x|3 split-a0-b1-10x|4 swap-a0-b1-10x> [上轮 UUID]    v292，专用机箱 PXI_Trig0。仅 A0/B1 接收。A1 空载机内阶跃，1 MΩ、1 Vpp、DC、20 MHz。第 2–4 轮须提供上轮 UUID。"
        help += "\nPXIeHost desk-p6139b-buffer <A-ID> <B-ID> <1 open|2…4 only-a0-10x>    v292 接收专用。第 1 轮全断线，随后仅 A CH0 接 P6139B 10×。四路均须 1 MΩ、1 Vpp、直流、300 MHz、零偏置。PFI、其余接口始终断开。每轮 A、B 各存两段。"
        help += "\nPXIeHost desk-check [--cache]          核对内置 ScopeDesk 状态，--cache 复核本次模拟采集缓存"
        help += "\nPXIeHost panel                        启动原 NI SD200 诊断面板"
        #endif
        return help
    }

    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        #if PXIE_NATIVE_DESK
        if args.isEmpty || args == ["desk"] || args.first?.hasPrefix("-psn_") == true {
            ScopeDeskApp.main()
            return
        }
        if args == ["panel"] {
            ScopeApp.main()
            return
        }
        #else
        if args.isEmpty || args.first?.hasPrefix("-psn_") == true {
            ScopeApp.main()
            return
        }
        #endif
        do {
            exit(try run(args))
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
                throw ScopeError("需要一份含有完整分段计数的全速档案")
            }
            try emit(saved)
        case ("record-origin",2):
            guard let report=SD200RecordOrigin(try SD200Recording.open(urls[0])) else {
                throw ScopeError("需要包含分段事件的全速记录")
            }
            try emit(report)
        case ("trigger-list",2):
            guard let list=SD200TriggerList(try SD200Recording.open(urls[0])) else {
                throw ScopeError("需要带有完整分段时间戳的全速记录")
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
                throw ScopeError("需要当前端口 2 和 3 的双卡注册表 ID")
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
                throw ScopeError("须指定当前双卡的 ID 及下一段编号")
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
            guard plan.ids==["A":args[3],"B":args[4]] else {throw ScopeError("需指定当前机箱的双卡 ID")}
            guard String(plan.round)==(args.count>=7 ? args[6]:"1") else {throw ScopeError("请指定本次录制轮次 \(plan.round)")}
            guard let position=TomicPosition(arguments:Array(args.dropFirst(waitKey != nil ? args.count:stepKey==nil ? 8:9))),
                  position == .zero || plan.finiteSource==PXIeRingAfterFront,
                  plan.priorArgument==(args.count>=8 ? args[7]:nil) else {
                throw ScopeError("前序采集不匹配。\(plan.priorDescription)。本轮命令末尾应为 \(plan.round) \(plan.priorArgument ?? "")")
            }
            let file=try interruptibleStream {try plan.capture(directory:dir,stop:$0,position:position)}
            try emit(file.report)
        case ("read-pair-disconnected",4):
            guard let directory=urls.last else { throw ScopeError(usage) }
            let plan=try DirectRequest.selected(Chassis.scan(),mode:.finite,pass:.first,cached:false,shared:true,readPair:true)
            guard plan.ids==["A":args[1],"B":args[2]] else {throw ScopeError("需指定双卡 ID")}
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
                throw ScopeError("需要当前端口 2 和 3 的双卡注册表 ID")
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
            guard let ranges=result else {throw ScopeError("请选择完整的单卡或双卡多段机内阶跃记录")}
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
            else {throw ScopeError("需要含接收卡固定前端回执的双卡记录")}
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
                throw ScopeError("段内起始点应为非负整数")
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
                guard (1...records.count).contains(number) else { throw ScopeError("记录编号超出范围") }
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
