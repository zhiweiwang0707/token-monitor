import Darwin
import Foundation

/// 正在跑的项目：忙着的 Claude 窗口（~/.claude/sessions/<pid>.json）
/// + 派给 Codex / Gemini / DeepSeek 的任务（~/.collab/.active/*.json）。
struct RunningItem: Equatable {
    var who: String       // Claude / Codex / Gemini / DeepSeek
    var title: String
    var project: String?
    var since: Date
}

enum Running {
    /// 进程启动时间；进程不存在返回 nil。
    static func processStart(_ pid: Int32) -> Date? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let tv = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6)
    }

    /// 进程活着，且是登记的那个进程：启动时间不晚于登记时间 + 2 分钟（防止旧登记的 pid 被别的程序复用）。
    static func isSameProcessAlive(pid: Int32, registeredAt: Date, start: (Int32) -> Date? = processStart) -> Bool {
        guard let s = start(pid) else { return false }
        return s <= registeredAt.addingTimeInterval(120)
    }

    static func claudeWindows(dir: URL, start: (Int32) -> Date? = processStart) -> [RunningItem] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var items: [RunningItem] = []
        for n in names where n.hasSuffix(".json") {
            guard let data = FileManager.default.contents(atPath: dir.appendingPathComponent(n).path),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (o["status"] as? String) == "busy",
                  let pid = (o["pid"] as? NSNumber)?.int32Value,
                  let startedMs = o["startedAt"] as? Double else { continue }
            guard isSameProcessAlive(pid: pid, registeredAt: Date(timeIntervalSince1970: startedMs / 1000), start: start) else { continue }
            let since = (o["statusUpdatedAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
                ?? Date(timeIntervalSince1970: startedMs / 1000)
            let cwd = (o["cwd"] as? String).map { ($0 as NSString).lastPathComponent }
            let name = (o["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? cwd ?? "Claude 窗口"
            items.append(RunningItem(who: "Claude", title: name, project: nil, since: since))
        }
        return items
    }

    static func collabTasks(dir: URL, start: (Int32) -> Date? = processStart) -> [RunningItem] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var items: [RunningItem] = []
        for n in names where n.hasSuffix(".json") {
            guard let data = FileManager.default.contents(atPath: dir.appendingPathComponent(n).path),
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tool = o["tool"] as? String,
                  let pid = (o["pid"] as? NSNumber)?.int32Value,
                  let started = o["started_at"] as? Double else { continue }
            let since = Date(timeIntervalSince1970: started)
            guard isSameProcessAlive(pid: pid, registeredAt: since, start: start) else { continue }
            let who: String
            switch tool.lowercased() {
            case "codex": who = "Codex"
            case "gemini": who = "Gemini"
            case "deepseek": who = "DeepSeek"
            default: who = tool
            }
            let title = (o["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (o["task_name"] as? String) ?? "\(who) 任务"
            items.append(RunningItem(who: who, title: title, project: o["project"] as? String, since: since))
        }
        return items
    }

    static func all() -> [RunningItem] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let items = claudeWindows(dir: home.appendingPathComponent(".claude/sessions"))
            + collabTasks(dir: home.appendingPathComponent(".collab/.active"))
        return items.sorted { $0.since > $1.since }
    }
}
