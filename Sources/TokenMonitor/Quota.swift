import Foundation

/// 一个额度窗口：剩余比例（0...1）和重置时间（nil = 未使用 / 未知）。
struct QuotaWindow: Equatable {
    var label: String
    var remaining: Double
    var resetsAt: Date?
    /// 窗口已经过了重置时间（用过、已重置），区别于从没用过。
    var wasReset = false
}

/// 一家的额度快照。
struct ProviderQuota: Equatable {
    var fiveHour: QuotaWindow?
    var weekly: QuotaWindow?
    /// 额外的窗口，例如 Claude 的 Fable 周额度。
    var extras: [QuotaWindow] = []
    /// 数据本身的时间（Codex 是最近一次运行的时间；网络数据是拉取时间）。
    var asOf: Date
}

/// 一家的状态：最后一次成功的值 + 最近一次失败原因。
struct ProviderState {
    var quota: ProviderQuota?
    var error: String?
    var lastAttempt: Date?
}

/// 单币种余额项。
struct BalanceEntry: Equatable {
    var currency: String
    var amount: String
    var detail: String? = nil
}

/// 一家的余额快照。
struct ProviderBalance: Equatable {
    var entries: [BalanceEntry]
    var isAvailable: Bool = true
    var asOf: Date
}

/// 一家的余额状态：最后一次成功的值 + 最近一次失败原因。
struct BalanceState {
    var balance: ProviderBalance?
    var error: String?
    var lastAttempt: Date?
}

enum QuotaError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self { case .message(let m): return m }
    }
}

/// 解析 ISO 8601 时间（带或不带小数秒）。1970 年及以前视为「未使用」。
func parseISODate(_ s: String?) -> Date? {
    guard let s, !s.isEmpty else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var d = f.date(from: s)
    if d == nil {
        f.formatOptions = [.withInternetDateTime]
        d = f.date(from: s)
    }
    if d == nil, let dot = s.firstIndex(of: "."), let tz = s[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
        // 微秒（6 位小数）有的系统版本解析不了，截到 3 位再试
        let frac = s[s.index(after: dot)..<tz].prefix(3)
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        d = f.date(from: String(s[..<dot]) + "." + frac + String(s[tz...]))
    }
    guard let d, d.timeIntervalSince1970 > 86_400 else { return nil }
    return d
}

func clampFraction(_ x: Double) -> Double { min(1, max(0, x)) }
