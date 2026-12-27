import SwiftUI
import AppKit

/// 设置窗口的数据快照（全部为字符串/布尔，校验收尾在 TrayController.applySettings）
struct SettingsPayload {
    var listenPort: String
    var lanAccess: Bool
    var modelPath: String
    var backendCommand: String
    var backendArgs: String
}

/// mt-tray 设置界面：监听端口、局域网访问、模型路径、后端命令、附加启动参数。
/// 保存后由 TrayController 校验并热应用（端口/局域网 → 重建监听；模型相关 → 重启后端）。
struct SettingsView: View {
    @State private var payload: SettingsPayload
    private let onSave: (SettingsPayload) -> Void
    private let onCancel: () -> Void

    init(payload: SettingsPayload,
         onSave: @escaping (SettingsPayload) -> Void,
         onCancel: @escaping () -> Void) {
        _payload = State(initialValue: payload)
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        Form {
            Section("网络") {
                TextField("监听端口", text: $payload.listenPort)
                Toggle("允许局域网访问", isOn: $payload.lanAccess)
                if payload.lanAccess {
                    Label("代理将监听 0.0.0.0，局域网内其他设备可无鉴权调用本服务。仅在可信网络开启。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                Text("后端模型服务始终只监听 127.0.0.1，局域网流量一律经过本代理。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section {
                TextField("模型目录路径", text: $payload.modelPath)
                TextField("后端命令", text: $payload.backendCommand)
                TextField("附加启动参数（空格分隔）", text: $payload.backendArgs)
            } footer: {
                Text("附加参数追加在默认参数（--model/--host/--port/--log-level）之后；路径含空格时暂不支持。修改模型相关项会重启后端。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                Button("保存") { onSave(payload) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}