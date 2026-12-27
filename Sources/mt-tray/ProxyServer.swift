import Foundation
import Network

/// HTTP 代理：监听 listenPort（沉浸式翻译指向这里），
/// 收到请求时确保后端就绪（必要时自动拉起模型进程），然后把请求原样转发到
/// 内部端口 backendPort，响应逐块透传（支持 SSE 流式）。
/// 每个客户端连接支持 keep-alive（一个连接处理多个请求，每个请求新建后端连接）。
final class ProxyServer {
    var config: Config
    let backend: BackendManager
    let queue = DispatchQueue(label: "mt-tray.proxy")

    private var listener: NWListener?
    private var connections: [ProxyConnection] = []
    private var sweepTimer: DispatchSourceTimer?

    private(set) var listening = false
    private(set) var bindError: String?
    var onStatusChange: (() -> Void)?

    /// 翻译活动状态变化回调（true = 有请求正在处理），驱动菜单栏图标动画
    var onActivityChange: ((Bool) -> Void)?

    /// 当前是否有请求在处理中（菜单线程读取）
    var busy: Bool { inFlight > 0 }

    private var inFlight = 0
    private var wasActive = false

    fileprivate func activityDelta(_ delta: Int) {
        inFlight = max(0, inFlight + delta)
        let active = inFlight > 0
        guard active != wasActive else { return }
        wasActive = active
        onActivityChange?(active)
    }

    /// 热应用配置变更：监听端口或局域网开关变化时重建监听器
    func reconfigure(_ c: Config) {
        queue.async {
            let needRebind = c.listenPort != self.config.listenPort
                || c.lanAccess != self.config.lanAccess
            self.config = c
            guard needRebind else { return }
            print("[mt-tray] 监听配置变更，重建监听器: \(c.listenHost):\(c.listenPort)")
            self.listener?.cancel()
            self.listener = nil
            self.listening = false
            self.bindError = nil
            self.start()
        }
    }

    init(config: Config, backend: BackendManager) {
        self.config = config
        self.backend = backend
    }

    func start() {
        guard listener == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: config.listenPort) else {
            bindError = "监听端口配置无效: \(config.listenPort)"
            print("[mt-tray] \(bindError!)")
            onStatusChange?()
            return
        }
        do {
            let parameters = NWParameters.tcp
            // 默认只绑定回环；允许局域网访问时绑 0.0.0.0（后端仍只监听回环）
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(config.listenHost), port: port)
            listener = try NWListener(using: parameters)
        } catch {
            bindError = "绑定端口 \(config.listenPort) 失败: \(error.localizedDescription)"
            print("[mt-tray] \(bindError!)")
            onStatusChange?()
            return
        }
        listener?.newConnectionHandler = { [weak self] conn in
            self?.handleNewConnection(conn)
        }
        listener?.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.queue.async {
                    self.listening = true
                    print("[mt-tray] 代理监听 \(self.config.listenHost):\(self.config.listenPort)")
                    self.onStatusChange?()
                }
            case .failed(let err):
                self.queue.async {
                    self.listening = false
                    self.bindError = "监听失败: \(err.localizedDescription)（端口 \(self.config.listenPort) 可能被占用）"
                    print("[mt-tray] \(self.bindError!)")
                    self.onStatusChange?()
                }
            default:
                break
            }
        }
        listener?.start(queue: queue)

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { [weak self] in self?.sweepStale() }
        t.resume()
        sweepTimer = t
    }

    private func handleNewConnection(_ conn: NWConnection) {
        let c = ProxyConnection(client: conn, server: self)
        connections.append(c)
        c.start()
    }

    fileprivate func removeConnection(_ c: ProxyConnection) {
        connections.removeAll { $0 === c }
    }

    /// 清理长期无活动的连接（正常翻译会话远小于 5 分钟）
    private func sweepStale() {
        let now = Date()
        for c in connections where now.timeIntervalSince(c.lastActivity) > 300 {
            c.close()
        }
    }
}

// MARK: - 单连接处理

final class ProxyConnection {
    private enum Phase {
        case readingRequest    // 读客户端请求
        case awaitingBackend   // 等后端就绪（可能正在加载模型）
        case pumpingResponse   // 转发后端响应
        case closed
    }

