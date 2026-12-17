import Foundation

/// Gemini & Antigravity Claude：Antigravity CLI 自带的 `agy usage --json`，
/// 一次调用同时取「Gemini Models」组和「Claude and GPT models」组的 5h 和 weekly。
enum Gemini {
    struct AntigravityUsage: Equatable {
        var gemini: ProviderQuota
        var claude: ProviderQuota?
    }

    static func parse(_ data: Data, now: Date = Date()) throws -> ProviderQuota {
        try parseAll(data, now: now).gemini
    }

    static func parseAll(_ data: Data, now: Date = Date()) throws -> AntigravityUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = ((root["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]] else {
            throw QuotaError.message("agy usage 返回格式不对")
        }
        guard let g = groups.first(where: { ($0["name"] as? String)?.hasPrefix("Gemini") == true }) else {
            throw QuotaError.message("agy usage 里没有 Gemini 组")
        }
        guard let geminiQuota = parseGroup(g, now: now) else {
            throw QuotaError.message("agy usage 里没有 5 小时 / 1 周额度")
        }
        let claudeGroup = groups.first(where: { ($0["name"] as? String)?.localizedCaseInsensitiveContains("Claude") == true })
        let claudeQuota = claudeGroup.flatMap { parseGroup($0, now: now) }
        return AntigravityUsage(gemini: geminiQuota, claude: claudeQuota)
    }

    private static func parseGroup(_ group: [String: Any], now: Date) -> ProviderQuota? {
        guard let buckets = group["buckets"] as? [[String: Any]] else { return nil }
        var q = ProviderQuota(asOf: now)
        for b in buckets {
            guard let frac = b["remaining_fraction"] as? Double else { continue }
            let reset = parseISODate(b["reset_time"] as? String)
            switch b["window"] as? String {
            case "5h": q.fiveHour = QuotaWindow(label: "5 小时", remaining: clampFraction(frac), resetsAt: reset)
            case "weekly": q.weekly = QuotaWindow(label: "1 周", remaining: clampFraction(frac), resetsAt: reset)
            default: continue
            }
        }
        return (q.fiveHour == nil && q.weekly == nil) ? nil : q
    }

    /// 菜单栏程序不继承终端的 PATH，按常见安装位置找 agy。
    static func agyPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func fetch(now: Date = Date()) throws -> ProviderQuota {
        try fetchAll(now: now).gemini
    }

    static func fetchAll(now: Date = Date()) throws -> AntigravityUsage {
        guard let agy = agyPath() else { throw QuotaError.message("没找到 agy 命令") }
        let r = try runProcess(agy, ["usage", "--json"], timeout: 30)
        guard r.status == 0 else { throw QuotaError.message("agy usage 失败（退出码 \(r.status)）") }
        return try parseAll(r.stdout, now: now)
    }
}

struct ProcessResult {
    var status: Int32
    var stdout: Data
}

/// 跑一个命令，超时就结束它。不经过 shell。
/// 硬上限：到时先 SIGTERM，2 秒后还没退出就 SIGKILL；输出边跑边读，不等管道关闭
/// （子进程再派生的后台进程即使占着管道，也不会把这里卡住）。
func runProcess(_ path: String, _ args: [String], timeout: TimeInterval) throws -> ProcessResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice

    // 回调在后台线程跑：「从管道取」和「放进 buffer」必须在同一把锁里，
    // 否则进程刚退出时，最后一段已被回调取走、还没放进 buffer，收尾就拿到缺一截的输出
    // （12-14 满负载 3000 次丢 5 次，表现为 Claude 偶发「钥匙串里没有凭证」）。
    // 用 read 而不用 availableData：收尾把管道设成非阻塞后，availableData 遇到空管道会抛异常。
    let lock = NSLock()
    var buffer = Data()
    let reader = out.fileHandleForReading
    let fd = reader.fileDescriptor
    var chunk = [UInt8](repeating: 0, count: 65_536)
    func drainOnce() -> Int {   // 调用方持锁
        let n = read(fd, &chunk, chunk.count)
        if n > 0 { buffer.append(contentsOf: chunk[0..<n]) }
        return n
    }
    reader.readabilityHandler = { _ in
        lock.lock(); _ = drainOnce(); lock.unlock()
    }
    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    do { try p.run() } catch {
        reader.readabilityHandler = nil
        throw error
    }

    var timedOut = false
    if exited.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        p.terminate()
        if exited.wait(timeout: .now() + 2) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 2)
        }
    }
    reader.readabilityHandler = nil
    // 拿到锁时，正在跑的回调已经把它取到的放进 buffer；还留在管道里的，非阻塞读干净。
    // 之后才轮到的回调看到的是非阻塞的空管道，read 立刻返回，不会卡住。
    lock.lock()
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    while drainOnce() > 0 {}
    lock.unlock()
    if timedOut {
        throw QuotaError.message("\((path as NSString).lastPathComponent) 超时（\(Int(timeout)) 秒）")
    }
    lock.lock(); defer { lock.unlock() }
    return ProcessResult(status: p.terminationStatus, stdout: buffer)
}
