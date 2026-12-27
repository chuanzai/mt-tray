import AppKit
import Foundation
import Darwin

// mt-tray — 翻译模型按需加载/闲置卸载 菜单栏管理应用
// 代理监听 listenPort（默认 1234，沉浸式翻译插件指向这里），
// 有请求时自动拉起 mlx_lm.server（内部端口 backendPort），闲置超时自动卸载。

// 无缓冲输出：重定向到日志文件时 print 也能实时落盘
setbuf(stdout, nil)

// ── 信号处理：sigwait 方案 ──
// 实测本环境中 DispatchSource 信号源不生效（handler 永不被调用，信号按默认
// disposition 直接终止进程，后端模型进程会变成孤儿），故采用传统方案：
// 主线程屏蔽相关信号，专用线程 sigwait 收取后做清理；处理逻辑运行在普通
// 线程上下文，可安全调用 Swift 运行时。线程启动前收到的信号会保持 pending，
// 不会丢失。
// 屏蔽必须发生在 AppKit 初始化、其他线程创建之前，后续线程才会继承屏蔽掩码。
var signalMask = sigset_t()
sigemptyset(&signalMask)
sigaddset(&signalMask, SIGTERM)
sigaddset(&signalMask, SIGINT)
sigaddset(&signalMask, SIGHUP)
sigprocmask(SIG_BLOCK, &signalMask, nil)

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let config = Config.load()
let backend = BackendManager(config: config)
let proxy = ProxyServer(config: config, backend: backend)
let tray = TrayController(config: config, backend: backend, proxy: proxy)

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let config: Config
    /// 依赖缺失提示中「打开设置」按钮的回调
    var onOpenSettings: (() -> Void)?

    init(config: Config) {
        self.config = config
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        print("[mt-tray] 启动 · 监听端口 \(config.listenPort) · 后端端口 \(config.backendPort)")
        print("[mt-tray] 模型: \(config.expandedModelPath)")
        print("[mt-tray] 闲置卸载: \(config.idleMinutes) 分钟 · 自动按需加载: \(config.autoMode)")
        backend.adoptIfPresent()
        proxy.start()
        // 首次启动依赖检查：后端命令或模型目录缺失时弹窗引导（发布给他人时必需）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.checkDependencies()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        backend.stopBlocking()
    }

    private func checkDependencies() {
        let fm = FileManager.default
        var missing: [String] = []
        if !fm.fileExists(atPath: config.expandedBackendCommand) {
            missing.append("· 后端命令不存在：\(config.backendCommand)")
        }
        if !fm.fileExists(atPath: config.expandedModelPath) {
            missing.append("· 模型目录不存在：\(config.modelPath)")
        }
        guard !missing.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "翻译后端未就绪"
        alert.informativeText = missing.joined(separator: "\n")
            + "\n\n请完成以下步骤：\n"
            + "1. 安装推理后端：uv tool install mlx-lm（或 pipx install mlx-lm）\n"
            + "2. 下载一个翻译模型（MLX 量化版）到本机\n"
            + "3. 菜单栏 → 设置… 配置模型路径与后端命令"
        alert.addButton(withTitle: "打开设置")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            onOpenSettings?()
        }
    }
}

let appDelegate = AppDelegate(config: config)
appDelegate.onOpenSettings = { tray.openSettings() }
app.delegate = appDelegate

// launchctl bootout / Ctrl-C 等：先清理后端模型进程再退出，避免孤儿。
// 顶层 let 持有线程对象，保证程序生命周期内不被释放。
let signalThread = Thread {
    var sig: Int32 = 0
    while true {
        let rc = withUnsafePointer(to: &signalMask) { sigwait($0, &sig) }
        guard rc == 0 else {
            usleep(100_000)
            continue
        }
        print("[mt-tray] 收到信号 \(sig)，清理后端进程…")
        backend.stopBlocking()
        print("[mt-tray] 清理完成，退出")
        exit(0)
    }
}
signalThread.start()

app.run()
