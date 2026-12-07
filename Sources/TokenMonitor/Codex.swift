import Foundation

/// Codex：每次运行都会把 rate_limits 写进 ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl。
/// primary = 5 小时窗口，secondary = 1 周窗口。只读本地文件，不联网。
enum Codex {
    static var home: URL {
        if let h = ProcessInfo.processInfo.environment["CODEX_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    }

    /// 从一段 jsonl 文本里找最后一条 limit_id 为 codex（或没写）的 rate_limits。
    static func parseLatest(_ text: Substring, now: Date = Date()) -> ProviderQuota? {
        for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  let rl = payload["rate_limits"] as? [String: Any] else { continue }
            if let id = rl["limit_id"] as? String, id != "codex" { continue }
            let asOf = parseISODate(obj["timestamp"] as? String) ?? now
            func window(_ key: String, _ label: String) -> QuotaWindow? {
                guard let w = rl[key] as? [String: Any], let used = w["used_percent"] as? Double else { return nil }
                let reset = (w["resets_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
                // 窗口已经重置过，日志里的用量就不再算数
                if let reset, reset <= now { return QuotaWindow(label: label, remaining: 1, resetsAt: nil, wasReset: true) }
                return QuotaWindow(label: label, remaining: clampFraction(1 - used / 100), resetsAt: reset)
            }
            let q = ProviderQuota(fiveHour: window("primary", "5 小时"), weekly: window("secondary", "1 周"), asOf: asOf)
            if q.fiveHour != nil || q.weekly != nil { return q }
        }
        return nil
    }

    /// 最近 8 天的会话文件，按修改时间从新到旧逐个找，找到第一条就停。
    static func read(now: Date = Date(), sessionsDir: URL? = nil) throws -> ProviderQuota {
        let dir = sessionsDir ?? home.appendingPathComponent("sessions")
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-8 * 86_400)
        var files: [(URL, Date)] = []
        // 只看最近 9 个日期目录，避免遍历全部历史
        for dayOffset in 0..<9 {
            let day = now.addingTimeInterval(-Double(dayOffset) * 86_400)
            let c = Calendar.current.dateComponents([.year, .month, .day], from: day)
            let sub = dir.appendingPathComponent(String(format: "%04d/%02d/%02d", c.year!, c.month!, c.day!))
            guard let names = try? fm.contentsOfDirectory(atPath: sub.path) else { continue }
            for n in names where n.hasSuffix(".jsonl") {
                let u = sub.appendingPathComponent(n)
                if let m = (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date, m >= cutoff {
                    files.append((u, m))
                }
            }
        }
        files.sort { $0.1 > $1.1 }
        // 修改时间新不等于额度记录新：旧会话被续上、追加了别的内容，文件很新，
        // 里面最后一条额度却是几天前的。所以取记录时间最新的那条；
        // 一个文件里的记录不会晚于它的修改时间，剩下的文件都比已找到的旧就停。
        var best: ProviderQuota?
        for (u, mtime) in files {
            if let b = best, mtime <= b.asOf { break }
            if let text = readTail(u, maxBytes: 512 * 1024), let q = parseLatest(text, now: now),
               best.map({ q.asOf > $0.asOf }) ?? true {
                best = q
            }
        }
        if let best { return best }
        throw QuotaError.message("最近 8 天没有 Codex 运行记录")
    }
}

/// 读文件末尾最多 maxBytes 字节，丢掉第一行（可能被截断）。
func readTail(_ url: URL, maxBytes: Int) -> Substring? {
    guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? h.close() }
    guard let size = try? h.seekToEnd() else { return nil }
    let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
    try? h.seek(toOffset: start)
    guard let data = try? h.readToEnd() else { return nil }
    let s = String(decoding: data, as: UTF8.self)
    if start > 0, let nl = s.firstIndex(of: "\n") { return s[s.index(after: nl)...] }
    return s[...]
}
