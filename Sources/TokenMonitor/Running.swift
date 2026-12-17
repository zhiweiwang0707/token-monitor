import Darwin
import Foundation

/// 正在跑的项目：忙着的 Claude 窗口（~/.claude/sessions/<pid>.json）
/// + Antigravity / Codex 原生会话 + 协作脚本登记的任务。
struct RunningItem: Equatable {
    var who: String       // Claude / Codex / Gemini / DeepSeek
    var title: String
    var project: String?
    var since: Date
    var model: String? = nil   // 原始模型名，如 claude-opus-5-5、gpt-6.2-sol
    var identity: String? = nil  // 同一会话同时出现在原生数据源和协作登记时使用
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

    /// 对话记录 ~/.claude/projects/<cwd 编码>/<sessionId>.jsonl 末尾最近一条回复用的模型。
    /// 只读末尾 1MB；切换模型后要等下一条回复写进记录才会变。
    static func claudeModel(projectsDir: URL, cwd: String?, sessionId: String) -> String? {
        let fm = FileManager.default
        let file = sessionId + ".jsonl"
        var url: URL?
        if let cwd {
            // Claude Code 把路径里字母数字以外的字符都换成 "-" 作为目录名
            let enc = String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
            let u = projectsDir.appendingPathComponent(enc).appendingPathComponent(file)
            if fm.fileExists(atPath: u.path) { url = u }
        }
        if url == nil, let dirs = try? fm.contentsOfDirectory(atPath: projectsDir.path) {
            url = dirs.lazy.map { projectsDir.appendingPathComponent($0).appendingPathComponent(file) }
                .first { fm.fileExists(atPath: $0.path) }
        }
        guard let url, let text = readTail(url, maxBytes: 1 << 20) else { return nil }
        for line in text.split(separator: "\n").reversed() where line.contains("\"assistant\"") && line.contains("\"model\"") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  (o["type"] as? String) == "assistant",
                  let m = (o["message"] as? [String: Any])?["model"] as? String,
                  !m.isEmpty, !m.hasPrefix("<") else { continue }   // 跳过 <synthetic> 这类非真实回复
            return m
        }
        return nil
    }

    static func claudeWindows(dir: URL, projectsDir: URL? = nil, start: (Int32) -> Date? = processStart) -> [RunningItem] {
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
            let model = (o["sessionId"] as? String).flatMap { id in
                projectsDir.flatMap { claudeModel(projectsDir: $0, cwd: o["cwd"] as? String, sessionId: id) }
            }
            items.append(RunningItem(who: "Claude", title: name, project: nil, since: since, model: model))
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
            case "claude": who = "Claude"
            case "codex": who = "Codex"
            case "gemini": who = "Gemini"
            case "deepseek": who = "DeepSeek"
            default: who = tool
            }
            let title = (o["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (o["task_name"] as? String) ?? "\(who) 任务"
            let model = (o["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let identity = (o["stream_file"] as? String).flatMap { collabIdentity(tool: tool.lowercased(), path: $0) }
            items.append(RunningItem(who: who, title: title, project: o["project"] as? String,
                                     since: since, model: model, identity: identity))
        }
        return items
    }

    private static func collabIdentity(tool: String, path: String) -> String? {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let prefix: String
        let namespace: String
        switch tool {
        case "codex": (prefix, namespace) = ("codex-ev.", "codex")
        case "gemini": (prefix, namespace) = ("gemini-stream.", "antigravity")
        default: return nil
        }

        let fm = FileManager.default
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath()
        guard file.lastPathComponent.hasPrefix(prefix),
              [fm.temporaryDirectory.resolvingSymlinksInPath().path, "/private/tmp"].contains(parent.path),
              (try? fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096) else { return nil }

        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard line.hasPrefix("{"), line.contains(tool == "gemini" ? #""conversation_id""# : #""thread_id""#),
                  let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let raw: String?
            if tool == "gemini", event["event"] as? String == "init" { raw = event["conversation_id"] as? String }
            else if tool == "codex", event["type"] as? String == "thread.started" { raw = event["thread_id"] as? String }
            else { continue }
            if let id = raw.flatMap({ UUID(uuidString: $0) }) {
                return namespace + ":" + id.uuidString.lowercased()
            }
        }
        return nil
    }

    static func merged(_ items: [RunningItem]) -> [RunningItem] {
        var seen = Set<String>()
        return items.filter { item in
            item.identity.map { seen.insert($0).inserted } ?? true
        }.sorted { $0.since > $1.since }
    }

    static func all() -> [RunningItem] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let registered = collabTasks(dir: home.appendingPathComponent(".collab/.active"))
        let claude = claudeWindows(dir: home.appendingPathComponent(".claude/sessions"),
                                   projectsDir: home.appendingPathComponent(".claude/projects"))
        let antigravity = NativeRunning.antigravity(geminiHome: home.appendingPathComponent(".gemini"))
        let codex = NativeRunning.codex(home: Codex.home)
        return merged(registered + claude + antigravity + codex)
    }
}
