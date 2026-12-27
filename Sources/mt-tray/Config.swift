import Foundation

/// 应用配置。存储于 ~/.config/mt-tray/config.json；
/// 环境变量 MT_TRAY_CONFIG 可覆盖路径（测试用）。
struct Config: Codable {
    var listenPort: UInt16 = 1234
    var backendPort: UInt16 = 1235
    var modelPath: String = "~/Documents/Models/mlx-community/Hy-MT2-1.8B-4bit"
    var backendCommand: String = "~/.local/bin/mlx_lm.server"
    var idleMinutes: Int = 10
    var autoMode: Bool = true
    /// 是否允许局域网访问：true 时代理绑定 0.0.0.0（默认仅回环）。
    /// 后端模型服务始终只监听 127.0.0.1，局域网流量一律经过本代理。
    var lanAccess: Bool = false
    /// 追加在默认参数后的模型启动参数（设置窗口中以空格分隔编辑）
    var backendArgs: [String] = []

    enum CodingKeys: String, CodingKey {
        case listenPort, backendPort, modelPath, backendCommand
        case idleMinutes, autoMode, lanAccess, backendArgs
    }

    init() {}

    /// 兼容缺少新字段的旧配置文件（decodeIfPresent + 默认值）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        listenPort = try c.decodeIfPresent(UInt16.self, forKey: .listenPort) ?? d.listenPort
        backendPort = try c.decodeIfPresent(UInt16.self, forKey: .backendPort) ?? d.backendPort
        modelPath = try c.decodeIfPresent(String.self, forKey: .modelPath) ?? d.modelPath
        backendCommand = try c.decodeIfPresent(String.self, forKey: .backendCommand) ?? d.backendCommand
        idleMinutes = try c.decodeIfPresent(Int.self, forKey: .idleMinutes) ?? d.idleMinutes
        autoMode = try c.decodeIfPresent(Bool.self, forKey: .autoMode) ?? d.autoMode
        lanAccess = try c.decodeIfPresent(Bool.self, forKey: .lanAccess) ?? d.lanAccess
        backendArgs = try c.decodeIfPresent([String].self, forKey: .backendArgs) ?? d.backendArgs
    }

    /// 代理绑定地址：默认仅回环，允许局域网访问时绑 0.0.0.0
    var listenHost: String { lanAccess ? "0.0.0.0" : "127.0.0.1" }

    static var configDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mt-tray", isDirectory: true)
    }

    static var defaultConfigURL: URL {
        configDirectory.appendingPathComponent("config.json")
    }

    static var configURL: URL {
        if let override = ProcessInfo.processInfo.environment["MT_TRAY_CONFIG"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return defaultConfigURL
    }

    static func load() -> Config {
        let url = configURL
        if let data = try? Data(contentsOf: url),
           let cfg = try? JSONDecoder().decode(Config.self, from: data) {
            return cfg
        }
        let cfg = Config()
        // 首次运行写入默认配置；写入失败（如沙箱）不致命，用内存默认值继续
        if url.path == defaultConfigURL.path {
            cfg.save()
        }
        return cfg
    }

    func save() {
        let url = Config.configURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 后端进程 pid 文件（与配置文件同目录）
    var pidfilePath: String {
        Config.configURL.deletingLastPathComponent()
            .appendingPathComponent("backend.pid").path
    }

    var expandedModelPath: String { (modelPath as NSString).expandingTildeInPath }
    var expandedBackendCommand: String { (backendCommand as NSString).expandingTildeInPath }
}