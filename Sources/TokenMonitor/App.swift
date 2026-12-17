import AppKit
import ServiceManagement

func describe(_ e: Error) -> String {
    if let q = e as? QuotaError { return q.description }
    if let u = e as? URLError { return "网络错误：\(u.localizedDescription)" }
    return (e as NSError).localizedDescription
}

func capture<T>(_ f: () async throws -> T) async -> Result<T, Error> {
    do { return .success(try await f()) } catch { return .failure(error) }
}

extension ProviderState {
    mutating func apply(_ r: Result<ProviderQuota, Error>, at now: Date) {
        lastAttempt = now
        switch r {
        case .success(let q): quota = q; error = nil
        case .failure(let e): error = describe(e)   // 保留上次的值
        }
    }
}

extension BalanceState {
    mutating func apply(_ r: Result<ProviderBalance, Error>, at now: Date) {
        lastAttempt = now
        switch r {
        case .success(let b): balance = b; error = nil
        case .failure(let e): error = describe(e)   // 保留上次的值
        }
    }
}

/// 数据只放内存。本地数据每分钟读；网络数据（agy usage 含 Gemini & Claude、DeepSeek/JustOneAPI 余额）最多 5 分钟一次。
@MainActor
final class Store {
    var claude = ProviderState()
    var codex = ProviderState()
    var gemini = ProviderState()
    var deepseek = BalanceState()
    var justoneapi = BalanceState()
    var running: [RunningItem]?
    var onChange: (() -> Void)?
    private var lastNetwork: Date?
    private var networkInFlight = false
    private var runningInFlight = false
    static let networkInterval: TimeInterval = 300

    func refreshLocal() {
        let now = Date()
        codex.apply(Result { try Codex.read(now: now) }, at: now)
        onChange?()
        guard !runningInFlight else { return }
        runningInFlight = true
        Task.detached(priority: .utility) {
            let items = Running.all()
            await MainActor.run {
                self.running = items
                self.runningInFlight = false
                self.onChange?()
            }
        }
    }

    func refreshNetwork(force: Bool) {
        guard !networkInFlight else { return }
        if !force, let l = lastNetwork, Date().timeIntervalSince(l) < Self.networkInterval { return }
        networkInFlight = true
        lastNetwork = Date()
        Task.detached(priority: .utility) {
            async let agy = capture { try Gemini.fetchAll() }
            async let d = capture { try await DeepSeek.fetch() }
            async let j = capture { try await JustOneAPI.fetch() }
            let (ar, dr, jr) = await (agy, d, j)
            await MainActor.run {
                let now = Date()
                switch ar {
                case .success(let u):
                    self.gemini.apply(.success(u.gemini), at: now)
                    if let c = u.claude {
                        self.claude.apply(.success(c), at: now)
                    } else {
                        self.claude.apply(.failure(QuotaError.message("agy usage 里没有 Claude 组")), at: now)
                    }
                case .failure(let e):
                    self.gemini.apply(.failure(e), at: now)
                    self.claude.apply(.failure(e), at: now)
                }
                self.deepseek.apply(dr, at: now)
                self.justoneapi.apply(jr, at: now)
                self.networkInFlight = false
                self.onChange?()
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let store = Store()
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 新图标 macOS 默认排在最左边，菜单栏一挤（尤其刘海屏）就被挤出去看不见。
        // 给图标起固定名字，第一次启动时放到靠右的位置（值是离屏幕右边的点数）；
        // 之后用户按住 ⌘ 拖到哪，系统就按这个名字记住哪。做法同 Ice、jcode。
        let autosave = "TokenMonitor"
        let positionKey = "NSStatusItem Preferred Position \(autosave)"
        if UserDefaults.standard.object(forKey: positionKey) == nil {
            UserDefaults.standard.set(200, forKey: positionKey)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = autosave
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: "chart.bar.fill", accessibilityDescription: "AI 额度")
            img?.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading
        }
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        store.onChange = { [weak self] in self?.render() }
        render()
        store.refreshLocal()
        store.refreshNetwork(force: true)
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.store.refreshLocal()
                self?.store.refreshNetwork(force: false)
            }
        }
        RunLoop.main.add(t, forMode: .common)   // 菜单打开时也照常刷新
        timer = t

