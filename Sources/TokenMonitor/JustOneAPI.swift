import Foundation

/// JustOneAPI：通过官方 Streamable HTTP MCP 端点调用免费工具 `get_account_balance`。
/// Token 优先从 ~/.config/justoneapi/token 读取，不存在时回退读取 ~/CC/luvlilly/.env.local 中的 JUSTONEAPI_TOKEN=。
/// 凭证只在内存中使用：不写盘、不进缓存、不打印。
enum JustOneAPI {
    static let endpoint = URL(string: "https://mcp.justoneapi.com/mcp")!
    static let session = URLSession(configuration: .ephemeral)
    static var defaultTokenURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/justoneapi/token")
    }
    static var defaultEnvURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("CC/luvlilly/.env.local")
    }

    static func readToken(tokenURL: URL = defaultTokenURL, envURL: URL = defaultEnvURL) throws -> String {
        if let text = try? String(contentsOf: tokenURL, encoding: .utf8) {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        if let envText = try? String(contentsOf: envURL, encoding: .utf8),
           let t = parseEnvToken(envText) {
            return t
        }
        throw QuotaError.message("未配置 JustOneAPI Token")
    }

    static func parseEnvToken(_ text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard line.hasPrefix("JUSTONEAPI_TOKEN=") else { continue }
            var val = String(line.dropFirst("JUSTONEAPI_TOKEN=".count)).trimmingCharacters(in: .whitespaces)
            if let quote = val.first, quote == "\"" || quote == "'" {
                let rest = val.dropFirst()
                if let end = rest.firstIndex(of: quote) {
                    val = String(rest[..<end])
                } else {
                    continue
                }
            } else if let hash = val.firstIndex(of: "#") {
                val = String(val[..<hash]).trimmingCharacters(in: .whitespaces)
            }
            if !val.isEmpty { return val }
        }
        return nil
    }

    /// 解析 Streamable HTTP MCP 响应（支持 text/event-stream 的 `data: {...}` 与直接 JSON）。
    static func parse(_ data: Data, now: Date = Date()) throws -> ProviderBalance {
        guard let rpc = extractJSONRPC(data) else {
            throw QuotaError.message("返回格式不对")
        }
        if let err = rpc["error"] as? [String: Any] {
            if let code = err["code"] as? Int {
                throw QuotaError.message("接口返回错误（\(code)）")
            }
            throw QuotaError.message("接口返回错误")
        }
        guard let result = rpc["result"] as? [String: Any] else {
            throw QuotaError.message("返回格式不对")
        }
        if result["isError"] as? Bool == true {
            throw QuotaError.message("查询余额失败")
        }
        let payload = extractPayload(from: result)
        guard let payload else {
            throw QuotaError.message("返回里没有余额字段")
        }
        if let code = payload["code"] as? Int, code != 0 {
            if code == 100 { throw QuotaError.message("Token 无效或未激活") }
            throw QuotaError.message("接口返回错误码 \(code)")
        }
        if payload["success"] as? Bool == false {
            throw QuotaError.message("查询余额失败")
        }
        guard let body = payload["data"] as? [String: Any],
              let avail = parseNumber(body["availableBalance"]) ?? parseNumber(body["balance"]) ?? parseNumber(body["ledgerBalance"]) else {
            throw QuotaError.message("返回里没有余额字段")
        }
        let currency = (body["currency"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "CNY"
        var detail: String? = nil
        if let reserved = parseNumber(body["reservedAmount"]), reserved > 0.0001 {
            detail = "冻结 \(formatCurrencyAmount(reserved, currency: currency))"
        }
        let entry = BalanceEntry(currency: currency, amount: String(format: "%.2f", avail), detail: detail)
        return ProviderBalance(entries: [entry], isAvailable: true, asOf: now)
    }

    static func fetch(
        now: Date = Date(),
        token: () throws -> String = { try readToken() },
        transport: ((URLRequest) async throws -> (Data, URLResponse))? = nil
    ) async throws -> ProviderBalance {
        let tok = try token()
        var req = URLRequest(url: endpoint, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("token-monitor/0.1", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": ["name": "get_account_balance", "arguments": [String: Any]()],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await (transport ?? { try await session.data(for: $0) })(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200: return try parse(data, now: now)
        case 401: throw QuotaError.message("Token 无效或已过期")
        case 403: throw QuotaError.message("接口拒绝访问（HTTP 403）")
        case 429: throw QuotaError.message("接口限流，稍后自动重试")
        default: throw QuotaError.message("接口返回 HTTP \(code)")
        }
    }

    private static func extractJSONRPC(_ data: Data) -> [String: Any]? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let jsonStr = String(line.dropFirst("data:".count)).trimmingCharacters(in: .whitespaces)
            if let d = jsonStr.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               obj["result"] != nil || obj["error"] != nil {
                return obj
            }
        }
        return nil
    }

    private static func extractPayload(from result: [String: Any]) -> [String: Any]? {
        if let structured = result["structuredContent"] as? [String: Any] {
            return structured
        }
        if let content = result["content"] as? [[String: Any]] {
            for item in content {
                if let text = item["text"] as? String,
                   let d = text.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    return obj
                }
            }
        }
        return nil
    }

    private static func parseNumber(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? Int { return Double(n) }
        if let s = value as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func formatCurrencyAmount(_ value: Double, currency: String) -> String {
        let prefix: String
        switch currency.uppercased() {
        case "CNY": prefix = "¥"
        case "USD": prefix = "$"
        default: prefix = "\(currency) "
        }
        return "\(prefix)\(String(format: "%.2f", value))"
    }
}
