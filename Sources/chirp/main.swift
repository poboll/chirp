import AppKit
import Foundation
import Network

// chirp. — 报信小鸟：把「正在使用的软件」汇报给博客的菜单栏应用。
// 零依赖、纯 AppKit。对上游 ProcessReporter 的轻量化重写。

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let monitor = NWPathMonitor()
    private var recovery = NetworkRecovery()
    private var sleeping = false
    private var configValid = true
    private var active: Bool { configValid && !paused && !sleeping }
    private let backendRow = NSMenuItem()
    private let appRow = NSMenuItem()
    private let remoteRow = NSMenuItem()
    private let resultRow = NSMenuItem()
    private let pauseItem = NSMenuItem()
    private var displayedColor: NSColor?
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var statusItem: NSStatusItem!
    private var observer = Observer()
    private var reporter: Reporter!
    private var iconProvider: IconProvider!
    private var config: Config!

    private var debounceTimer: Timer?
    private var heartbeatTimer: Timer?
    private var retryTimer: Timer?
    private var retryBackoff = RetryBackoff()
    private var paused = false
    private(set) var currentApp: String?
    private(set) var remoteApp: String?
    private(set) var lastResult: String = "未上报"

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config: Config
        switch Config.loadResult() {
        case .ok(let c):
            config = c
        case .missing:
            let path = Config.writeTemplate()
            showAlert(
                "chirp. 需要配置",
                "已生成配置模板：\(path)\n请填入 endpoint 与 key 后重新打开 chirp.。"
            )
            NSApp.terminate(nil)
            return
        case .corrupted(let reason):
            showAlert(
                "chirp. 配置文件损坏",
                "\(Config.configURL.path)\n\(reason)\n\n为避免覆盖，chirp 没有修改这个文件；请修复后重开。"
            )
            NSApp.terminate(nil)
            return
        }
        self.config = config
        reporter = Reporter(config: config)
        iconProvider = IconProvider(config: config)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon(color: .systemOrange)
        buildMenu()

        observer.onAppChange = { [weak self] name in
            self?.scheduleReport(appName: name)
        }
        observer.onWake = { [weak self] in
            self?.sleeping = false
            self?.reconnect()
        }
        observer.onSleep = { [weak self] in
            guard let self, self.active else { return }
            self.sleeping = true
            self.clearPresence()
        }
        observer.start()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.recovery.restored(available: path.status == .satisfied) else { return }
            self.reconnect()
        }
        monitor.start(queue: .main)
        startHeartbeat()
        reconnect()
    }

    private func reconnect() {
        guard active else { return }
        retryBackoff.reset()
        retryTimer?.invalidate()
        debounceTimer?.invalidate()
        if let name = observer.frontmostName {
            reportNow(appName: name, force: true)
        } else {
            scheduleRetry()
        }
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        let timer = Timer(timeInterval: config.effectiveHeartbeat, repeats: true) { [weak self] _ in
            guard let self, self.active, !self.reporter.busy, self.retryTimer?.isValid != true,
                  let name = self.observer.frontmostName else { return }
            self.reportNow(appName: name, force: true)
        }
        heartbeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func scheduleRetry() {
        guard active else { return }
        retryTimer?.invalidate()
        let delay = retryBackoff.nextDelay()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.active else { return }
            self.retryTimer = nil
            guard let name = self.observer.frontmostName else { self.scheduleRetry(); return }
            self.reportNow(appName: name, force: true)
        }
        retryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.cancel()
        observer.stop()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard configValid, config?.usesCompanion == true else { return .terminateNow }
        paused = true
        debounceTimer?.invalidate()
        heartbeatTimer?.invalidate()
        var replied = false
        let finish = {
            guard !replied else { return }
            replied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        reporter.clear { _ in finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: finish)
        return .terminateLater
    }

    private func updateStatusIcon(color: NSColor) {
        statusItem.button?.toolTip = "chirp · \(config.backendName) · \(lastResult)"
        guard displayedColor != color else { return }
        displayedColor = color
        let size = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let normal = color == NSColor.systemGreen
        let symbol = NSImage(systemSymbolName: "bird.fill", accessibilityDescription: "chirp")
        let icon = normal
            ? symbol?.withSymbolConfiguration(size)
            : symbol?.withSymbolConfiguration(size.applying(NSImage.SymbolConfiguration(paletteColors: [color])))
        icon?.isTemplate = normal
        statusItem.button?.image = icon
        statusItem.button?.imageScaling = .scaleProportionallyDown
    }

    private func clearPresence() {
        retryTimer?.invalidate()
        debounceTimer?.invalidate()
        reporter.clear { [weak self] ok in
            guard let self else { return }
            self.remoteApp = nil
            self.lastResult = ok ? "已暂停" : "清除失败，将在租约到期后离线"
            self.updateStatusIcon(color: ok ? .systemOrange : .systemRed)
        }
    }

    // MARK: - 上报

    private func scheduleReport(appName: String) {
        currentApp = appName
        debounceTimer?.invalidate()
        guard active, retryTimer?.isValid != true else { return }
        let timer = Timer(
            timeInterval: config.debounceSeconds,
            repeats: false
        ) { [weak self] _ in
            guard let self, self.retryTimer?.isValid != true,
                  let latest = self.observer.frontmostName else { return }
            self.reportNow(appName: latest)
        }
        debounceTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func reportNow(appName: String, force: Bool = false) {
        guard active else { return }
        currentApp = appName
        if !force && !reporter.needsReport(appName) { return }
        let (url, base64) = iconProvider.icon(forApp: appName, bundleName: observer.frontmostBundleName, localFallback: observer.frontmostIconBase64)
        reporter.report(appName: appName, iconUrl: url, iconBase64: base64, force: force) { [weak self] ok in
            guard let self else { return }
            self.retryTimer?.invalidate()
            if ok {
                self.retryBackoff.reset()
                self.lastResult = "已上报 \(self.clock.string(from: Date()))"
                self.refreshRemoteState()
            } else {
                self.remoteApp = nil
                self.lastResult = "失败：\(self.reporter.lastError ?? "未知错误")，自动重试中"
                self.scheduleRetry()
            }
            self.updateStatusIcon(color: ok ? .systemGreen : .systemRed)
        }
    }

    private func refreshRemoteState() {
        let activeReporter = reporter
        reporter.fetchRemoteState { [weak self] name in
            guard let self, self.reporter === activeReporter, !self.paused else { return }
            self.remoteApp = name
        }
    }

    // MARK: - 菜单

    // Keep the menu stable while AppKit tracks the pointer.
    func menuNeedsUpdate(_ menu: NSMenu) {
        func update(_ row: NSMenuItem, _ text: String) {
            if row.title != text { row.title = text }
        }
        update(backendRow, "接入：\(config.backendName)")
        update(appRow, "当前应用：\(currentApp ?? "—")")
        update(remoteRow, "服务端应用：\(remoteApp ?? "—")")
        update(resultRow, "状态：\(lastResult)")
        update(pauseItem, paused ? "继续上报" : "暂停上报")
    }

    private func buildMenu() {
        let menu = NSMenu()

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let title = NSMenuItem(
            title: "chirp. 报信小鸟 v\(version)",
            action: nil,
            keyEquivalent: ""
        )
        menu.addItem(title)
        menu.delegate = self
        menu.addItem(backendRow)
        menu.addItem(.separator())
        menu.addItem(appRow)
        menu.addItem(remoteRow)
        menu.addItem(resultRow)
        menu.addItem(.separator())
        pauseItem.action = #selector(togglePause)
        pauseItem.keyEquivalent = "p"
        pauseItem.target = self
        menu.addItem(pauseItem)

        let configItem = NSMenuItem(
            title: "打开配置文件",
            action: #selector(openConfig),
            keyEquivalent: ","
        )
        configItem.target = self
        menu.addItem(configItem)

        let refreshItem = NSMenuItem(
            title: "立即刷新",
            action: #selector(refreshNow),
            keyEquivalent: "r"
        )
        refreshItem.target = self
        menu.addItem(refreshItem)
        menu.addItem(.separator())
        let helpItem = NSMenuItem(
            title: "使用说明",
            action: #selector(openHelp),
            keyEquivalent: "h"
        )
        helpItem.target = self
        menu.addItem(helpItem)
        let aboutItem = NSMenuItem(
            title: "关于 chirp.",
            action: #selector(showAbout),
            keyEquivalent: ""
        )
        aboutItem.target = self
        menu.addItem(aboutItem)
        let repoItem = NSMenuItem(
            title: "GitHub 仓库",
            action: #selector(openRepo),
            keyEquivalent: ""
        )
        repoItem.target = self
        menu.addItem(repoItem)

        let quitItem = NSMenuItem(
            title: "退出 chirp.",
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        menuNeedsUpdate(menu)
        self.statusItem.menu = menu
    }

    @objc private func togglePause() {
        guard configValid else { refreshNow(); return }
        paused.toggle()
        if paused {
            lastResult = "已暂停"
            updateStatusIcon(color: .systemOrange)
            clearPresence()
        } else {
            reconnect()
        }
    }

    @objc private func refreshNow() {
        retryTimer?.invalidate()
        retryBackoff.reset()
        debounceTimer?.invalidate()
        switch Config.loadResult() {
        case .ok(let updated):
            configValid = true
            reporter.invalidate()
            config = updated
            reporter = Reporter(config: updated)
            iconProvider = IconProvider(config: updated)
            remoteApp = nil
            startHeartbeat()
        case .missing, .corrupted:
            configValid = false
            remoteApp = nil
            heartbeatTimer?.invalidate()
            reporter.invalidate()
            lastResult = "配置无效，请修复后重新刷新"
            updateStatusIcon(color: .systemRed)
            return
        }
        if paused {
            lastResult = "已暂停"
            updateStatusIcon(color: .systemOrange)
        } else {
            reconnect()
        }
    }

    @objc private func openConfig() {
        let url = Config.configURL
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = Config.writeTemplate()
        }
        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
    }

    @objc private func openHelp() {
        NSWorkspace.shared.open(URL(string: "https://poboll.github.io/chirp/")!)
    }

    @objc private func openRepo() {
        NSWorkspace.shared.open(URL(string: "https://github.com/poboll/chirp")!)
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(
            options: [
                .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "1.0",
                .version: "",
                .credits: "报信小鸟 —— 把「正在使用的软件」实时汇报给你的博客。\n零依赖 · 纯 AppKit · MIT",
            ]
        )
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
