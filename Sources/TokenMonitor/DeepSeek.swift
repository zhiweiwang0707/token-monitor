import Foundation

/// DeepSeek：GET https://api.deepseek.com/user/balance
/// API Key 从 ~/.config/deepseek/api_key 读取，只在内存中使用：不写盘、不进缓存、不打印。
enum DeepSeek {
    static let endpoint = URL(string: "https://api.deepseek.com/user/balance")!
    static let session = URLSession(configuration: .ephemeral)
    static var defaultKeyURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/deepseek/api_key")
    }

    static func readAPIKey(from url: URL = defaultKeyURL) throws -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw QuotaError.message("未配置 DeepSeek API Key")
        }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw QuotaError.message("未配置 DeepSeek API Key")
        }
        return key
    }

    static func parse(_ data: Data, now: Date = Date()) throws -> ProviderBalance {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let infos = root["balance_infos"] as? [[String: Any]] else {
            throw QuotaError.message("返回格式不对")
        }
        let available = (root["is_available"] as? Bool) ?? true
        var entries: [BalanceEntry] = []
        for info in infos {
            guard let currency = info["currency"] as? String, !currency.isEmpty,
                  let total = parseAmount(info["total_balance"]) else { continue }
            var detail: String? = nil
            if let granted = parseNumber(info["granted_balance"]), granted > 0.0001 {
                detail = "含赠金 \(formatCurrencyAmount(granted, currency: currency))"
            }
            entries.append(BalanceEntry(currency: currency, amount: total, detail: detail))
        }
        if entries.isEmpty && available {
            throw QuotaError.message("返回里没有余额字段")
        }
        return ProviderBalance(entries: entries, isAvailable: available, asOf: now)
    }

    static func fetch(
        now: Date = Date(),
        apiKey: () throws -> String = { try readAPIKey() },
        transport: ((URLRequest) async throws -> (Data, URLResponse))? = nil
    ) async throws -> ProviderBalance {
        let key = try apiKey()
        var req = URLRequest(url: endpoint, timeoutInterval: 20)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("token-monitor/0.1", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, resp) = try await (transport ?? { try await session.data(for: $0) })(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200: return try parse(data, now: now)
        case 401: throw QuotaError.message("API Key 无效")
        case 429: throw QuotaError.message("接口限流，稍后自动重试")
        default: throw QuotaError.message("接口返回 HTTP \(code)")
        }
    }

    private static func parseNumber(_ value: Any?) -> Double? {
        if let n = value as? Double { return n }
        if let n = value as? Int { return Double(n) }
        if let s = value as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func parseAmount(_ value: Any?) -> String? {
        guard let n = parseNumber(value) else { return nil }
        return String(format: "%.2f", n)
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
