import AppKit
import SwiftUI
import ServiceManagement

/// 菜单栏控制器：状态图标 + 下拉菜单（状态/启停/自动模式/闲置阈值/设置/日志/退出）
/// 翻译进行中时图标交替动画 + tooltip 提示。
final class TrayController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private var config: Config
    private let backend: BackendManager
    private let proxy: ProxyServer
    private let menu = NSMenu()
    private var memoryMB: Int?
    private var memoryTimer: Timer?
    private var proxyStatusText = "代理：启动中…"
    private let baseImage: NSImage?
    private var activityImages: [NSImage] = []
    private var activityTimer: Timer?
    private var animFrame = 0
    private var activityActive = false
    private var settingsWindow: NSWindow?

    init(config: Config, backend: BackendManager, proxy: ProxyServer) {
        self.config = config
        self.backend = backend
        self.proxy = proxy
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        // 图标降级链：translate → globe → character.bubble → 文字「译」。
        // 动画帧优先用两个不同符号交替；系统缺符号时退化为单帧（tooltip 仍提示翻译中）。
        // 注意：存储属性的初始化必须在 super.init() 之前完成。
        func sym(_ name: String) -> NSImage? {
            let img = NSImage(systemSymbolName: name,
                              accessibilityDescription: "mt-tray 翻译服务")
            img?.isTemplate = true
            return img
        }
        baseImage = sym("translate") ?? sym("globe") ?? sym("character.bubble")
        if let f1 = sym("translate"), let f2 = sym("globe") {
            activityImages = [f1, f2]
        } else if let baseImage {
            activityImages = [baseImage]
        }

        super.init()

        if let button = statusItem.button {
            if let baseImage {
                button.image = baseImage
            } else {
                button.title = "译"
            }
        }
        menu.delegate = self
        statusItem.menu = menu

        backend.onStateChange = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshMemory() }
        }
        proxy.onStatusChange = { [weak self] in
            DispatchQueue.main.async {
                self?.updateProxyStatus()
                self?.updateTooltip()
            }
        }
        proxy.onActivityChange = { [weak self] active in
            DispatchQueue.main.async { self?.setActivity(active) }
        }
        updateProxyStatus()
        updateTooltip()

        memoryTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refreshMemory()
        }
        if let t = memoryTimer {
            RunLoop.main.add(t, forMode: .common)
        }
    }

    // MARK: 状态文本

    private func updateProxyStatus() {
        if let err = proxy.bindError {
            proxyStatusText = "代理：\(err)"
        } else if proxy.listening {
            proxyStatusText = "代理：监听 \(config.listenHost):\(config.listenPort)"
        } else {
            proxyStatusText = "代理：启动中…"
        }
    }

    private func statusText() -> String {
        var text = "状态：\(backend.state.label)"
        if proxy.busy { text += " · 翻译中" }
        if let mb = memoryMB { text += " · 内存 \(mb) MB" }
        return text
    }

    private func updateTooltip() {
        var tip = "mt-tray 翻译服务\n\(statusText())\n\(proxyStatusText)"
        if activityActive { tip += "\n翻译中…" }
        statusItem.button?.toolTip = tip
    }

    private func refreshMemory() {
        guard backend.state == .ready else {
            if memoryMB != nil {
                memoryMB = nil
                updateTooltip()
            }
            return
        }
        backend.fetchMemoryMB { [weak self] mb in
            DispatchQueue.main.async {
                self?.memoryMB = mb
                self?.updateTooltip()
            }
        }
    }

    // MARK: 翻译中动画

    private func setActivity(_ active: Bool) {
        activityActive = active
        guard let button = statusItem.button else { return }
        activityTimer?.invalidate()
        activityTimer = nil
        animFrame = 0
        if active && activityImages.count > 1 {
            let frames = activityImages
            let timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.animFrame = (self.animFrame + 1) % frames.count
                self.statusItem.button?.image = frames[self.animFrame]
            }
            RunLoop.main.add(timer, forMode: .common)
            activityTimer = timer
            button.image = frames[0]
        } else {
            button.image = baseImage
        }
        updateTooltip()
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild(menu)
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()

        let stateItem = NSMenuItem(title: statusText(), action: nil, keyEquivalent: "")
        stateItem.isEnabled = false
        menu.addItem(stateItem)

        let proxyItem = NSMenuItem(title: proxyStatusText, action: nil, keyEquivalent: "")
        proxyItem.isEnabled = false
        menu.addItem(proxyItem)

        menu.addItem(.separator())

        let start = NSMenuItem(title: "启动服务（加载模型）",
                               action: #selector(startService), keyEquivalent: "")
        start.target = self
        start.isEnabled = !(backend.state == .ready || backend.state == .loading)
        menu.addItem(start)

        let stop = NSMenuItem(title: "停止服务（卸载模型）",
                              action: #selector(stopService), keyEquivalent: "")
        stop.target = self
        stop.isEnabled = backend.state == .ready || backend.state == .loading
        menu.addItem(stop)

        menu.addItem(.separator())

        let auto = NSMenuItem(title: "自动按需加载", action: #selector(toggleAuto), keyEquivalent: "")
        auto.target = self
        auto.state = config.autoMode ? .on : .off
        menu.addItem(auto)

        let idleParent = NSMenuItem(title: "闲置自动卸载", action: nil, keyEquivalent: "")
        let idleMenu = NSMenu()
        for minutes in [5, 10, 30, 60] {
            let item = NSMenuItem(title: "\(minutes) 分钟",
                                  action: #selector(setIdle(_:)), keyEquivalent: "")
            item.target = self
            item.tag = minutes
            item.state = (config.idleMinutes == minutes) ? .on : .off
            idleMenu.addItem(item)
        }
        idleParent.submenu = idleMenu
        menu.addItem(idleParent)

        menu.addItem(.separator())

        // 开机自启（SMAppService）仅在 .app bundle 形态下可用；
        // 裸二进制（LaunchAgent 方式）时隐藏，避免误导。
        if Bundle.main.bundleIdentifier != nil {
            let login = NSMenuItem(title: "开机自启",
                                   action: #selector(toggleLoginItem), keyEquivalent: "")
            login.target = self
            login.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
            menu.addItem(login)
        }

        let settings = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let logs = NSMenuItem(title: "查看日志", action: #selector(openLogs), keyEquivalent: "")
        logs.target = self
        menu.addItem(logs)

        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    // MARK: 动作

    @objc private func startService() {
        backend.startManual { _, msg in
            if let msg { print("[mt-tray] 手动启动失败: \(msg)") }
        }
    }

    @objc private func stopService() {
        backend.stop()
    }

    @objc private func toggleAuto() {
        config.autoMode.toggle()
        config.save()
        backend.setAutoMode(config.autoMode)
    }

    @objc private func setIdle(_ sender: NSMenuItem) {
        config.idleMinutes = sender.tag
        config.save()
        backend.setIdleMinutes(sender.tag)
    }

    // MARK: 设置窗口

    @objc func openSettings() {
        let payload = SettingsPayload(
            listenPort: String(config.listenPort),
            lanAccess: config.lanAccess,
            modelPath: config.modelPath,
            backendCommand: config.backendCommand,
            backendArgs: config.backendArgs.joined(separator: " "))
        let hosting = NSHostingView(rootView: SettingsView(
            payload: payload,
            onSave: { [weak self] p in self?.applySettings(p) },
            onCancel: { [weak self] in self?.settingsWindow = nil }))
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 120),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "mt-tray 设置"
        win.contentView = hosting
        win.setContentSize(hosting.fittingSize)
        win.isReleasedWhenClosed = false
        win.center()
        settingsWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func applySettings(_ p: SettingsPayload) {
        let portText = p.listenPort.trimmingCharacters(in: .whitespaces)
        guard let port = UInt16(portText), port >= 1 else {
            showAlert("监听端口无效", "请输入 1–65535 之间的数字。")
            return
        }
        let modelPath = p.modelPath.trimmingCharacters(in: .whitespaces)
        let command = p.backendCommand.trimmingCharacters(in: .whitespaces)
        guard !modelPath.isEmpty else {
            showAlert("模型路径为空", "请输入翻译模型所在的目录路径。")
            return
        }
        guard !command.isEmpty else {
            showAlert("后端命令为空", "请输入 mlx_lm.server（或同类后端）的路径。")
            return
        }
        var newConfig = config
        newConfig.listenPort = port
        newConfig.lanAccess = p.lanAccess
        newConfig.modelPath = modelPath
        newConfig.backendCommand = command
        newConfig.backendArgs = p.backendArgs
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
        config = newConfig
        config.save()
        proxy.reconfigure(newConfig)
        backend.reconfigure(newConfig)
        settingsWindow?.close()
        settingsWindow = nil
        updateProxyStatus()
        updateTooltip()
        print("[mt-tray] 设置已保存：监听 \(newConfig.listenHost):\(newConfig.listenPort)，"
            + "局域网访问\(newConfig.lanAccess ? "开" : "关")，附加参数 \(newConfig.backendArgs)")
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        if let win = settingsWindow {
            alert.beginSheetModal(for: win, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }

    @objc private func openLogs() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let url = home.appendingPathComponent("Library/Logs/mt-tray.log")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(home.appendingPathComponent(".config/mt-tray"))
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                print("[mt-tray] 已取消开机自启")
            } else {
                try SMAppService.mainApp.register()
                print("[mt-tray] 已开启开机自启")
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "设置开机自启失败"
            alert.informativeText = error.localizedDescription
                + "\n\n请确认 mt-tray.app 已拖入「应用程序」文件夹后再试。"
            alert.alertStyle = .warning
            alert.runModal()
        }
    }
}