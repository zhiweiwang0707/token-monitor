import Foundation

/// Claude：GET https://api.anthropic.com/api/oauth/usage（Claude Code `/usage` 用的同一个接口）。
/// token 从钥匙串「Claude Code-credentials」读，只在内存里用：不刷新、不写盘、不打印。
enum Claude {
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// 不落盘的会话：默认的 URLSession.shared 会把请求（含 Authorization 头）和响应缓存进
    /// ~/Library/Caches/<bundle id>/Cache.db，ephemeral 只放内存。
    static let session = URLSession(configuration: .ephemeral)

    /// 解析接口返回。优先用 `limits[]`（session / weekly_all / weekly_scoped），
    /// 没有时退回 `five_hour` / `seven_day`。
    static func parse(_ data: Data, now: Date = Date()) throws -> ProviderQuota {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuotaError.message("返回格式不对")
        }
        var q = ProviderQuota(asOf: now)
        if let limits = root["limits"] as? [[String: Any]] {
            for l in limits {
                guard let used = (l["percent_precise"] as? Double) ?? (l["percent"] as? Double) else { continue }
                let reset = parseISODate(l["resets_at"] as? String)
                switch l["kind"] as? String {
                case "session":
                    q.fiveHour = QuotaWindow(label: "5 小时", remaining: clampFraction(1 - used / 100), resetsAt: reset)
                case "weekly_all":
                    q.weekly = QuotaWindow(label: "1 周", remaining: clampFraction(1 - used / 100), resetsAt: reset)
                case "weekly_scoped":
                    let scope = l["scope"] as? [String: Any]
                    let model = (scope?["model"] as? [String: Any])?["display_name"] as? String
                    let surface = (scope?["surface"] as? [String: Any])?["display_name"] as? String
                    let name = model ?? surface ?? "分项"
                    q.extras.append(QuotaWindow(label: "\(name) 1 周", remaining: clampFraction(1 - used / 100), resetsAt: reset))
                default:
                    continue
                }
            }
        }
        func legacy(_ key: String, _ label: String) -> QuotaWindow? {
            guard let w = root[key] as? [String: Any],
                  let used = (w["utilization_precise"] as? Double) ?? (w["utilization"] as? Double) else { return nil }
            return QuotaWindow(label: label, remaining: clampFraction(1 - used / 100), resetsAt: parseISODate(w["resets_at"] as? String))
        }
        if q.fiveHour == nil { q.fiveHour = legacy("five_hour", "5 小时") }
        if q.weekly == nil { q.weekly = legacy("seven_day", "1 周") }
        q.extras.sort { a, b in a.label.lowercased().hasPrefix("fable") && !b.label.lowercased().hasPrefix("fable") }
        if q.fiveHour == nil && q.weekly == nil && q.extras.isEmpty {
            throw QuotaError.message("返回里没有额度字段（接口可能改了）")
        }
        return q
    }

    struct Credential {
        var accessToken: String
        var expiresAt: Date?
    }

    /// 解析钥匙串里存的 JSON：{"claudeAiOauth": {"accessToken": ..., "expiresAt": <毫秒>}}
    static func parseCredential(_ data: Data) throws -> Credential {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let o = root["claudeAiOauth"] as? [String: Any],
              let token = o["accessToken"] as? String, !token.isEmpty else {
            throw QuotaError.message("钥匙串里没有 Claude Code 的登录凭证")
        }
        let exp = (o["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        return Credential(accessToken: token, expiresAt: exp)
    }

    /// 用系统自带的 security 命令读（授权一次「始终允许」后不再弹窗；程序重新编译也不受影响）。
    static func readCredential() throws -> Credential {
        let r = try runProcess("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"], timeout: 30)
        guard r.status == 0 else {
            throw QuotaError.message("读不到钥匙串（security 退出码 \(r.status)）")
        }
        return try parseCredential(r.stdout)
    }

    static func fetch(now: Date = Date(), credential: () throws -> Credential = readCredential) async throws -> ProviderQuota {
        let cred = try credential()
        if let exp = cred.expiresAt, exp < now {
            throw QuotaError.message("凭证过期，用一下 Claude Code 会自动刷新")
        }
        var req = URLRequest(url: endpoint, timeoutInterval: 20)
        req.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("token-monitor", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200: return try parse(data, now: now)
        case 401: throw QuotaError.message("凭证失效，用一下 Claude Code 会自动刷新")
        case 429: throw QuotaError.message("接口限流，稍后自动重试")
        default: throw QuotaError.message("接口返回 HTTP \(code)")
        }
    }
}
