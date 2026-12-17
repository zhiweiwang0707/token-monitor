import Foundation
import Testing
@testable import TokenMonitor

// 所有数据都是假的，不读真实钥匙串、不联网。

let now = Date(timeIntervalSince1970: 1_796_630_000) // 2026-12-07 15:53 +08:00

@Suite struct ClaudeTests {
    let sample = """
    {"five_hour":{"utilization":73.0,"resets_at":"2026-12-07T08:30:00.833541+00:00"},
     "seven_day":{"utilization":22.0,"resets_at":"2026-12-13T01:00:00.833564+00:00"},
     "limits":[
      {"kind":"session","percent":73,"percent_precise":72.3,"resets_at":"2026-12-07T08:30:00.833541+00:00","scope":null},
      {"kind":"weekly_all","percent":22,"percent_precise":21.9,"resets_at":"2026-12-13T01:00:00.833564+00:00","scope":null},
      {"kind":"weekly_scoped","percent":17,"percent_precise":16.4,"resets_at":"2026-12-13T00:59:59.833716+00:00",
       "scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}}]}
    """

    @Test func parsesLimitsIncludingFable() throws {
        let q = try Claude.parse(Data(sample.utf8), now: now)
        #expect(abs(q.fiveHour!.remaining - 0.277) < 0.0001)
        #expect(abs(q.weekly!.remaining - 0.781) < 0.0001)
        #expect(q.extras.count == 1)
        #expect(q.extras[0].label == "Fable 1 周")
        #expect(abs(q.extras[0].remaining - 0.836) < 0.0001)
        #expect(q.fiveHour!.resetsAt != nil) // 微秒时间也能解析
    }

    @Test func fallsBackToLegacyFields() throws {
        let legacy = #"{"five_hour":{"utilization":40,"resets_at":"2026-12-07T08:30:00Z"},"seven_day":{"utilization":10,"resets_at":null}}"#
        let q = try Claude.parse(Data(legacy.utf8), now: now)
        #expect(abs(q.fiveHour!.remaining - 0.6) < 0.0001)
        #expect(q.weekly!.resetsAt == nil)
        #expect(q.extras.isEmpty) // 没有 Fable 字段就不显示
    }

    @Test func noQuotaFieldsThrows() {
        #expect(throws: QuotaError.self) { try Claude.parse(Data(#"{"limits":[]}"#.utf8), now: now) }
    }

