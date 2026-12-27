# mt-tray

macOS 菜单栏工具：本地翻译模型**按需加载 / 闲置卸载**。

本地跑翻译模型（如用 [mlx-lm](https://github.com/Blaizzy/mlx-lm) 跑的 Hy-MT2）时，模型通常常驻占用数 GB 内存。mt-tray 在模型服务前面加了一层 OpenAI 兼容代理：

- **按需加载** —— 第一次翻译请求时自动拉起后端模型服务
- **闲置卸载** —— 空闲 N 分钟后自动卸载模型，释放内存
- **菜单栏管理** —— 状态、启停、闲置阈值、设置，都在菜单栏图标里
- **翻译动画** —— 翻译进行中图标闪烁提示，开销可忽略

```
沉浸式翻译插件（或任何 OpenAI 兼容客户端）
   │  http://127.0.0.1:1234/v1/chat/completions
   ▼
mt-tray  （菜单栏常驻，监听 1234，默认仅回环）
   │  转发到 127.0.0.1:1235
   ▼
mlx_lm.server  （自动启停；Hy-MT2 等 MLX 模型）
```

## 系统要求

- **Apple Silicon** Mac（MLX 仅支持 M 系列芯片）
- macOS 13 及以上
- [mlx-lm](https://github.com/Blaizzy/mlx-lm) 推理后端：`uv tool install mlx-lm` 或 `pipx install mlx-lm`
- 一个已下载到本地的翻译模型（任意 MLX 量化版，如 Hy-MT2、Qwen3）

## 安装

### 方式一：下载 releases 包（推荐）

1. 下载 `mt-tray-<版本>.zip` 并解压
2. 把 `mt-tray.app` 拖进「应用程序」文件夹，打开它
3. 首次启动若缺依赖会弹窗引导（装 mlx-lm → 下载模型 → 设置里填路径）
4. 菜单栏图标 → **设置…** 配置模型路径 / 后端命令
5. （可选）菜单栏图标 → **开机自启**

> 发布包为 ad-hoc 签名（未经 Apple 公证）。首次打开若被 Gatekeeper 拦截：
> 右键点 app → 打开，或到「系统设置 → 隐私与安全性」里点允许。

### 方式二：从源码构建

```bash
git clone git@github.com:chuanzai/mt-tray.git
cd mt-tray
swift build -c release
.build/release/mt-tray          # 前台运行，Ctrl+C 停止
```

想开机自启见下面「开机自启」一节。

## 使用

### 菜单栏图标

| 项 | 说明 |
|---|---|
| 状态行 | 后端状态（未加载/加载中/已加载/错误）、是否翻译中、模型内存占用 |
| 启动服务（加载模型） | 手动加载模型 |
| 停止服务（卸载模型） | 手动卸载模型、释放内存 |
| 自动按需加载 | 关闭后收到请求不再自动拉起模型（返回 503） |
| 闲置自动卸载 | 5 / 10 / 30 / 60 分钟 |
| 开机自启 | 仅 .app 形态显示（SMAppService） |
| 设置… | 打开设置窗口 |
| 查看日志 | 打开应用日志 |
| 退出 | 退出（会连带卸载模型） |

翻译请求进行中时图标在 translate ⇄ globe 间交替（约 3 次/秒），tooltip 显示「翻译中…」。动画计时器仅在有请求期间运行，空闲时零开销。

### 设置窗口

菜单「设置…」打开，保存后**热生效**（无需重启应用）：

| 字段 | 说明 | 生效方式 |
|---|---|---|
| 监听端口 | 代理对外端口，默认 1234 | 立即重建监听器 |
| 允许局域网访问 | 开启后代理监听 0.0.0.0 | 同上 |
| 模型目录路径 | 翻译模型所在目录 | 后端在运行则自动重启加载 |
| 后端命令 | mlx_lm.server 路径 | 同上 |
| 附加启动参数 | 空格分隔，追加在默认参数后 | 同上 |

**安全说明**：这是一个**无鉴权**的 OpenAI 兼容代理。默认只监听 127.0.0.1；开启局域网访问前请确认网络可信。后端模型服务始终只监听 127.0.0.1，局域网流量一律经过代理。

### 沉浸式翻译插件

- 接口：`http://127.0.0.1:1234/v1/chat/completions`（OpenAI 兼容）
- 模型名：**随便填** —— 代理会自动改写成你配置的本地模型路径
- 开了局域网访问的话，地址可换成本机的局域网 IP

## 配置

配置文件 `~/.config/mt-tray/config.json`（环境变量 `MT_TRAY_CONFIG` 可覆盖路径，测试用）：

| 字段 | 默认值 | 说明 |
|---|---|---|
| listenPort | 1234 | 代理监听端口 |
| backendPort | 1235 | 后端模型服务内部端口 |
| modelPath | ~/Documents/Models/mlx-community/Hy-MT2-1.8B-4bit | 模型目录（支持 ~） |
| backendCommand | ~/.local/bin/mlx_lm.server | 后端命令（支持 ~） |
| idleMinutes | 10 | 闲置卸载阈值（分钟） |
| autoMode | true | 自动按需加载 |
| lanAccess | false | 允许局域网访问 |
| backendArgs | [] | 追加的后端启动参数 |

## 开机自启

- **.app 形态**：菜单栏 → 「开机自启」一键开关（需 app 在「应用程序」里）
- **源码 / 裸二进制形态**：用 LaunchAgent 模板 `packaging/com.chuanzai.mt-tray.plist`：

```bash
mkdir -p ~/Library/LaunchAgents
sed -e "s|__MT_TRAY__|$PWD/.build/release/mt-tray|" -e "s|__HOME__|$HOME|g" \
  packaging/com.chuanzai.mt-tray.plist > ~/Library/LaunchAgents/com.chuanzai.mt-tray.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.chuanzai.mt-tray.plist
```

LaunchAgent 形态的服务管理：

```bash
launchctl print gui/$(id -u)/com.chuanzai.mt-tray | head   # 查看状态
launchctl kill TERM gui/$(id -u)/com.chuanzai.mt-tray      # 停止（连带卸载模型）
launchctl kickstart gui/$(id -u)/com.chuanzai.mt-tray      # 启动
launchctl bootout gui/$(id -u)/com.chuanzai.mt-tray        # 取消自启
```

## 发布打包

```bash
./build_release.sh            # 产物 dist/mt-tray-<版本>.zip（含 ad-hoc 签名的 mt-tray.app）
./build_release.sh 1.2.0      # 指定版本号
```

脚本流程：`swift build` → 生成 .app（Info.plist + 图标 + ad-hoc 签名）→ ditto 压缩。
图标由 `tools/make-icon.swift` 渲染 SF Symbol 生成。

## 开发

```bash
swift build -c release                                # 构建
MT_TRAY_CONFIG=$PWD/test-config.example.json \
  .build/release/mt-tray                              # 测试实例（端口 12340/12350、闲置 1 分钟）
```

源码结构：

```
Sources/mt-tray/
  main.swift            入口 + 信号处理（sigwait）+ 首次启动依赖检查
  Config.swift          配置读写（兼容缺少新字段的旧文件）
  ProxyServer.swift     HTTP 代理：转发 / 模型名改写 / SSE 流式 / 活动计数
  BackendManager.swift  后端进程生命周期：启停 / 收养 / 健康检查 / 闲置看门狗
  TrayController.swift  菜单栏 UI + 设置窗口 + 翻译动画
  SettingsWindow.swift  SwiftUI 设置界面
```

技术笔记：

- 信号处理用 `sigprocmask` 屏蔽 + 专用线程 `sigwait` 收取。DispatchSource
  信号源在部分环境下不生效（handler 永不被调用、信号走默认 disposition），
  sigwait 方案实测可靠，且能保证退出前清理后端子进程、不留孤儿。
- 代理默认只监听回环地址；模型名改写在 `ProxyServer.rewriteModelInRequest`。
- 后端进程收养 / 清理用 `lsof` 按端口探测，避免误杀其他进程。

## 排查

- **首个请求慢**：模型正在加载（数秒到数十秒，视文件缓存热度），之后很快
- **返回 503**：后端启动中，或「自动按需加载」被关掉了
- **模型加载失败**：看 `~/Library/Logs/mt-tray.log` 与 `~/Library/Logs/mt-tray-backend.log`
- **端口被占**：应用日志会提示绑定失败；`lsof -i tcp:1234` 查占用者
- **中文裸输入无翻译指令**：模型可能给对话式回复而非译文，属模型自身行为，插件正常使用时不受影响

## 开源协议

[MIT](LICENSE)

## 致谢

- [mlx-lm](https://github.com/Blaizzy/mlx-lm) —— MLX 推理后端
- [沉浸式翻译](https://immersivetranslate.com/) —— 主要使用场景