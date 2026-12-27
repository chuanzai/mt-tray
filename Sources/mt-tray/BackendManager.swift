import Foundation
import Darwin

enum BackendState: Equatable {
    case stopped
    case loading
    case ready
    case error(String)

    var label: String {
        switch self {
        case .stopped: return "空闲（模型未加载）"
        case .loading: return "模型加载中…"
        case .ready: return "已加载"
        case .error(let msg): return "错误：\(msg)"
        }
    }
}

/// 后端模型进程（mlx_lm.server）的生命周期管理：
/// 按需拉起、健康轮询、意外退出检测、闲置自动卸载、启动时收养存活进程。
final class BackendManager {

    // MARK: - 对外状态

    private(set) var state: BackendState = .stopped {
        didSet {
            guard state != oldValue else { return }
            let snapshot = state
            DispatchQueue.main.async { [weak self] in
                self?.onStateChange?(snapshot)
            }
        }
    }
    var onStateChange: ((BackendState) -> Void)?

    var config: Config
    private var idleMinutes: Int
    private var autoMode: Bool

    private let queue = DispatchQueue(label: "mt-tray.backend")
    private var process: Process?
    private var adoptedPid: pid_t?
    private var canKill = false
    private var waiters: [(Bool, String?) -> Void] = []
    private var healthMonitor: DispatchSourceTimer?
    private var watchdog: DispatchSourceTimer?
    private var pollCount = 0

    private let lock = NSLock()
    private var _lastRequestAt = Date()

    var lastRequestAt: Date {
        lock.lock(); defer { lock.unlock() }
        return _lastRequestAt
    }

    func noteRequest() {
        lock.lock(); _lastRequestAt = Date(); lock.unlock()
    }

    init(config: Config) {
        self.config = config
        self.idleMinutes = config.idleMinutes
        self.autoMode = config.autoMode
        startWatchdog()
    }

    func setIdleMinutes(_ minutes: Int) { queue.async { self.idleMinutes = minutes } }
    func setAutoMode(_ on: Bool) { queue.async { self.autoMode = on } }

    /// 热应用配置变更：模型路径/命令/参数/端口有变且后端在运行时，重启后端
    func reconfigure(_ c: Config) {
        queue.async {
            let old = self.config
            self.config = c
            let needsRestart =
                old.expandedModelPath != c.expandedModelPath
                || old.expandedBackendCommand != c.expandedBackendCommand
                || old.backendArgs != c.backendArgs
                || old.backendPort != c.backendPort
            guard needsRestart else { return }
            print("[mt-tray] 模型配置变更，重启后端以应用")
            self.performStop()
            if c.autoMode {
                self.beginStart(waiter: { _, _ in })
            }
        }
    }

    // MARK: - 对外 API

    /// 确保后端就绪。代理转发前调用；loading 期间的并发请求挂到同一批 waiter。
    func ensureReady(_ completion: @escaping (Bool, String?) -> Void) {
        queue.async {
            switch self.state {
            case .ready:
                completion(true, nil)
            case .loading:
                self.waiters.append(completion)
            case .stopped, .error:
                guard self.autoMode else {
                    completion(false, "自动按需加载已关闭，请通过菜单栏「启动服务」手动加载")
                    return
                }
                self.beginStart(waiter: completion)
            }
        }
    }

    /// 菜单栏「启动服务」：无视 autoMode 立即加载
    func startManual(_ completion: @escaping (Bool, String?) -> Void) {
        queue.async {
            switch self.state {
            case .ready:
                completion(true, nil)
            case .loading:
                self.waiters.append(completion)
            case .stopped, .error:
                self.beginStart(waiter: completion)
            }
        }
    }

    func stop() {
        queue.async { self.performStop() }
    }

    /// 退出/收到信号时的阻塞式停止（最多等 8 秒）
    func stopBlocking() {
        let sem = DispatchSemaphore(value: 0)
        queue.async {
            self.performStop()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 8)
    }

