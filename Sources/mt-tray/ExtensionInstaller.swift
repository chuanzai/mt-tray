import AppKit

/// 安装「简译」Chrome 扩展：
/// 把扩展复制到固定目录 → 打开 Chrome 扩展页 → Finder 定位文件夹 → 路径进剪贴板。
/// Chrome 不允许外部程序静默安装未打包扩展，最后一步「加载已解压的扩展程序」
/// 需要用户在扩展页手动点一次（一次性操作）。
enum ExtensionInstaller {

    static var installDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("mt-tray/chrome-extension", isDirectory: true)
    }

    private static var markerPath: String { installDir.path + "/.installed" }

    /// 是否安装过（用于菜单标题「安装/重新安装」）
    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: markerPath)
    }

    /// 扩展源目录：优先 app 包内附带的，回退到本机已知目录（开发形态用）
    static func sourceDir() -> URL? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("extension", isDirectory: true))
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        candidates.append(home.appendingPathComponent("Documents/GitHub-Projects/mt-tray/simple-translate", isDirectory: true))
        candidates.append(home.appendingPathComponent("simple-translate", isDirectory: true))
        let fm = FileManager.default
        for c in candidates where fm.fileExists(atPath: c.appendingPathComponent("manifest.json").path) {
            return c
        }
        return nil
    }

    static func install() {
        guard let src = sourceDir() else {
            alert("找不到扩展文件",
                  "mt-tray 包内没有附带翻译扩展，本机也没找到 simple-translate 目录。\n"
                  + "发布包请在打包时确认扩展目录存在（build_release.sh 会自动拷贝）。")
            return
        }

        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: installDir.path) {
                try fm.removeItem(at: installDir)
            }
            try fm.createDirectory(at: installDir.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: src, to: installDir)
            try "installed".write(to: URL(fileURLWithPath: markerPath), atomically: true, encoding: .utf8)
        } catch {
            alert("安装失败", error.localizedDescription)
            return
        }

        openChromeExtensionsPage()
        NSWorkspace.shared.open(installDir)          // Finder 定位到扩展文件夹
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(installDir.path, forType: .string)

        alert("扩展已就位",
              "扩展已复制到：\n\(installDir.path)\n\n"
              + "Chrome 扩展页已打开，接下来请：\n"
              + "1. 打开右上角「开发者模式」\n"
              + "2. 点「加载已解压的扩展程序」\n"
              + "3. 选择 Finder 已定位好的文件夹（路径也已复制到剪贴板，可 ⌘V 粘贴）")
    }

    private static func openChromeExtensionsPage() {
        guard let url = URL(string: "chrome://extensions"),
              let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome")
        else { return }   // 没装 Chrome 就不管了，弹窗里有手动步骤
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: config) { _, error in
            if error != nil {
                // 带 URL 启动失败时，退化为只打开 Chrome
                NSWorkspace.shared.openApplication(at: chrome, configuration: config, completionHandler: nil)
            }
        }
    }

    private static func alert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}