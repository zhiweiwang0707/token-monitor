import Darwin
import Foundation
import SQLite3
import Testing
@testable import TokenMonitor

@Suite struct NativeRunningTests {
    @Test func antigravityUsesLiveWALAndPresence() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("monitor-native-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let store = home.appendingPathComponent("antigravity")
        let presence = store.appendingPathComponent("presence")
        try FileManager.default.createDirectory(at: presence, withIntermediateDirectories: true)

        let busyID = "f1010dbb-f8d0-4083-9db6-c9b47b2cbdf0"
        let abandonedID = "2643964e-9a43-43a5-ab1e-c7f33cb5fa8a"
        let lock = presence.appendingPathComponent(busyID + ".lock")
        #expect(FileManager.default.createFile(atPath: lock.path, contents: Data()))
        let fd = open(lock.path, O_RDWR)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let dbURL = store.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func exec(_ sql: String) throws {
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries (
              conversation_id TEXT, workspace_uris TEXT, status TEXT, not_fully_idle INTEGER,
              killed INTEGER, last_user_input_time TEXT, last_modified_time TEXT
            );
            INSERT INTO conversation_summaries VALUES
              ('\(busyID)', '["file:///fixtures/sample%20project"]', 'CASCADE_RUN_STATUS_RUNNING', 1, 0,
               '2026-12-17T01:10:00Z', '2026-12-17T01:11:00Z'),
              ('\(abandonedID)', '["file:///fixtures/abandoned"]', 'CASCADE_RUN_STATUS_RUNNING', 1, 0,
               '2026-12-17T01:10:00Z', '2026-12-17T01:11:00Z');
            """)

        let active = NativeRunning.antigravity(geminiHome: home)
        #expect(active.map(\.title) == ["sample project"])
        #expect(active.first?.identity == "antigravity:" + busyID)
        #expect(active.first?.since == parseISODate("2026-12-17T01:10:00Z"))

        // 零值时间（如 0001-01-01T00:00:00Z）应回退到 last_modified_time，不能算出 739966 天
        try exec("UPDATE conversation_summaries SET last_user_input_time = '0001-01-01T00:00:00Z' WHERE conversation_id = '\(busyID)';")
        #expect(NativeRunning.antigravity(geminiHome: home).first?.since == parseISODate("2026-12-17T01:11:00Z"))

        try exec("UPDATE conversation_summaries SET status = 'CASCADE_RUN_STATUS_IDLE', not_fully_idle = 0 WHERE conversation_id = '\(busyID)';")
        #expect(NativeRunning.antigravity(geminiHome: home).isEmpty)
        try exec("UPDATE conversation_summaries SET not_fully_idle = 1, killed = 1 WHERE conversation_id = '\(busyID)';")
        #expect(NativeRunning.antigravity(geminiHome: home).isEmpty)
        try exec("UPDATE conversation_summaries SET status = 'CASCADE_RUN_STATUS_RUNNING', killed = 0 WHERE conversation_id = '\(busyID)';")
        try #require(flock(fd, LOCK_UN) == 0)
        #expect(NativeRunning.antigravity(geminiHome: home).isEmpty)
    }

    @Test func codexRequiresAnUnfinishedTurnAndWritableSessionDescriptor() throws {
        let sessions = URL(fileURLWithPath: "/fixtures/sessions", isDirectory: true)
        let active = "/fixtures/sessions/2026/12/17/rollout-active.jsonl"
        let idle = "/fixtures/sessions/2026/12/17/rollout-reader.jsonl"
        let other = "/fixtures/sessions-copy/2026/12/17/rollout-other.jsonl"
        let records = ["p103", "\nf21", "au", "n" + active, "\nf22", "ar", "n" + idle,
                       "\nf23", "aw", "n" + other, "\np104", "\nf20", "au", "n" + active]
        let bytes = Data(records.joined(separator: "\0").utf8)
        #expect(NativeRunning.codexRollouts(bytes, sessions: sessions) == [URL(fileURLWithPath: active)])

        let start = #"{"timestamp":"2026-12-17T01:10:00.115Z","type":"event_msg","payload":{"type":"task_started"}}"#
        let end = #"{"timestamp":"2026-12-17T01:11:00.710Z","type":"event_msg","payload":{"type":"task_complete"}}"#
        let abort = #"{"timestamp":"2026-12-17T01:11:00.710Z","type":"event_msg","payload":{"type":"turn_aborted"}}"#
        let output = #"{"timestamp":"2026-12-17T01:11:00.710Z","type":"response_item","payload":{"type":"task_complete"}}"#
        let expected = parseISODate("2026-12-17T01:10:00.115Z")
        #expect(NativeRunning.codexLifecycleEvent(in: [start, output].joined(separator: "\n"))?.startedAt == expected)
        #expect(NativeRunning.codexLifecycleEvent(in: [start, end].joined(separator: "\n"))?.startedAt == nil)
        #expect(NativeRunning.codexLifecycleEvent(in: [start, abort].joined(separator: "\n"))?.startedAt == nil)
        #expect(NativeRunning.codexLifecycleEvent(in: [end, start].joined(separator: "\n"))?.startedAt == expected)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("codex-native-\(UUID())")
        defer { try? FileManager.default.removeItem(at: file) }
        let largeToolRecord = #"{"type":"response_item","payload":""# + String(repeating: "x", count: 300_000) + #""}"#
        try [start, largeToolRecord, ""].joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        #expect(NativeRunning.codexTurn(file: file) == expected)
        try [start, end, largeToolRecord, ""].joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        #expect(NativeRunning.codexTurn(file: file) == nil)
    }

    @Test func collabRegistrationsResolveTheNativeSessionID() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("monitor-registrations-\(UUID())")
        let stream = fm.temporaryDirectory.appendingPathComponent("codex-ev.\(UUID())")
        defer {
            try? fm.removeItem(at: dir)
            try? fm.removeItem(at: stream)
        }
        let session = "ceef23d3-72be-4619-9c1c-7fd7d029733f"
        let event = #"{"type":"thread.started","thread_id":"\#(session)"}"#
        try event.write(to: stream, atomically: true, encoding: .utf8)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let registration: [String: Any] = [
            "tool": "codex", "pid": Int(getpid()), "model": "gpt-6",
            "started_at": Date().timeIntervalSince1970, "stream_file": stream.path,
        ]
        try JSONSerialization.data(withJSONObject: registration).write(to: dir.appendingPathComponent("one.json"))
        #expect(Running.collabTasks(dir: dir).first?.identity == "codex:" + session)
    }

    @Test func onlyIdenticalSessionsAreDeduplicated() {
        let now = Date()
        let dispatched = RunningItem(who: "Codex", title: "审查", project: "demo", since: now, identity: "codex:a")
        let sameNative = RunningItem(who: "Codex", title: "demo", project: nil, since: now, identity: "codex:a")
        let independent = RunningItem(who: "Codex", title: "demo", project: nil,
                                      since: now.addingTimeInterval(10), identity: "codex:b")
        #expect(Running.merged([dispatched, sameNative, independent]) == [independent, dispatched])
    }
}
