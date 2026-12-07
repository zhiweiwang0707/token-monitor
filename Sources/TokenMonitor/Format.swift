import Foundation

/// 把数据排成菜单里的文字。不碰界面，方便测试和 --dump。
enum Format {
    static func percent(_ w: QuotaWindow?) -> String {
        guard let w else { return "—" }
        return "\(Int((w.remaining * 100).rounded(.down)))%"
    }

    /// 剩余 <20% 算快用完。菜单栏背景随壁纸变色，彩色字会撞色看不清（12-07 实测红字在粉色背景上几乎看不见），
    /// 所以只用加粗提示，颜色交给系统自动选黑 / 白。
    enum Level { case normal, low }
    static func level(_ w: QuotaWindow?) -> Level {
        guard let w else { return .normal }
        return w.remaining < 0.2 ? .low : .normal
    }

    static func reset(_ d: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let d else { return "未使用" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = calendar.timeZone
        if calendar.isDate(d, inSameDayAs: now) {
            f.dateFormat = "HH:mm"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(d, inSameDayAs: tomorrow) {
            f.dateFormat = "明天 HH:mm"
        } else {
            f.dateFormat = "M月d日 EEE HH:mm"
        }
        return f.string(from: d) + " 重置"
    }

    static func ago(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(d))
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        if s < 86_400 { return "\(Int(s / 3600)) 小时前" }
        return "\(Int(s / 86_400)) 天前"
    }

    /// 嵌在中文句子里用：「刚刚」不加空格，「10 分钟前」前面留一个空格。
    static func agoInline(_ d: Date, now: Date = Date()) -> String {
        let a = ago(d, now: now)
        return a == "刚刚" ? a : " \(a)"
    }

    static func duration(since d: Date, now: Date = Date()) -> String {
        let m = Int(max(0, now.timeIntervalSince(d)) / 60)
        if m < 1 { return "不到 1 分钟" }
        if m < 60 { return "\(m) 分钟" }
        let h = m / 60
        if h < 24 { return m % 60 == 0 ? "\(h) 小时" : "\(h) 小时 \(m % 60) 分" }
        return "\(h / 24) 天 \(h % 24) 小时"
    }

    /// 菜单栏标题：C 62% · X 80% · G 69%
    static func title(claude: ProviderState, codex: ProviderState, gemini: ProviderState) -> [(text: String, level: Level)] {
        [("C ", claude), ("X ", codex), ("G ", gemini)].enumerated().map { i, pair in
            let w = pair.1.quota?.fiveHour
            return ((i == 0 ? "" : " · ") + pair.0 + percent(w), level(w))
        }
    }

    /// 一行窗口：「5 小时  剩 62%  17:40 重置」
    static func windowLine(_ w: QuotaWindow, now: Date = Date()) -> String {
        "\(w.label)\t剩 \(percent(w))\t\(w.wasReset ? "已重置" : reset(w.resetsAt, now: now))"
    }

    /// 一家的状态说明（数据旧、出错），没问题返回 nil。
    /// Codex 是本地日志，数据时间就是最近一次 Codex 运行，总要标出来。
    static func note(name: String, state: ProviderState, now: Date = Date()) -> String? {
        if let e = state.error {
            if let q = state.quota { return "\(e)（显示的是\(agoInline(q.asOf, now: now))的数据）" }
            return e
        }
        if name == "Codex", let q = state.quota { return "数据来自\(agoInline(q.asOf, now: now))的 Codex 运行" }
        return nil
    }

    static func runningLine(_ r: RunningItem, now: Date = Date()) -> String {
        var t = r.title
        if t.count > 24 { t = String(t.prefix(23)) + "…" }
        let proj = r.project.map { " · \($0)" } ?? ""
        return "\(r.who)\t\(t)\(proj) · \(duration(since: r.since, now: now))"
    }

    /// 纯文字版菜单（--dump 用）。
    static func dump(claude: ProviderState, codex: ProviderState, gemini: ProviderState, running: [RunningItem], now: Date = Date()) -> String {
        var out = title(claude: claude, codex: codex, gemini: gemini).map(\.text).joined() + "\n"
        for (name, s) in [("Claude", claude), ("Codex", codex), ("Gemini", gemini)] {
            out += "\n\(name)" + (note(name: name, state: s, now: now).map { "  （\($0)）" } ?? "") + "\n"
            guard let q = s.quota else { continue }
            for w in [q.fiveHour, q.weekly].compactMap({ $0 }) + q.extras {
                out += "  " + windowLine(w, now: now).replacingOccurrences(of: "\t", with: "  ") + "\n"
            }
        }
        out += "\n正在跑 (\(running.count))\n"
        if running.isEmpty { out += "  没有正在跑的\n" }
        for r in running { out += "  " + runningLine(r, now: now).replacingOccurrences(of: "\t", with: "  ") + "\n" }
        return out
    }
}
