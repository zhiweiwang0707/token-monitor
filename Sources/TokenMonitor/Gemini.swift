import Foundation

/// Gemini：Antigravity CLI 自带的 `agy usage --json`，取「Gemini Models」组的 5h 和 weekly。
enum Gemini {
    static func parse(_ data: Data, now: Date = Date()) throws -> ProviderQuota {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = ((root["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]] else {
            throw QuotaError.message("agy usage 返回格式不对")
        }
        guard let g = groups.first(where: { ($0["name"] as? String)?.hasPrefix("Gemini") == true }),
              let buckets = g["buckets"] as? [[String: Any]] else {
            throw QuotaError.message("agy usage 里没有 Gemini 组")
        }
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
        if q.fiveHour == nil && q.weekly == nil { throw QuotaError.message("agy usage 里没有 5 小时 / 1 周额度") }
        return q
    }

    /// 菜单栏程序不继承终端的 PATH，按常见安装位置找 agy。
    static func agyPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func fetch(now: Date = Date()) throws -> ProviderQuota {
        guard let agy = agyPath() else { throw QuotaError.message("没找到 agy 命令") }
        let r = try runProcess(agy, ["usage", "--json"], timeout: 30)
        guard r.status == 0 else { throw QuotaError.message("agy usage 失败（退出码 \(r.status)）") }
        return try parse(r.stdout, now: now)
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

    let lock = NSLock()
    var buffer = Data()
    let reader = out.fileHandleForReading
    reader.readabilityHandler = { h in
        let d = h.availableData
        lock.lock(); buffer.append(d); lock.unlock()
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
    // 进程退出前写进管道、还没被回调取走的部分：非阻塞读干净
    let fd = reader.fileDescriptor
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    var chunk = [UInt8](repeating: 0, count: 65_536)
    while true {
        let n = read(fd, &chunk, chunk.count)
        if n <= 0 { break }
        lock.lock(); buffer.append(contentsOf: chunk[0..<n]); lock.unlock()
    }
    if timedOut {
        throw QuotaError.message("\((path as NSString).lastPathComponent) 超时（\(Int(timeout)) 秒）")
    }
    lock.lock(); defer { lock.unlock() }
    return ProcessResult(status: p.terminationStatus, stdout: buffer)
}
