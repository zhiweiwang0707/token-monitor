import Darwin
import Foundation
import SQLite3

enum NativeRunning {
    /// Antigravity's summary stores can share conversation IDs. Presence files
    /// outlive conversations, so require the provider to still hold the lock.
    static func antigravity(geminiHome: URL) -> [RunningItem] {
        let stores = ["antigravity", "antigravity-ide", "antigravity-cli"].map {
            geminiHome.appendingPathComponent($0)
        }
        return stores.flatMap { store in
            antigravity(store: store) { id in
                hasPresenceLock(in: store, conversationID: id)
            }
        }
    }

    static func antigravity(store: URL, hasPresence: (String) -> Bool) -> [RunningItem] {
        let database = store.appendingPathComponent("conversation_summaries.db")
        return readDatabase(database, sql: """
            SELECT conversation_id, workspace_uris,
                   CASE WHEN unixepoch(last_user_input_time) > 86400 THEN unixepoch(last_user_input_time)
                        ELSE unixepoch(last_modified_time) END
              FROM conversation_summaries
             WHERE coalesce(killed, 0) = 0
               AND (status = 'CASCADE_RUN_STATUS_RUNNING' OR not_fully_idle = 1)
             ORDER BY last_modified_time DESC
            """) { row in
            guard let id = string(row, 0).flatMap({ UUID(uuidString: $0) }),
                  sqlite3_column_type(row, 2) != SQLITE_NULL,
                  hasPresence(id.uuidString.lowercased()) else { return nil }
            let ts = sqlite3_column_double(row, 2)
            guard ts > 86_400 else { return nil }

            let workspace = string(row, 1).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) }
            let project = workspace?.lazy.compactMap { location -> String? in
                guard let url = URL(string: location), url.isFileURL else { return nil }
                return projectName(url.path)
            }.first
            return RunningItem(who: "Antigravity", title: project ?? "会话", project: nil,
                               since: Date(timeIntervalSince1970: ts),
                               identity: "antigravity:" + id.uuidString.lowercased())
        }
    }

    private static func hasPresenceLock(in store: URL, conversationID: String) -> Bool {
        let location = store.appendingPathComponent("presence").appendingPathComponent(conversationID + ".lock")
        let fd = open(location.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return flock(fd, LOCK_SH | LOCK_NB) == -1 && errno == EWOULDBLOCK
    }

    static func codex(home: URL) -> [RunningItem] {
        // Codex retains writable descriptors for loaded rollouts, including idle
        // ones. Require a start event without a later terminal event as well.
        guard let result = try? runProcess("/usr/sbin/lsof",
                                           ["-nP", "-a", "-u", String(getuid()), "-c", "codex", "-F0fan"],
                                           timeout: 3) else { return [] }
        let sessions = home.appendingPathComponent("sessions").resolvingSymlinksInPath()
        let paths = codexRollouts(result.stdout, sessions: sessions)
        guard !paths.isEmpty else { return [] }

        let active = paths.compactMap { path -> (id: UUID, since: Date)? in
            let name = path.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: String(name.suffix(36))), let since = codexTurn(file: path) else { return nil }
            return (id, since)
        }
        guard !active.isEmpty else { return [] }
        // IDs come from UUID, so the IN list can contain only canonical UUID strings.
        let ids = active.map { "'" + $0.id.uuidString.lowercased() + "'" }.joined(separator: ",")
        let rows = readDatabase(home.appendingPathComponent("state_5.sqlite"), sql: """
            SELECT id, cwd, model FROM threads WHERE id IN (\(ids))
            """) { row -> (UUID, String?, String?)? in
            guard let id = string(row, 0).flatMap({ UUID(uuidString: $0) }) else { return nil }
            return (id, string(row, 1).flatMap(projectName), string(row, 2).flatMap { $0.isEmpty ? nil : $0 })
        }
        let metadata = Dictionary(rows.map { ($0.0, ($0.1, $0.2)) }, uniquingKeysWith: { first, _ in first })
        return active.map { id, since in
            RunningItem(who: "Codex", title: metadata[id]?.0 ?? "会话", project: nil,
                        since: since, model: metadata[id]?.1, identity: "codex:" + id.uuidString.lowercased())
        }
    }

    static func codexRollouts(_ output: Data, sessions: URL) -> Set<URL> {
        var writable = false
        var paths = Set<URL>()
        for field in String(decoding: output, as: UTF8.self).split(separator: "\0") {
            let record = field.drop(while: { $0 == "\n" })
            switch record.first {
            case "p", "f": writable = false
            case "a": writable = record == "aw" || record == "au"
            case "n" where writable:
                let path = URL(fileURLWithPath: String(record.dropFirst())).standardizedFileURL
                guard path.path.hasPrefix(sessions.path + "/"), path.pathExtension == "jsonl",
                      path.lastPathComponent.hasPrefix("rollout-") else { continue }
                paths.insert(path)
            default: break
            }
        }
        return paths
    }

    private static let codexLifecycle = try! NSRegularExpression(
        pattern: #"(?m)^\{"timestamp":"([0-9TZ:.,+\-]+)","type":"event_msg","payload":\{"type":"(task_started|turn_started|task_complete|turn_completed|turn_aborted|task_failed)""#
    )

    static func codexTurn(file: URL) -> Date? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard var end = try? handle.seekToEnd() else { return nil }

        // Walk backwards with fixed memory. A recent tool result can be larger
        // than a single read, or have pushed the turn start far back in the file.
        let blockSize: UInt64 = 128 * 1024
        var following = Data()
        while end > 0 {
            let start = end > blockSize ? end - blockSize : 0
            guard (try? handle.seek(toOffset: start)) != nil,
                  let block = try? handle.read(upToCount: Int(end - start)) else { return nil }

            var text = String(decoding: block + following, as: UTF8.self)[...]
            if start > 0 {
                // Discard an incomplete leading record. Its header will be in
                // the preceding block, plus the overlap if it straddles the boundary.
                text = text.firstIndex(of: "\n").map { text[text.index(after: $0)...] } ?? ""
            }
            if let latest = codexLifecycleEvent(in: String(text)) { return latest.startedAt }

            following = block.prefix(256)
            end = start
        }
        return nil
    }

    enum CodexLifecycle {
        case started(Date)
        case terminal

        var startedAt: Date? {
            if case .started(let time) = self { return time }
            return nil
        }
    }

    static func codexLifecycleEvent(in text: String) -> CodexLifecycle? {
        guard let match = codexLifecycle.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let event = Range(match.range(at: 2), in: text) else { return nil }
        guard text[event] == "task_started" || text[event] == "turn_started" else { return .terminal }
        guard let timestamp = Range(match.range(at: 1), in: text),
              let date = parseISODate(String(text[timestamp])) else { return nil }
        return .started(date)
    }

    private static func projectName(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let basename = URL(fileURLWithPath: path).lastPathComponent
        return basename.isEmpty || basename == "/" ? nil : basename
    }

    private static func readDatabase<T>(_ file: URL, sql: String, read: (OpaquePointer) -> T?) -> [T] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return [] }
        // Only open a live WAL when the provider already created both sidecars.
        // The immutable fallback is limited to standalone, checkpointed stores.
        let walExists = fm.fileExists(atPath: file.path + "-wal")
        let shmExists = fm.fileExists(atPath: file.path + "-shm")
        guard !walExists || shmExists else { return [] }
        let suffix = walExists && shmExists ? "?mode=ro" : "?mode=ro&immutable=1"
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.absoluteString + suffix, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            return []
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }

        var rows: [T] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            if let row = read(statement) { rows.append(row) }
            status = sqlite3_step(statement)
        }
        return status == SQLITE_DONE ? rows : []
    }

    private static func string(_ row: OpaquePointer, _ column: Int32) -> String? {
        guard let bytes = sqlite3_column_text(row, column) else { return nil }
        return String(cString: bytes)
    }
}