    @Test func credentialParsing() throws {
        let c = try Claude.parseCredential(Data(#"{"claudeAiOauth":{"accessToken":"t","expiresAt":1796630000000}}"#.utf8))
        #expect(c.expiresAt == Date(timeIntervalSince1970: 1_796_630_000))
        #expect(throws: QuotaError.self) { try Claude.parseCredential(Data(#"{"other":{}}"#.utf8)) }
    }

    @Test func sessionNeverCachesToDisk() {
        // 默认会话会把带 Authorization 头的请求写进 ~/Library/Caches/<bundle id>/Cache.db（12-07 实测踩过）
        let c = Claude.session.configuration
        #expect((c.urlCache?.diskCapacity ?? 0) == 0)
    }

    @Test func expiredCredentialStopsBeforeNetwork() async {
        let expired = Claude.Credential(accessToken: "t", expiresAt: now.addingTimeInterval(-60))
        do {
            _ = try await Claude.fetch(now: now, credential: { expired })
            Issue.record("应该报凭证过期")
        } catch {
            #expect(describe(error).contains("凭证过期"))
        }
    }
}

@Suite struct CodexTests {
    func line(_ ts: String, id: String = "codex", used5h: Double, reset5h: Double, usedW: Double = 30, resetW: Double = 1_797_117_911) -> String {
        #"{"timestamp":"\#(ts)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"\#(id)","primary":{"used_percent":\#(used5h),"window_minutes":300,"resets_at":\#(reset5h)},"secondary":{"used_percent":\#(usedW),"window_minutes":10080,"resets_at":\#(resetW)}}}}"#
    }

    @Test func takesLastCodexLineAndSkipsOtherLimits() {
        let text = [
            line("2026-12-07T07:00:00.000Z", used5h: 10, reset5h: 1_796_643_852),
            line("2026-12-07T07:30:00.000Z", used5h: 47, reset5h: 1_796_643_852),
            line("2026-12-07T07:31:00.000Z", id: "codex_spark", used5h: 99, reset5h: 1_796_643_852),
        ].joined(separator: "\n")
        let q = Codex.parseLatest(text[...], now: now)!
        #expect(abs(q.fiveHour!.remaining - 0.53) < 0.0001)
        #expect(abs(q.weekly!.remaining - 0.70) < 0.0001)
        #expect(q.asOf == parseISODate("2026-12-07T07:30:00.000Z"))
    }

    @Test func windowAlreadyResetShowsFull() {
        let text = line("2026-12-07T01:00:00.000Z", used5h: 90, reset5h: 1_796_600_000)
        let q = Codex.parseLatest(text[...], now: now)!
        #expect(q.fiveHour!.remaining == 1)
        #expect(q.fiveHour!.resetsAt == nil)
        #expect(Format.windowLine(q.fiveHour!, now: now) == "5 小时\t剩 100%\t已重置")
    }

    @Test func readsNewestSessionFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aqb-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let day = dir.appendingPathComponent(String(format: "%04d/%02d/%02d", c.year!, c.month!, c.day!))
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let old = day.appendingPathComponent("rollout-a.jsonl"), new = day.appendingPathComponent("rollout-b.jsonl")
        try line("2026-12-07T06:00:00.000Z", used5h: 5, reset5h: 1_796_643_852).write(to: old, atomically: true, encoding: .utf8)
        try (line("2026-12-07T07:40:00.000Z", used5h: 60, reset5h: 1_796_643_852) + "\n{\"type\":\"other\"}").write(to: new, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: new.path)
        let q = try Codex.read(now: now, sessionsDir: dir)
        #expect(abs(q.fiveHour!.remaining - 0.4) < 0.0001)
    }

    /// 旧会话被续上：文件修改时间最新，里面的额度记录却是几天前的，不能拿它当最新数据。
    @Test func resumedOldSessionDoesNotHideNewerRecord() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aqb-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        func dayDir(_ d: Date) throws -> URL {
            let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
            let u = dir.appendingPathComponent(String(format: "%04d/%02d/%02d", c.year!, c.month!, c.day!))
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }
        let resumed = try dayDir(now.addingTimeInterval(-4 * 86_400)).appendingPathComponent("rollout-old.jsonl")
        let fresh = try dayDir(now).appendingPathComponent("rollout-new.jsonl")
        try (line("2026-12-02T18:28:08.000Z", used5h: 56, reset5h: 1_796_251_963) + "\n{\"type\":\"other\"}").write(to: resumed, atomically: true, encoding: .utf8)
        try line("2026-12-07T07:40:00.000Z", used5h: 100, reset5h: 1_796_643_852).write(to: fresh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: resumed.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-600)], ofItemAtPath: fresh.path)
        let q = try Codex.read(now: now, sessionsDir: dir)
        #expect(q.fiveHour!.remaining == 0)
        #expect(q.fiveHour!.wasReset == false)
    }

    @Test func noSessionsThrows() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aqb-empty-\(UUID())")
        #expect(throws: QuotaError.self) { try Codex.read(now: now, sessionsDir: dir) }
    }
}

@Suite struct GeminiTests {
    let sample = """
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
     {"name":"Gemini Models","buckets":[
      {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.8081,"reset_time":"2026-12-12T22:28:46Z"},
      {"id":"gemini-5h","window":"5h","remaining_fraction":0.6431,"reset_time":"2026-12-07T10:52:27Z"}]},
     {"name":"Claude and GPT models","buckets":[
      {"id":"3p-5h","window":"5h","remaining_fraction":0.1,"reset_time":"2026-12-07T10:00:00Z"}]}]}}}
    """

    @Test func takesGeminiGroup() throws {
        let q = try Gemini.parse(Data(sample.utf8), now: now)
        #expect(abs(q.fiveHour!.remaining - 0.6431) < 0.0001)
        #expect(abs(q.weekly!.remaining - 0.8081) < 0.0001)
    }

