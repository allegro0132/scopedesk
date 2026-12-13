import Foundation

/// For a voltmeter each sample contributes once. A timing gate measures the
/// intervals between samples and shares one boundary sample with its neighbour.
struct MeterGate: Equatable, Codable, Sendable {
    var samples: Int?
    var seconds: Double?

    func plan(_ indices: Range<Int>, intervalS: Double?, counter: Bool) throws -> MeterPlan {
        guard (1...Waveform.maxSamples).contains(indices.count), indices.lowerBound >= 0,
              samples == nil || seconds == nil else { throw ScopeError("积分或闸门长度只能指定一种单位") }
        if let dt = intervalS {
            guard dt > 0, (1 / dt).isFinite, (dt * Double(indices.count)).isFinite else {
                throw ScopeError("无效采样间隔")
            }
        }
        let extra = counter ? 1 : 0
        let available = indices.count - extra
        var width = samples ?? max(1, available)
        if let seconds {
            guard let intervalS, seconds.isFinite, seconds > 0 else {
                throw ScopeError("按秒设置窗口需要已知时基和正数时长")
            }
            let rounded = (seconds / intervalS).rounded()
            guard let n = Int(exactly: rounded), n > 0 else { throw ScopeError("窗口时长不足一个采样间隔或超出范围") }
            width = n
        }
        guard (1...(Waveform.maxSamples - extra)).contains(width) else {
            throw ScopeError("窗口长度须为正数，含边界样点时不能超过 200 万点")
        }
        let duration = intervalS.map { Double(width) * $0 }
        guard duration?.isFinite != false else { throw ScopeError("窗口时长超出范围") }
        return MeterPlan(first: indices.lowerBound, width: width, durationS: duration, sharedBoundary: counter,
                         total: available / width, remainder: available % width)
    }
}

struct MeterPlan: Encodable, Sendable {
    let first, width: Int
    let durationS: Double?
    let sharedBoundary: Bool
    let total, remainder: Int

    func range(_ index: Int) -> Range<Int> {
        let start = first + index * width
        return start..<(start + width + (sharedBoundary ? 1 : 0))
    }

    var warnings: [String] {
        if total == 0 { return ["选区不足一个完整窗口，请缩短窗口或扩大测量范围"] }
        if remainder > 0 { return ["末尾 \(remainder) 个\(sharedBoundary ? "采样间隔" : "样点")不足一窗，未参与统计"] }
        return []
    }
}

enum MeterStatus: String, Codable, Sendable {
    case ok, overload, below, above, zeroAC, negativeDrop, noSignal, insufficient, noReference, outOfRange
}

protocol MeterReading: Encodable, Sendable {
    var index: Int { get }
    var first: Int { get }
    var count: Int { get }
    var value: Double? { get }
    var status: MeterStatus { get }
}

struct MeterBin: Encodable, Sendable {
    let index, count, alerts: Int
    let values: SignalStatistic?
}

/// Update in scaled coordinates so statistics on very large and very small
/// physical values do not overflow or lose variance when converting units.
struct MeterMoments {
    private var scale = 0.0, mean = 0.0, squares = 0.0
    private var low = Double.infinity, high = -Double.infinity
    private(set) var count = 0

    mutating func add(_ value: Double) {
        if abs(value) > scale {
            let ratio = scale / abs(value)
            mean *= ratio
            squares *= ratio * ratio
            scale = abs(value)
        }
        count += 1
        let v = scale == 0 ? 0 : value / scale
        let delta = v - mean
        mean += delta / Double(count)
        squares += delta * (v - mean)
        low = min(low, value); high = max(high, value)
    }

    var result: SignalStatistic? {
        guard count > 0 else { return nil }
        let sigma = sqrt(max(0, min(1, squares / Double(count)))) * scale
        return SignalStatistic(count: count, minimum: low, maximum: high,
                               mean: min(1, max(-1, mean)) * scale, sigma: sigma)
    }
}

/// A single bounded pass computes every gate. Pages, the latest reading and
/// optional min/max trend bins are independent of the CSV streaming consumer.
struct MeterSeries<Row: MeterReading>: Encodable, Sendable {
    let plan: MeterPlan
    let statistics: SignalStatistic?
    let unavailable, alerts: Int
    let firstAlert: Int?
    let latest: Row?
    let readings: [Row]
    let trend: [MeterBin]
    let offset: Int
    let next: Int?

    init(_ plan: MeterPlan, offset: Int, limit: Int, bins: Int, consumer: ((Row) -> Void)? = nil,
         read: (Int, Range<Int>) throws -> Row) throws {
        guard (0...Waveform.maxSamples).contains(offset), (0...1024).contains(limit),
              (0...2048).contains(bins) else { throw ScopeError("仪表分页或分箱参数无效") }
        var totals = MeterMoments(), bucket = MeterMoments()
        var page = [Row](), last: Row?, history = [MeterBin]()
        let slots = min(bins, plan.total)
        var start = 0, issues = 0, warnings = 0, missing = 0, first: Int?
        for i in 0..<plan.total {
            let item = try read(i, plan.range(i))
            if i >= offset && page.count < limit { page.append(item) }
            if let v = item.value {
                guard v.isFinite else { throw ScopeError("仪表读数超出数值范围") }
                totals.add(v)
                if slots > 0 { bucket.add(v) }
            } else { missing += 1 }
            if item.status != .ok {
                if first == nil { first = i }
                issues += 1
                warnings += 1
            }
            if slots > 0, i + 1 == ((history.count + 1) * plan.total + slots - 1) / slots {
                history.append(MeterBin(index: start, count: i + 1 - start, alerts: warnings, values: bucket.result))
                start = i + 1
                bucket = MeterMoments()
                warnings = 0
            }
            last = item
            consumer?(item)
        }
        self.plan = plan; self.offset = offset
        latest = last; statistics = totals.result; unavailable = missing; alerts = issues; firstAlert = first
        readings = page; trend = history
        next = limit > 0 && offset + page.count < plan.total ? offset + page.count : nil
    }
}