    let client: NWConnection
    private weak var server: ProxyServer?
    private let queue: DispatchQueue

    private var phase: Phase = .readingRequest
    private var closed = false

    // 请求解析
    private var buffer = Data()
    private var headerEnd: Int?
    private var contentLength = 0
    private var requestMethod = "GET"
    private var keepAliveClient = false

    // 响应解析（判断响应何时结束，以支持 keep-alive 循环）
    private var respHeaderBuf = Data()
    private var respHeaderDone = false
    private var respTail = Data()          // 滚动尾部，用于扫描 chunked 结束符
    private var respContentLength: Int?
    private var respChunked = false
    private var respNoBody = false
    private var respClose = false
    private var respComplete = false
    private var bodyCount = 0

    private var backend: NWConnection?
    /// 本连接是否有已计入 server.inFlight 的在途请求
    private var countedInFlight = false
    var lastActivity = Date()

    init(client: NWConnection, server: ProxyServer) {
        self.client = client
        self.server = server
        self.queue = server.queue
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.queue.async {
                    guard !self.closed else { return }
                    self.startClientReceive()
                }
            case .failed, .cancelled:
                self.queue.async { self.close() }
            default:
                break
            }
        }
        client.start(queue: queue)
    }

    // MARK: 请求侧

    private func startClientReceive() {
        guard phase == .readingRequest, !closed else { return }
        client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                if let data, !data.isEmpty {
                    self.lastActivity = Date()
                    self.buffer.append(data)
                    self.processRequestBuffer()
                }
                if error != nil || isComplete {
                    self.close()
                    return
                }
                if self.phase == .readingRequest {
                    self.startClientReceive()
                }
            }
        }
    }

    private func processRequestBuffer() {
        guard phase == .readingRequest else { return }
        if headerEnd == nil {
            if let range = buffer.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) {  // \r\n\r\n
                headerEnd = range.upperBound
                parseRequestHeaders()
                // parseRequestHeaders 可能已 failWith（phase 变化），此时不再往下走
                guard phase == .readingRequest else { return }
                // 注意：不能在这里 return——头部和 body 可能在同一个包里到达，
                // 必须继续走下面的 body 完整性检查，否则会死等永不到来的后续数据
            } else if buffer.count > 65536 {
                failWith(status: 431, reason: "Request Header Fields Too Large",
                         message: "请求头过大")
                return
            } else {
                return  // 头部还没收完，等更多数据
            }
        }
        guard let headerEnd else { return }
        if contentLength > 0 {
            if buffer.count - headerEnd >= contentLength {
                requestComplete()
            }
            // 否则 body 还没收完，等更多数据
        } else {
            requestComplete()
        }
    }

    private func parseRequestHeaders() {
        guard let headerEnd else { return }
        let headerData = buffer.subdata(in: 0..<headerEnd)
        guard let text = String(data: headerData, encoding: .utf8) else {
            failWith(status: 400, reason: "Bad Request", message: "无法解析请求头")
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let parts = requestLine.components(separatedBy: " ")
        guard parts.count >= 2 else {
            failWith(status: 400, reason: "Bad Request", message: "请求行格式错误")
            return
        }
        requestMethod = parts[0].uppercased()
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let name = String(line[..<idx]).lowercased()
                let value = String(line[line.index(after: idx)...])
                    .trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }
        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            // OpenAI 客户端都用 Content-Length；chunked 上传不支持
            failWith(status: 501, reason: "Not Implemented", message: "不支持 chunked 上传")
            return
        }
        contentLength = Int(headers["content-length"] ?? "") ?? 0
        let isHttp11 = requestLine.contains("HTTP/1.1")
        keepAliveClient = isHttp11 && (headers["connection"] ?? "").lowercased() != "close"
    }

    private func requestComplete() {
        phase = .awaitingBackend
        server?.backend.noteRequest()
        countedInFlight = true
        server?.activityDelta(1)
        let raw = rewriteModelInRequest(buffer)
        server?.backend.ensureReady { [weak self] ok, msg in
            guard let self else { return }
            self.queue.async {
                guard !self.closed, self.phase == .awaitingBackend else { return }
                guard ok else {
                    self.failWith(status: 503, reason: "Service Unavailable",
                                  message: msg ?? "服务未就绪")
                    return
                }
                self.openBackend(raw: raw)
            }
        }
    }

    /// 把请求体里的 model 字段改写为配置的真实模型路径，并同步更新 Content-Length。
    /// 这样客户端（如沉浸式翻译插件）无论填什么模型名——旧的短名、随便写的名字——
    /// 都能正确路由到本地模型；非 JSON 请求体或解析失败时原样转发。
    private func rewriteModelInRequest(_ request: Data) -> Data {
        guard let server, let headerEnd, contentLength > 0 else { return request }
        let target = server.config.expandedModelPath
        let body = request.subdata(in: headerEnd..<request.count)
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let current = obj["model"] as? String, current != target else {
            return request
        }
        var mutated = obj
        mutated["model"] = target
        guard let newBody = try? JSONSerialization.data(withJSONObject: mutated) else {
            return request
        }
        // 注意：headerEnd 是 \r\n\r\n 终止符之后的位置，取头部时必须排除终止符本身，
        // 否则 components 会产生空元素、重建时终止符被翻倍，请求体随之错位截断
        guard headerEnd >= 4 else { return request }
        let headData = request.subdata(in: 0..<(headerEnd - 4))
        guard let headText = String(data: headData, encoding: .utf8) else { return request }
        var lines = headText.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return request }
        var replaced = false
        for i in 1..<lines.count where lines[i].lowercased().hasPrefix("content-length:") {
            lines[i] = "Content-Length: \(newBody.count)"
            replaced = true
            break
        }
        guard replaced else { return request }
        guard let newHead = (lines.joined(separator: "\r\n") + "\r\n\r\n").data(using: .utf8) else {
            return request
        }
        print("[mt-tray] 模型名改写: \"\(current)\" → \"\(target)\"")
        return newHead + newBody
    }

    // MARK: 后端侧

    private func openBackend(raw: Data) {
        guard let server,
              let port = NWEndpoint.Port(rawValue: server.config.backendPort) else {
            failWith(status: 500, reason: "Internal Server Error", message: "后端端口配置无效")
            return
        }
        let b = NWConnection(host: NWEndpoint.Host("127.0.0.1"), port: port, using: .tcp)
        backend = b
        b.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.queue.async {
                guard !self.closed, self.backend === b else { return }
                switch state {
                case .ready:
                    b.send(content: raw, completion: .contentProcessed { [weak self] err in
                        guard let self else { return }
                        self.queue.async {
                            guard !self.closed, self.backend === b else { return }
                            if let err {
                                self.failWith(status: 502, reason: "Bad Gateway",
                                              message: "连接后端失败: \(err.localizedDescription)")
                                return
                            }
                            self.phase = .pumpingResponse
                            self.startBackendReceive()
                        }
                    })
                case .failed(let err):
                    if !self.respHeaderDone {
                        self.failWith(status: 502, reason: "Bad Gateway",
                                      message: "后端连接失败: \(err.localizedDescription)")
                    } else {
                        self.close()
                    }
                case .cancelled:
                    self.close()
                default:
                    break
                }
            }
        }
        b.start(queue: queue)
    }

    private func startBackendReceive() {
        guard let b = backend, !closed else { return }
        b.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed, self.backend === b else { return }
                let eof = isComplete || error != nil
                if let data, !data.isEmpty {
                    self.lastActivity = Date()
                    self.analyzeResponse(data)
                    // 关键：等 send 完成后再决定下一步（finishResponse 里的 cancel
                    // 会丢弃未完成的发送，曾导致响应体丢失、客户端收到空响应）
                    self.client.send(content: data, completion: .contentProcessed { [weak self] _ in
                        guard let self else { return }
                        self.queue.async {
                            guard !self.closed else { return }
                            if self.respComplete || eof {
                                self.finishResponse()
                            } else {
                                self.startBackendReceive()
                            }
                        }
                    })
                } else if self.respComplete || eof {
                    self.finishResponse()
                } else {
                    self.startBackendReceive()
                }
            }
        }
    }

    // MARK: 响应分析（判断响应边界，支持 keep-alive 循环）

    private func analyzeResponse(_ chunk: Data) {
        if !respHeaderDone {
            respHeaderBuf.append(chunk)
            if let range = respHeaderBuf.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) {  // \r\n\r\n
                respHeaderDone = true
                let headerData = respHeaderBuf.subdata(in: 0..<range.upperBound)
                // 用响应头结尾的 "\r\n" 垫底，使紧跟头部开始的空 chunked body 也能匹配结束符
                respTail = Data(headerData.suffix(2))
                parseResponseHeaders(headerData)
                let rest = respHeaderBuf.subdata(in: range.upperBound..<respHeaderBuf.count)
                respHeaderBuf.removeAll()
                if !rest.isEmpty { analyzeBody(rest) }
            }
            return
        }
        analyzeBody(chunk)
    }

    private func parseResponseHeaders(_ headerData: Data) {
        guard let text = String(data: headerData, encoding: .utf8) else { return }
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return }
        let parts = statusLine.components(separatedBy: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else { return }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                headers[String(line[..<idx]).lowercased()] =
                    String(line[line.index(after: idx)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        respNoBody = (code == 204 || code == 304 || (100...199).contains(code)
                      || requestMethod == "HEAD")
        if respNoBody {
            respComplete = true
            return
        }
        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            respChunked = true
        }
        respContentLength = Int(headers["content-length"] ?? "")
        let conn = (headers["connection"] ?? "").lowercased()
        respClose = (conn == "close")
        if statusLine.contains("HTTP/1.0") && conn != "keep-alive" { respClose = true }
    }

    private func analyzeBody(_ data: Data) {
        if respComplete || respNoBody { return }
        if respChunked {
            respTail.append(data)
            if respTail.count > 64 { respTail = Data(respTail.suffix(16)) }
            if respTail.range(of: Data([0x0D, 0x0A, 0x30, 0x0D, 0x0A, 0x0D, 0x0A])) != nil {  // \r\n0\r\n\r\n
                respComplete = true
            }
            return
        }
        if let cl = respContentLength {
            bodyCount += data.count
            if bodyCount >= cl { respComplete = true }
        }
        // 无 Content-Length 且非 chunked：以连接关闭（EOF）为结束
    }

    private func finishResponse() {
        if countedInFlight {
            countedInFlight = false
            server?.activityDelta(-1)
        }
        let b = backend
        backend = nil
        b?.cancel()
        if keepAliveClient && !respClose {
            resetForNextRequest()
            startClientReceive()
        } else {
            close()
        }
    }

    private func resetForNextRequest() {
        phase = .readingRequest
        buffer.removeAll(keepingCapacity: true)
        headerEnd = nil
        contentLength = 0
        requestMethod = "GET"
        respHeaderBuf.removeAll()
        respHeaderDone = false
        respTail.removeAll()
        respContentLength = nil
        respChunked = false
        respNoBody = false
        respClose = false
        respComplete = false
        bodyCount = 0
    }

    // MARK: 错误与关闭

    private func failWith(status: Int, reason: String, message: String) {
        guard !closed else { return }
        if countedInFlight {
            countedInFlight = false
            server?.activityDelta(-1)
        }
        let body = "{\"error\":{\"message\":\"\(message)\",\"type\":\"server_error\"}}"
            .data(using: .utf8) ?? Data()
        var out = Data()
        out.append("HTTP/1.1 \(status) \(reason)\r\n".data(using: .utf8) ?? Data())
        out.append("Content-Type: application/json\r\n".data(using: .utf8) ?? Data())
        out.append("Content-Length: \(body.count)\r\n".data(using: .utf8) ?? Data())
        out.append("Connection: close\r\n\r\n".data(using: .utf8) ?? Data())
        out.append(body)
        phase = .closed
        client.send(content: out, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.close() }
        })
    }

    func close() {
        guard !closed else { return }
        if countedInFlight {
            countedInFlight = false
            server?.activityDelta(-1)
        }
        closed = true
        phase = .closed
        backend?.cancel()
        backend = nil
        client.cancel()
        server?.removeConnection(self)
    }
}