        // 验收用：`open TokenMonitor.app --args --show-menu` 启动 10 秒后自己弹出菜单、8 秒后收起，方便截图。
        // 只操作自己的菜单，不需要辅助功能权限。
        if CommandLine.arguments.contains("--show-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, let button = self.statusItem.button else { return }
                // popUp 会一直等菜单关闭才返回，主队列上排的任务轮不到；
                // 用加在 .common 模式的 Timer，菜单打开期间（eventTracking 模式）也会触发
                let close = Timer(timeInterval: 8, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.menu.cancelTracking() }
                }
                RunLoop.main.add(close, forMode: .common)
                self.menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 6), in: button)
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        store.refreshLocal()
        store.refreshNetwork(force: false)
    }

    // MARK: 画界面

    func render() {
        renderTitle()
        renderMenu()
    }

    func renderTitle() {
        guard let button = statusItem?.button else { return }
        let size = NSFont.menuBarFont(ofSize: 0).pointSize
        let s = NSMutableAttributedString()
        for part in Format.title(claude: store.claude, codex: store.codex, gemini: store.gemini) {
            let weight: NSFont.Weight = part.level == .low ? .bold : .regular
            s.append(NSAttributedString(string: part.text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)]))
        }
        button.attributedTitle = s
        button.toolTip = "5 小时剩余：C = Claude，X = Codex，G = Gemini（加粗 = 剩不到 20%）"
    }

    private func paragraph(_ tabs: [CGFloat]) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.tabStops = tabs.map { NSTextTab(textAlignment: .left, location: $0) }
        return p
    }

    private func infoItem(_ text: String, tabs: [CGFloat] = [], secondary: Bool = false, bold: Bool = false, indent: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        let size = secondary ? NSFont.smallSystemFontSize : NSFont.systemFontSize
        let font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph(tabs)]
        if secondary { attrs[.foregroundColor] = NSColor.secondaryLabelColor }
        item.attributedTitle = NSAttributedString(string: text, attributes: attrs)
        item.indentationLevel = indent
        item.isEnabled = true
        return item
    }

    /// 一家的标题行：名字加粗，说明（数据旧、出错）用小号灰字跟在同一行后面。
    private func headerItem(_ name: String, note: String?) -> NSMenuItem {
        let item = infoItem(name, bold: true)
        guard let note else { return item }
        let s = NSMutableAttributedString(attributedString: item.attributedTitle!)
        s.append(NSAttributedString(string: "  " + note, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        item.attributedTitle = s
        return item
    }

    private func balanceItem(name: String, state: BalanceState, tabs: [CGFloat], now: Date) -> NSMenuItem {
        let row = Format.balanceRow(name: name, state: state, now: now)
        let item = infoItem(row.primary, tabs: tabs, secondary: row.isPending, indent: 1)
        guard let note = row.note else { return item }
        let s = NSMutableAttributedString(attributedString: item.attributedTitle!)
        let prefix = row.primary.hasSuffix("\t") ? "" : "  "
        s.append(NSAttributedString(string: prefix + note, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph(tabs),
        ]))
        item.attributedTitle = s
        return item
    }

    func renderMenu() {
        menu.removeAllItems()
        let now = Date()
        let windowTabs: [CGFloat] = [96, 170]
        for (name, s) in [("Claude", store.claude), ("Codex", store.codex), ("Gemini", store.gemini)] {
            menu.addItem(headerItem(name, note: Format.note(name: name, state: s, now: now)))
            if let q = s.quota {
                for w in [q.fiveHour, q.weekly].compactMap({ $0 }) + q.extras {
                    menu.addItem(infoItem(Format.windowLine(w, now: now), tabs: windowTabs, indent: 1))
                }
            } else if s.error == nil {
                menu.addItem(infoItem("读取中…", secondary: true, indent: 1))
            }
        }
        menu.addItem(.separator())
        menu.addItem(infoItem("API 余额", bold: true))
        for (name, s) in [("DeepSeek", store.deepseek), ("JustOneAPI", store.justoneapi)] {
            menu.addItem(balanceItem(name: name, state: s, tabs: [96], now: now))
        }
        menu.addItem(.separator())
        if let running = store.running {
            menu.addItem(infoItem("正在跑 (\(running.count))", bold: true))
            if running.isEmpty {
                menu.addItem(infoItem("没有正在跑的", secondary: true, indent: 1))
            }
            for item in running {
                menu.addItem(infoItem(Format.runningLine(item, now: now), tabs: [76], indent: 1))
            }
        } else {
            menu.addItem(infoItem("正在读取运行中的会话…", secondary: true))
        }
        menu.addItem(.separator())
        let refresh = NSMenuItem(title: "立即刷新", action: #selector(refreshNow), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        let login = NSMenuItem(title: "开机启动", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        let quit = NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc func refreshNow() {
        store.refreshLocal()
        store.refreshNetwork(force: true)
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let a = NSAlert()
            a.messageText = "开机启动设置失败"
            a.informativeText = describe(error)
            a.runModal()
        }
        renderMenu()
    }
}

@main
enum Main {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--dump") {
            dump()
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    /// 不开界面，把菜单内容打印成文字（验收对照用）。
    static func dump() {
        let now = Date()
        var claude = ProviderState(), codex = ProviderState(), gemini = ProviderState()
        var deepseek = BalanceState(), justoneapi = BalanceState()
        codex.apply(Result { try Codex.read(now: now) }, at: now)
        let agyResult = Result { try Gemini.fetchAll(now: now) }
        switch agyResult {
        case .success(let u):
            gemini.apply(.success(u.gemini), at: now)
            if let c = u.claude {
                claude.apply(.success(c), at: now)
            } else {
                claude.apply(.failure(QuotaError.message("agy usage 里没有 Claude 组")), at: now)
            }
        case .failure(let e):
            gemini.apply(.failure(e), at: now)
            claude.apply(.failure(e), at: now)
        }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var dr: Result<ProviderBalance, Error> = .failure(QuotaError.message("未完成"))
        nonisolated(unsafe) var jr: Result<ProviderBalance, Error> = .failure(QuotaError.message("未完成"))
        Task.detached {
            async let d = capture { try await DeepSeek.fetch(now: now) }
            async let j = capture { try await JustOneAPI.fetch(now: now) }
            (dr, jr) = await (d, j)
            sem.signal()
        }
        sem.wait()
        deepseek.apply(dr, at: now)
        justoneapi.apply(jr, at: now)
        print(Format.dump(claude: claude, codex: codex, gemini: gemini, deepseek: deepseek, justoneapi: justoneapi, running: Running.all(), now: now), terminator: "")
    }
}