    /// 启动时探测：若后端端口已有健康服务（如应用崩溃后残留），收养它
    func adoptIfPresent() {
        queue.async {
            self.healthCheck { ok in
                self.queue.async {
                    guard ok, self.state == .stopped else { return }
                    var pid: pid_t? = self.readPidFile()
                    if let p = pid, kill(p, 0) != 0 { pid = nil }
                    if pid == nil { pid = self.findPidViaLsof() }
                    if let pid, kill(pid, 0) == 0 {
                        self.adoptedPid = pid
                        self.canKill = true
                        print("[mt-tray] 收养已存在的后端进程 pid=\(pid)")
                    } else {
                        self.adoptedPid = nil
                        self.canKill = false
                        print("[mt-tray] 端口 \(self.config.backendPort) 上有外部后端服务（本应用无法管理其生命周期）")
                    }
                    self.state = .ready
                    self.setLastRequest()
                    self.startHealthMonitor()
                }
            }
        }
    }

    /// 抓取后端进程内存（MB），供菜单栏状态显示
    func fetchMemoryMB(_ completion: @escaping (Int?) -> Void) {
        queue.async {
            var pid: pid_t?
            if let p = self.process, p.isRunning {
                pid = p.processIdentifier
            } else if let a = self.adoptedPid {
                pid = a
            }
            guard let pid else {
                DispatchQueue.global().async { completion(nil) }
                return
            }
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/ps")
                p.arguments = ["-o", "rss=", "-p", String(pid)]
                let pipe = Pipe()
                p.standardOutput = pipe
                do { try p.run() } catch {
                    completion(nil)
                    return
                }
                p.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                completion(Int(text).map { $0 / 1024 })
            }
        }
    }

    // MARK: - 启动 / 停止

    private func beginStart(waiter: @escaping (Bool, String?) -> Void) {
        waiters.append(waiter)
        state = .loading
        pollCount = 0

        guard FileManager.default.fileExists(atPath: config.expandedBackendCommand) else {
            state = .error("后端命令不存在")
            failWaiters(false, "后端命令不存在: \(config.backendCommand)")
            return
        }
        guard FileManager.default.fileExists(atPath: config.expandedModelPath) else {
            state = .error("模型目录不存在")
            failWaiters(false, "模型目录不存在: \(config.modelPath)")
            return
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: config.expandedBackendCommand)
        // 默认参数 + 用户自定义附加参数（设置窗口 → 附加启动参数）
        p.arguments = ["--model", config.expandedModelPath,
                       "--host", "127.0.0.1",
                       "--port", String(config.backendPort),
                       "--log-level", "INFO"] + config.backendArgs
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_OFFLINE"] = "1"
        let localBin = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin").path
        env["PATH"] = localBin + ":" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        p.environment = env
        if let fh = openBackendLog() {
            p.standardOutput = fh
            p.standardError = fh
        }
        p.terminationHandler = { [weak self] proc in
            self?.queue.async {
                guard let self else { return }
                // 主动停止已把状态置为 stopped，这里只处理意外退出
                guard self.state == .loading || self.state == .ready else { return }
                self.process = nil
                self.canKill = false
                self.stopHealthMonitor()
                self.removePidFile()
                self.state = .error("后端进程意外退出（码 \(proc.terminationStatus)），下次请求将重试")
                self.failWaiters(false, "后端进程意外退出")
                print("[mt-tray] 后端进程意外退出，terminationStatus=\(proc.terminationStatus)")
            }
        }
        do {
            try p.run()
        } catch {
            state = .error("后端启动失败")
            failWaiters(false, "后端启动失败: \(error.localizedDescription)")
            return
        }
        process = p
        canKill = true
        writePidFile(p.processIdentifier)
        print("[mt-tray] 已拉起后端 pid=\(p.processIdentifier)，等待模型就绪…")
        startPolling()
    }

    private func startPolling() {
        queue.asyncAfter(deadline: .now() + 0.5) {
            guard self.state == .loading else { return }
            self.healthCheck { ok in
                self.queue.async {
                    guard self.state == .loading else { return }
                    if ok {
                        self.state = .ready
                        self.setLastRequest()
                        self.startHealthMonitor()
                        let ws = self.waiters
                        self.waiters.removeAll()
                        ws.forEach { $0(true, nil) }
                        print("[mt-tray] 后端就绪，放行 \(ws.count) 个等待中的请求")
                    } else if self.pollCount >= 120 {
                        // 60 秒超时：杀掉可能卡住的进程，避免它占着端口让下次启动失败
                        self.state = .error("模型加载超时（60 秒）")
                        self.failWaiters(false, "模型加载超时，请查看后端日志 ~/Library/Logs/mt-tray-backend.log")
                        self.killBackend()
                        print("[mt-tray] 模型加载超时，已清理后端进程")
                    } else {
                        self.pollCount += 1
                        self.startPolling()
                    }
                }
            }
        }
    }

    private func performStop() {
        stopHealthMonitor()
        removePidFile()
        failWaiters(false, "服务已停止")
        state = .stopped
        killBackend()
    }

    private func killBackend() {
        if let p = process {
            process = nil
            if p.isRunning {
                p.terminate()
                let deadline = Date().addingTimeInterval(5)
                while p.isRunning && Date() < deadline { usleep(100_000) }
                if p.isRunning {
                    print("[mt-tray] 后端未优雅退出，SIGKILL")
                    kill(p.processIdentifier, SIGKILL)
                }
            }
        } else if let pid = adoptedPid, canKill {
            kill(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(5)
            while kill(pid, 0) == 0 && Date() < deadline { usleep(100_000) }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
            adoptedPid = nil
        }
        canKill = false
    }

    private func failWaiters(_ ok: Bool, _ msg: String?) {
        let ws = waiters
        waiters.removeAll()
        ws.forEach { $0(ok, msg) }
    }

    // MARK: - 监控

    private func startHealthMonitor() {
        stopHealthMonitor()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self, self.state == .ready else { return }
            let alive: Bool
            if let p = self.process {
                alive = p.isRunning
            } else if let pid = self.adoptedPid {
                alive = kill(pid, 0) == 0
            } else {
                alive = true // 外部服务，不探测
            }
            if !alive {
                self.process = nil
                self.removePidFile()
                self.state = .error("后端进程已退出，下次请求将自动重启")
                print("[mt-tray] 健康监控：后端进程已不存在")
            }
        }
        t.resume()
        healthMonitor = t
    }

    private func stopHealthMonitor() {
        healthMonitor?.cancel()
        healthMonitor = nil
    }

    /// 闲置看门狗：ready 状态且超过 idleMinutes 无请求 → 卸载模型
    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.state == .ready, self.canKill else { return }
            let idle = Date().timeIntervalSince(self.lastRequestAt)
            if idle >= Double(self.idleMinutes * 60) {
                print("[mt-tray] 闲置 \(Int(idle / 60)) 分钟无请求，自动卸载模型")
                self.performStop()
            }
        }
        t.resume()
        watchdog = t
    }

    // MARK: - 工具

    private func healthCheck(_ completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: "http://127.0.0.1:\(config.backendPort)/v1/models") else {
            completion(false)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: cfg)
        session.dataTask(with: request) { _, response, _ in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            session.finishTasksAndInvalidate()
            completion(ok)
        }.resume()
    }

    private func setLastRequest() {
        lock.lock(); _lastRequestAt = Date(); lock.unlock()
    }

    private func openBackendLog() -> FileHandle? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/mt-tray-backend.log")
        if !FileManager.default.createFile(atPath: url.path, contents: nil) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                return nil // 打不开就继承父进程输出（容忍沙箱环境）
            }
        }
        guard let fh = try? FileHandle(forWritingTo: url) else { return nil }
        fh.seekToEndOfFile()
        return fh
    }

    private func writePidFile(_ pid: pid_t) {
        try? "\(pid)".write(toFile: config.pidfilePath, atomically: true, encoding: .utf8)
    }

    private func readPidFile() -> pid_t? {
        guard let s = try? String(contentsOfFile: config.pidfilePath, encoding: .utf8) else {
            return nil
        }
        guard let n = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)), n > 0 else { return nil }
        return pid_t(n)
    }

    private func removePidFile() {
        try? FileManager.default.removeItem(atPath: config.pidfilePath)
    }

    private func findPidViaLsof() -> pid_t? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-ti", "tcp:\(config.backendPort)"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let s = String(data: data, encoding: .utf8) else { return nil }
        guard let n = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)), n > 0 else { return nil }
        return pid_t(n)
    }
}