    @Test func parsesBothGeminiAndClaudeGroups() throws {
        let all = try Gemini.parseAll(Data(sample.utf8), now: now)
        #expect(abs(all.gemini.fiveHour!.remaining - 0.6431) < 0.0001)
        #expect(abs(all.claude!.fiveHour!.remaining - 0.1) < 0.0001)

        let onlyGemini = #"{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0.9}]}]}}}"#
        let partial = try Gemini.parseAll(Data(onlyGemini.utf8), now: now)
        #expect(abs(partial.gemini.fiveHour!.remaining - 0.9) < 0.0001)
        #expect(partial.claude == nil)
    }

    @Test func unusedWindowHasNoResetTime() throws {
        let unused = #"{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}"#
        let q = try Gemini.parse(Data(unused.utf8), now: now)
        #expect(q.fiveHour!.resetsAt == nil)
        #expect(Format.reset(q.fiveHour!.resetsAt, now: now) == "未使用")
    }

    @Test func badOutputThrows() {
        #expect(throws: QuotaError.self) { try Gemini.parse(Data("not json".utf8), now: now) }
    }

    @Test func missingGeminiGroupThrows() {
        let other = #"{"command":{"data":{"groups":[{"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":0.1}]}]}}}"#
        #expect(throws: QuotaError.self) { try Gemini.parse(Data(other.utf8), now: now) }
    }

    @Test func processIgnoringTermIsKilled() {
        let t0 = Date()
        #expect(throws: QuotaError.self) { try runProcess("/bin/sh", ["-c", "trap '' TERM; sleep 30"], timeout: 0.3) }
        #expect(Date().timeIntervalSince(t0) < 5)
    }

    @Test func grandchildHoldingPipeDoesNotBlock() throws {
        let t0 = Date()
        let r = try runProcess("/bin/sh", ["-c", "echo ok; (sleep 30 &) ; exit 0"], timeout: 10)
        #expect(String(decoding: r.stdout, as: UTF8.self) == "ok\n")
        #expect(Date().timeIntervalSince(t0) < 3)
    }

    /// 进程刚退出时，最后一段输出可能正被后台回调读着；不能丢（12-14 Claude 偶发「钥匙串里没有凭证」）。
    @Test func shortOutputIsNeverLost() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("aqb-out-\(UUID()).txt")
        defer { try? FileManager.default.removeItem(at: f) }
        let text = String(repeating: "{\"claudeAiOauth\":\"x\"}", count: 150)   // 约 3KB，和钥匙串里的凭证差不多大
        try text.write(to: f, atomically: true, encoding: .utf8)
        var lost = 0
        for _ in 0..<1000 {
            let r = try runProcess("/bin/cat", [f.path], timeout: 10)
            if r.stdout.count != text.utf8.count { lost += 1 }
        }
        #expect(lost == 0)
    }

    @Test func processTimeoutIsReported() {
        #expect(throws: QuotaError.self) { try runProcess("/bin/sleep", ["5"], timeout: 0.3) }
    }
}

