import Foundation
import Darwin

/// Static InCh geometry, not proof that a DMA stream is connected to an ADC.
/// Field layout from NI/Ettus nib310rio.c (inch_init) and the NI CHInCh DDK.
struct Transport: Encodable, Equatable {
    let dmaChannels: Int
    let addressBits: Int
    let channelStride: Int
    let registerOffset: Int
    let maxLinkBytes: Int
    let ioMaxPayloadBytes: Int
    let configuredPayloadBytes: Int
    let configuredReadRequestBytes: Int
    let descriptorsPerLink: Int

    init?(_ card: Endpoint) {
        guard card.chipOK, card.probe["ProbeVersion", default: 0] >= 3,
              let core = card.probe["CoreDescriptor"],
              let port = card.probe["IOPortDescriptor"],
              let base = card.probe["DMABase"], let control = card.probe["DeviceControl"],
              [core, port, base].allSatisfy({ 0 < $0 && $0 < 0xffffffff }) else { return nil }
        dmaChannels = 1 << ((core >> 20) & 15)
        channelStride = 1 << ((core >> 16) & 15)
        maxLinkBytes = 1 << ((core >> 12) & 15)
        addressBits = core & 0x20 == 0 ? 32 : 64
        ioMaxPayloadBytes = 1 << ((port >> 16) & 15)
        configuredPayloadBytes = 128 << ((control >> 5) & 7)
        configuredReadRequestBytes = 128 << ((control >> 12) & 7)
        registerOffset = base
        descriptorsPerLink = Int(pxieLinkLayout(UInt32(maxLinkBytes), 1).descriptorsPerLink)
        guard dmaChannels <= 64, channelStride >= 256, base % channelStride == 0,
              base + channelStride * dmaChannels <= card.barBytes,
              (32...512).contains(maxLinkBytes), (128...4096).contains(ioMaxPayloadBytes),
              configuredPayloadBytes <= ioMaxPayloadBytes, configuredReadRequestBytes <= 4096 else { return nil }
    }
}

/// Size model for one page-aligned host allocation per board. This is a
/// fragmentation scenario, not an IOMMU mapping or a chosen FPGA stream.
struct HostBufferEstimate: Encodable {
    let pageBytes: Int
    let segmentsIfOnePerPage: Int
    let linksIfOnePerPage: Int
    let linkStorageBytes: Int

    init?(_ transport: Transport?, bytes: Int, pageBytes: Int = Int(getpagesize())) {
        guard let transport, bytes > 0, pageBytes > 0 else { return nil }
        self.pageBytes = pageBytes
        segmentsIfOnePerPage = (bytes - 1) / pageBytes + 1
        guard let segments = UInt32(exactly: segmentsIfOnePerPage) else { return nil }
        let list = pxieLinkLayout(UInt32(transport.maxLinkBytes), segments)
        guard list.linkCount > 0 else { return nil }
        linksIfOnePerPage = Int(list.linkCount)
        linkStorageBytes = Int(list.allocationBytes)
    }
}

/// Upper bound at a single digitizer's PCIe endpoint, before TLP overhead
/// and any shared upstream link. No assumption about sustained throughput.
struct CardBudget: Encodable {
    let port: Int
    let registryID: UInt64
    let enabledChannels: [Int]
    let onboardBytes: Int
    let waveformBytes: Int
    let continuousBytesPerSecond: Double
    let endpointLimitBytesPerSecond: Double
    let minimumTransferS: Double
    let continuousAtOrAboveEndpointLimit: Bool
    let hostBufferEstimate: HostBufferEstimate?
    let declaredOnboardBytes: Int?
    let withinDeclaredCapacity: Bool?
    let adcClockFlag: Bool?

    init?(_ card: Endpoint, board: String, plan: AcquisitionPlan) {
        guard let port = card.port, let required = plan.onboardBytesByCard[board],
              card.lanes > 0, card.generation == 1, card.channels == 2 else { return nil }
        self.port = port
        registryID = card.registryID
        enabledChannels = (0..<card.channels).filter { plan.settings.enabled.contains(board + String($0)) }
        onboardBytes = required
        let inventory = BoardInventory(card)
        declaredOnboardBytes = inventory?.declaredBytes
        withinDeclaredCapacity = inventory.map { required <= $0.declaredBytes }
        adcClockFlag = BoardStartup(card).map { $0.adcStatus & 0x10000 != 0 } ?? inventory?.adcClockFlag
        waveformBytes = enabledChannels.count * plan.settings.samples * plan.settings.records * 2
        hostBufferEstimate = HostBufferEstimate(Transport(card), bytes:
            plan.streaming?.rawRingBytesByCard[board] ?? plan.dma.hostPayloadBytesByCard[board] ?? 0)
        continuousBytesPerSecond = Double(plan.streaming == nil ? enabledChannels.count * 2 : StreamPlan.rawGroupBytesPerBoard) * plan.candidateRateHz
        endpointLimitBytesPerSecond = Double(card.lanes) * 250_000_000
        minimumTransferS = Double(plan.streaming == nil ? waveformBytes : plan.settings.samples*StreamPlan.rawGroupBytesPerBoard) / endpointLimitBytesPerSecond
        continuousAtOrAboveEndpointLimit = continuousBytesPerSecond >= endpointLimitBytesPerSecond
    }
}

struct Preflight: Encodable {
    let chassis: Chassis
    let plan: AcquisitionPlan
    let boards: [String: CardBudget]
    let blockers: [String]

    init(_ chassis: Chassis, _ plan: AcquisitionPlan) {
        self.chassis = chassis
        self.plan = plan
        var boards = [String: CardBudget]()
        var blockers = chassis.errors
        if blockers.isEmpty {
            for (name, card) in zip(["A", "B"], chassis.cards) {
                boards[name] = CardBudget(card, board: name, plan: plan)
                guard plan.onboardBytesByCard[name] != nil else { continue }
                if let message = card.diagnostic { blockers.append("\(name) · \(message)") }
                else if !card.fpgaSignatureOK { blockers.append("\(name) · FPGA \(card.fpgaDescription)") }
                if let info = chassis.inventoryByCard[name] {
                    if let state = chassis.startupByCard[name] {
                        if !state.adcAligned { blockers.append("\(name) · ADC 尚未对齐") }
                    } else if card.probe["StartStage"] != nil {
                        blockers.append("\(name) · 启动或对齐未通过")
                    } else if info.adcClockFlag {
                        blockers.append("\(name) · 初始化前的 ADC 时钟状态位 16 置位")
                    }
                    if info.versionRangesOverlap == false { blockers.append("\(name) · 硬件或固件版本区间不兼容") }
                    if boards[name]?.withinDeclaredCapacity == false { blockers.append("\(name) · 超过板卡声明的存储容量") }
                } else { blockers.append("\(name) · 缺少有效的板卡能力表") }
            }
        }
        blockers.append("BNC 定标、时基、硬件触发及板载长记录尚未完成验证")
        if let stream=plan.streaming {
            if !stream.rawRateFits { blockers.append("当前四位置原始数据率超过保留 20% 余量的链路预算") }
            if !stream.rawRingFits { blockers.append("原始环形缓冲区超过 256 MiB") }
            blockers.append("循环读出和双卡共享链路持续带宽尚未实测")
        } else {
            blockers.append("已实测两段有限 DMA，任意记录长度与触发参数尚未验证")
        }
        if plan.requiresBoardSync { blockers.append("尚未建立跨卡时钟和触发同步") }
        self.boards = boards
        self.blockers = blockers
    }
}