@Suite struct RunningTests {
    func tempDir(_ files: [String: String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aqb-run-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (n, c) in files { try c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
        return dir
    }

    // pid 100 活着、启动时间早于登记；pid 200 已死；pid 300 活着但启动晚于登记（pid 被复用）
    func fakeStart(_ pid: Int32) -> Date? {
        switch pid {
        case 100: return now.addingTimeInterval(-7200)
        case 300: return now.addingTimeInterval(-60)
        default: return nil
        }
    }

    @Test func claudeWindowsOnlyBusyAndAlive() throws {
        let started = (now.timeIntervalSince1970 - 3600) * 1000
        let dir = try tempDir([
            "100.json": #"{"pid":100,"startedAt":\#(started),"status":"busy","name":"示例窗口","statusUpdatedAt":\#((now.timeIntervalSince1970 - 720) * 1000)}"#,
            "101.json": #"{"pid":100,"startedAt":\#(started),"status":"idle","name":"空闲窗口"}"#,
            "200.json": #"{"pid":200,"startedAt":\#(started),"status":"busy","name":"已关"}"#,
            "300.json": #"{"pid":300,"startedAt":\#(started),"status":"busy","name":"pid 被复用"}"#,
            "x.key": "ignored",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let items = Running.claudeWindows(dir: dir, start: fakeStart)
        #expect(items.map(\.title) == ["示例窗口"])
        #expect(Format.duration(since: items[0].since, now: now) == "12 分钟")
    }

    @Test func collabTasksSkipStaleEntries() throws {
        let started = now.timeIntervalSince1970 - 120
        let dir = try tempDir([
            "codex-1.json": #"{"tool":"codex","pid":100,"started_at":\#(started),"title":"代码审查任务","project":"demo"}"#,
            "gemini-2.json": #"{"tool":"gemini","pid":200,"started_at":\#(started),"title":"已结束"}"#,
            "codex-3.json": #"{"tool":"codex","pid":300,"started_at":\#(now.timeIntervalSince1970 - 4 * 86400),"title":"12-03 残留"}"#,
            "bad.json": "{",
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let items = Running.collabTasks(dir: dir, start: fakeStart)
        #expect(items.count == 1)
        #expect(Format.runningLine(items[0], now: now) == "Codex\t代码审查任务 · demo · 2 分钟")
    }

    @Test func collabTaskShowsModel() throws {
        let dir = try tempDir([
            "codex-1.json": #"{"tool":"codex","pid":100,"started_at":\#(now.timeIntervalSince1970 - 120),"title":"审查","project":"demo","model":"gpt-6.2-sol"}"#,
            "claude-2.json": #"{"tool":"claude","pid":100,"started_at":\#(now.timeIntervalSince1970 - 60),"title":"复核","project":"demo","model":"claude-opus-5-5"}"#,
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let items = Running.collabTasks(dir: dir, start: fakeStart).sorted { $0.who < $1.who }
        #expect(items.count == 2)
        #expect(Format.runningLine(items[0], now: now) == "Claude\t复核 · demo · Opus 5.5 · 1 分钟")
        #expect(Format.runningLine(items[1], now: now) == "Codex\t审查 · demo · Sol 6.2 · 2 分钟")
    }

    /// 从对话记录末尾读最近一条回复的模型：跳过 <synthetic>，以最后一条真实回复为准。
    @Test func claudeWindowShowsModelFromTranscript() throws {
        let started = (now.timeIntervalSince1970 - 3600) * 1000
        let sessions = try tempDir([
            "100.json": #"{"pid":100,"startedAt":\#(started),"status":"busy","name":"主开发","sessionId":"s1","cwd":"/Users/x/my proj"}"#,
        ])
        let projects = try tempDir([:])
        defer { try? FileManager.default.removeItem(at: sessions); try? FileManager.default.removeItem(at: projects) }
        let pdir = projects.appendingPathComponent("-Users-x-my-proj")
        try FileManager.default.createDirectory(at: pdir, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"assistant","message":{"model":"claude-fable-5-2","content":[]}}"#,
            #"{"type":"user","message":{"content":"/model opus"}}"#,
            #"{"type":"assistant","message":{"model":"claude-opus-5-5","content":[]}}"#,
            #"{"type":"assistant","message":{"model":"<synthetic>","content":[]}}"#,
            #"{"type":"user","message":{"content":"继续"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: pdir.appendingPathComponent("s1.jsonl"), atomically: true, encoding: .utf8)
        let items = Running.claudeWindows(dir: sessions, projectsDir: projects, start: fakeStart)
        #expect(items.map(\.model) == ["claude-opus-5-5"])
        #expect(Format.runningLine(items[0], now: now).hasPrefix("Claude\t主开发 · Opus 5.5 · "))
        // 没有对话记录时不显示模型，也不影响别的
        #expect(Running.claudeWindows(dir: sessions, projectsDir: URL(fileURLWithPath: "/nonexistent-\(UUID())"), start: fakeStart).map(\.model) == [nil])
    }

    @Test func modelNamesAreShort() {
        #expect(Format.modelName("claude-opus-5-5") == "Opus 5.5")
        #expect(Format.modelName("claude-fable-5-2") == "Fable 5.2")
        #expect(Format.modelName("claude-sonnet-4-5-20250929") == "Sonnet 4.5")
        #expect(Format.modelName("claude-opus-5-5[1m]") == "Opus 5.5")
        #expect(Format.modelName("gpt-6.2-sol") == "Sol 6.2")
        #expect(Format.modelName("gpt-6.2-astra") == "Astra 6.2")
        #expect(Format.modelName("gpt-6-luna") == "Luna 6")
        #expect(Format.modelName("gpt-reserve") == "Reserve")
        #expect(Format.modelName("gemini-4-neon-high") == "Neon 4")
        #expect(Format.modelName("gemini-4-hydrogen-xhigh") == "Hydrogen 4")
        #expect(Format.modelName("claude-opus-5-5-high") == "Opus 5.5")
    }

    @Test func missingDirsGiveEmpty() {
        let dir = URL(fileURLWithPath: "/nonexistent-\(UUID())")
        #expect(Running.claudeWindows(dir: dir).isEmpty)
        #expect(Running.collabTasks(dir: dir).isEmpty)
    }

    @Test func realProcessStartWorks() {
        #expect(Running.processStart(getpid()) != nil)
        #expect(Running.processStart(-1) == nil)
    }
}

@Suite struct DeepSeekTests {
    @Test func parsesCNYAndUSDAndGrantedBalance() throws {
        let json = """
        {"is_available":true,"balance_infos":[
          {"currency":"CNY","total_balance":"81.08","granted_balance":"0.00","topped_up_balance":"81.08"},
          {"currency":"USD","total_balance":"12.50","granted_balance":"2.50","topped_up_balance":"10.00"}
        ]}
        """
        let b = try DeepSeek.parse(Data(json.utf8), now: now)
        #expect(b.isAvailable == true)
        #expect(b.entries.count == 2)
        #expect(b.entries[0] == BalanceEntry(currency: "CNY", amount: "81.08", detail: nil))
        #expect(b.entries[1] == BalanceEntry(currency: "USD", amount: "12.50", detail: "含赠金 $2.50"))
        #expect(Format.balanceValue(b) == "¥81.08 · $12.50（含赠金 $2.50）")
    }

    @Test func parsesUnavailableBalance() throws {
        let empty = #"{"is_available":false,"balance_infos":[]}"#
        let b1 = try DeepSeek.parse(Data(empty.utf8), now: now)
        #expect(b1.isAvailable == false)
        #expect(Format.balanceValue(b1) == "余额不可用")

        let zero = #"{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"0.00","granted_balance":"0.00","topped_up_balance":"0.00"}]}"#
        let b2 = try DeepSeek.parse(Data(zero.utf8), now: now)
        #expect(Format.balanceValue(b2) == "¥0.00（不可用）")
    }

    @Test func badJSONThrows() {
        #expect(throws: QuotaError.self) { try DeepSeek.parse(Data("not json".utf8), now: now) }
        #expect(throws: QuotaError.self) { try DeepSeek.parse(Data(#"{"is_available":true,"balance_infos":[]}"#.utf8), now: now) }
    }

    @Test func missingOrEmptyKeyFileThrows() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("ds-missing-\(UUID())")
        #expect(throws: QuotaError.self) { try DeepSeek.readAPIKey(from: missing) }

        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("ds-empty-\(UUID())")
        defer { try? FileManager.default.removeItem(at: empty) }
        try "   \n ".write(to: empty, atomically: true, encoding: .utf8)
        #expect(throws: QuotaError.self) { try DeepSeek.readAPIKey(from: empty) }
    }

    @Test func httpErrorsAndNoSecretLeak() async {
        let secret = "sk-fake-secret-value-12345"
        for (code, expected) in [(401, "API Key 无效"), (429, "接口限流"), (500, "HTTP 500")] {
            do {
                _ = try await DeepSeek.fetch(
                    now: now,
                    apiKey: { secret },
                    transport: { req in
                        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(secret)")
                        let resp = HTTPURLResponse(url: DeepSeek.endpoint, statusCode: code, httpVersion: nil, headerFields: nil)!
                        return (Data(), resp)
                    }
                )
                Issue.record("HTTP \(code) 应该抛错")
            } catch {
                let msg = describe(error)
                #expect(msg.contains(expected))
                #expect(!msg.contains(secret))
            }
        }
    }

    @Test func sessionNeverCachesToDisk() {
        let c = DeepSeek.session.configuration
        #expect((c.urlCache?.diskCapacity ?? 0) == 0)
    }
}

@Suite struct JustOneAPITests {
    @Test func tokenPrefersConfigFileAndFallsBackToEnvLocal() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("joa-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tokenFile = dir.appendingPathComponent("token")
        let envFile = dir.appendingPathComponent(".env.local")
        try "OTHER=1\nexport JUSTONEAPI_TOKEN=\"env-tok-123\" # comment\n".write(to: envFile, atomically: true, encoding: .utf8)

        // token 文件不存在时回退 .env.local
        #expect(try JustOneAPI.readToken(tokenURL: tokenFile, envURL: envFile) == "env-tok-123")

        // token 文件存在时优先读 token 文件
        try "primary-tok-999\n".write(to: tokenFile, atomically: true, encoding: .utf8)
        #expect(try JustOneAPI.readToken(tokenURL: tokenFile, envURL: envFile) == "primary-tok-999")

        // 两个文件都不存在时报错
        let missing = dir.appendingPathComponent("nope")
        #expect(throws: QuotaError.self) { try JustOneAPI.readToken(tokenURL: missing, envURL: missing) }
    }

    @Test func parsesSSEAndStructuredContent() throws {
        let sse = """
        event: message
        data: {"jsonrpc":"2.0","id":1,"result":{"isError":false,"structuredContent":{"success":true,"code":0,"data":{"availableBalance":71.2,"balance":71.2,"reservedAmount":0,"currency":"CNY"}}}}
        """
        let b = try JustOneAPI.parse(Data(sse.utf8), now: now)
        #expect(b.entries == [BalanceEntry(currency: "CNY", amount: "71.20", detail: nil)])
        #expect(Format.balanceValue(b) == "¥71.20")
    }

    @Test func parsesFallbackContentTextAndReservedAmount() throws {
        let inner = #"{"success":true,"code":0,"data":{"availableBalance":50.5,"reservedAmount":3.25,"currency":"USD"}}"#
        let escaped = inner.replacingOccurrences(of: "\"", with: "\\\"")
        let json = #"{"jsonrpc":"2.0","id":1,"result":{"isError":false,"content":[{"type":"text","text":"\#(escaped)"}]}}"#
        let b = try JustOneAPI.parse(Data(json.utf8), now: now)
        #expect(b.entries == [BalanceEntry(currency: "USD", amount: "50.50", detail: "冻结 $3.25")])
        #expect(Format.balanceValue(b) == "$50.50（冻结 $3.25）")
    }

    @Test func parsesErrorsAndBadPayload() {
        #expect(throws: QuotaError.self) { try JustOneAPI.parse(Data("not sse or json".utf8), now: now) }
        let rpcErr = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"bad"}}"#
        #expect(throws: QuotaError.self) { try JustOneAPI.parse(Data(rpcErr.utf8), now: now) }
        let bizErr = #"{"jsonrpc":"2.0","id":1,"result":{"isError":false,"structuredContent":{"success":false,"code":100,"message":"TOKEN INVALID"}}}"#
        #expect(throws: QuotaError.self) { try JustOneAPI.parse(Data(bizErr.utf8), now: now) }
    }

    @Test func httpErrorsAndNoSecretLeak() async {
        let secret = "joa-fake-secret-token-67890"
        for (code, expected) in [(401, "Token 无效"), (403, "HTTP 403"), (429, "接口限流"), (502, "HTTP 502")] {
            do {
                _ = try await JustOneAPI.fetch(
                    now: now,
                    token: { secret },
                    transport: { req in
                        #expect(req.httpMethod == "POST")
                        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(secret)")
                        let resp = HTTPURLResponse(url: JustOneAPI.endpoint, statusCode: code, httpVersion: nil, headerFields: nil)!
                        return (Data(), resp)
                    }
                )
                Issue.record("HTTP \(code) 应该抛错")
            } catch {
                let msg = describe(error)
                #expect(msg.contains(expected))
                #expect(!msg.contains(secret))
            }
        }
    }

    @Test func sessionNeverCachesToDisk() {
        let c = JustOneAPI.session.configuration
        #expect((c.urlCache?.diskCapacity ?? 0) == 0)
    }
}

@Suite struct FormatTests {
    @Test func titleAndLevels() {
        var c = ProviderState(), x = ProviderState(), g = ProviderState()
        c.quota = ProviderQuota(fiveHour: QuotaWindow(label: "5 小时", remaining: 0.15, resetsAt: nil), asOf: now)
        x.quota = ProviderQuota(fiveHour: QuotaWindow(label: "5 小时", remaining: 0.399, resetsAt: nil), asOf: now)
        let t = Format.title(claude: c, codex: x, gemini: g)
        #expect(t.map(\.text).joined() == "C 15% · X 39% · G —")
        #expect(t.map(\.level) == [.low, .normal, .normal])
    }

    @Test func dumpIncludesClaudeAndBalances() {
        var c = ProviderState(), x = ProviderState(), g = ProviderState()
        c.quota = ProviderQuota(fiveHour: QuotaWindow(label: "5 小时", remaining: 0.86, resetsAt: nil), asOf: now)
        x.quota = ProviderQuota(fiveHour: QuotaWindow(label: "5 小时", remaining: 0.67, resetsAt: nil), asOf: now)
        g.quota = ProviderQuota(fiveHour: QuotaWindow(label: "5 小时", remaining: 0.51, resetsAt: nil), asOf: now)
        var d = BalanceState(), j = BalanceState()
        d.balance = ProviderBalance(entries: [BalanceEntry(currency: "CNY", amount: "81.08")], asOf: now)
        j.balance = ProviderBalance(entries: [BalanceEntry(currency: "CNY", amount: "71.20")], asOf: now)
        let text = Format.dump(claude: c, codex: x, gemini: g, deepseek: d, justoneapi: j, running: [], now: now)
        #expect(text.hasPrefix("C 86% · X 67% · G 51%\n"))
        #expect(text.contains("\nClaude\n"))
        #expect(text.contains("API 余额"))
        #expect(text.contains("DeepSeek  ¥81.08"))
        #expect(text.contains("JustOneAPI  ¥71.20"))
    }

    @Test func errorKeepsOldValueWithAge() {
        var s = ProviderState()
        s.quota = ProviderQuota(fiveHour: QuotaWindow(label: "5 小时", remaining: 0.5, resetsAt: nil), asOf: now.addingTimeInterval(-600))
        s.error = "接口返回 HTTP 500"
        #expect(Format.note(name: "Claude", state: s, now: now) == "接口返回 HTTP 500（显示的是 10 分钟前的数据）")
        s.error = nil
        #expect(Format.note(name: "Claude", state: s, now: now) == nil)
        #expect(Format.note(name: "Codex", state: s, now: now) == "数据来自 10 分钟前的 Codex 运行")

        var b = BalanceState()
        b.balance = ProviderBalance(entries: [BalanceEntry(currency: "CNY", amount: "81.08")], asOf: now.addingTimeInterval(-600))
        b.error = "接口限流，稍后自动重试"
        #expect(Format.balanceNote(b, now: now) == "接口限流，稍后自动重试（显示的是 10 分钟前的数据）")
    }

    @Test func longTitlesAreCut() {
        let r = RunningItem(who: "Gemini", title: String(repeating: "长", count: 50), project: nil, since: now)
        #expect(Format.runningLine(r, now: now).contains("…"))
        var s = ProviderState()
        s.quota = ProviderQuota(asOf: now)
        #expect(Format.note(name: "Codex", state: s, now: now) == "数据来自刚刚的 Codex 运行")
    }
}
