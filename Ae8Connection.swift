import Foundation

/// 极核 AE8 / AE8 S+（8 寸 1280×675 面板）投屏会话 —— 官方 iOS 客户端方言。
///
/// 与春风 / 极核老款使用的 EasyConn 通道（10920/10921/10922 + `0x0003xxxx`）不同，
/// AE8 车机只认官方 iOS App 那一套（2026-11-28 实车抓包并逐字节验证）：
///
/// 1. 手机向 仪表:10930 发 `0x70000010` + `{"packageName":"com.cfmoto.cfmoto-client-ios","phoneType":"iOS"}`；
/// 2. 手机监听 10922（控制：仪表会连**两条**，第一条认证+心跳，第二条是指令总线）、
///    10711（媒体配置）、10710（视频：仪表用 `0x72` 逐帧拉 H.264）；
/// 3. 收到 `0x20000` 的那条 10922 才是指令总线，在上面发 APPSTATUS + `CAST_SCREEN_TYPE=MIRROR`；
/// 4. 10711 上仪表发 `0x10` → 回 `0x11`（codec=2 + 偶数尺寸），发 `0x70` → 回 `0x71` 进入投屏态；
/// 5. 之后 10710 每个 `0x72` 送一帧 `[u32 LE 长度][H.264 Annex-B 访问单元]`。
///
/// 三条硬约束（都是实车踩出来的）：
/// - 回执白名单：只回下面 `replyWhitelist` 里的命令，`0x103a0` / `0x80000010` / `0x20031` /
///   `0x202f1` 一律不回，否则车机判定"命令不支持"并进入错误回环；
/// - 高度必须是偶数且按 16 对齐（面板 675 → 回 672），否则黑屏；
/// - 9 秒心跳超时（车机 `socketTimeoutPeriodWifi=9`），任何阻塞都不能超过这个窗口。
final class Ae8Connection: @unchecked Sendable {
    typealias MediaSize = PxcConnection.MediaSize

    private enum Port {
        static let control: UInt16 = 10922
        static let media: UInt16 = 10711
        static let video: UInt16 = 10710
        static let probe: UInt16 = 10930
    }

    private enum Command {
        static let channelControl: UInt32 = 0x0001_0000
        static let clientInfo: UInt32 = 0x0001_0010
        static let appPageList: UInt32 = 0x0001_0020
        static let appStatusMirror: UInt32 = 0x0001_0040
        static let querySpeed: UInt32 = 0x0001_0690
        static let heartBeat: UInt32 = 0x0001_0750
        static let carTime: UInt32 = 0x0001_0600
        static let commandBus: UInt32 = 0x0002_0000
        static let appStatusForeground: UInt32 = 0x0002_0020
        static let appStatusBackground: UInt32 = 0x0002_0030
        static let command: UInt32 = 0x0002_02f0
        static let otaFTP: UInt32 = 0x0001_03a0
        static let gpsQuery: UInt32 = 0x0001_0430
        static let deviceHeartBeat: UInt32 = 0x7000_0000
        static let probe: UInt32 = 0x7000_0010
        static let unsupported: UInt32 = 0x8000_0010

        static let configCapture: UInt16 = 0x10
        static let getVersion: UInt16 = 0x30
        static let heartbeat: UInt16 = 0x40
        static let extendedConfig: UInt16 = 0x60
        static let startCast: UInt16 = 0x70
        static let frameRequest: UInt16 = 0x72
    }

    /// 官方 iOS 客户端的包名：10930 的 hello 用它，车机才认为对端是官方 App。
    private static let packageName = "com.cfmoto.cfmoto-client-ios"
    /// 车机 HUID 里的 `channel`（同一台车固定 37417），扩展帧原样带回去。
    private static let channel: UInt32 = 37_417
    private static let actionCastScreenType: UInt32 = 0x0E
    private static let actionMapStyle: UInt32 = 0x0B

    private let localIP: String
    private var targetIP: String
    private let phone: TailingPhoneInfo
    private let phoneWidth: Int
    private let phoneHeight: Int
    private let log: (String) -> Void

    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var closed = false
    private var failure: Error?
    private var configured = false
    private var casting = false
    private var video: TailingSocket?
    private var commandBus: TailingSocket?
    private var commandBusReady = false
    private var frameRequested = false
    private var framesSent = 0
    private var negotiated = MediaSize(width: 1280, height: 672, fps: 30)
    private var huid = "-"
    private var castRequested = false

    init(localIP: String, targetIP: String, phone: TailingPhoneInfo, screenSize: (Int, Int),
         log: @escaping (String) -> Void) {
        self.localIP = localIP
        self.targetIP = targetIP
        self.phone = phone
        self.phoneWidth = screenSize.0
        self.phoneHeight = screenSize.1
        self.log = log
    }

    /// 仪表在媒体配置里要求的实际编码尺寸（已按 16 对齐、保证偶数）。
    var mediaSize: MediaSize {
        condition.lock(); defer { condition.unlock() }
        return negotiated
    }

    // MARK: - 建立会话

    func start() throws {
        guard !targetIP.isEmpty, targetIP != localIP else {
            throw TailingError.protocolFailure(CWL("未找到 AE8 仪表地址"))
        }
        var listeners: [(UInt16, TailingSocket)] = []
        for port in [Port.control, Port.media, Port.video] {
            let server = try tracked(TailingSocket.create())
            try server.listen(localIP: localIP, port: port)
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        log("极核 AE8 TCP 已监听 \(localIP):\(Port.control)/\(Port.media)/\(Port.video)，正在握手 \(targetIP):\(Port.probe)")

        try probe()

        let deadline = Date().addingTimeInterval(30)
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && !(configured && casting && video != nil) {
            if !condition.wait(until: deadline) {
                let stage = configured ? (casting ? CWL("等待仪表连接视频通道") : CWL("等待仪表进入投屏态"))
                    : CWL("等待仪表完成认证")
                throw TailingError.timeout("AE8 仪表未完成投屏协商（\(stage)）。请让仪表停在「打开『ZEEHO App』扫码连接」页面，并退出官方投屏")
            }
        }
        try checkLocked()
        log("极核 AE8 协商完成，\(negotiated.width)×\(negotiated.height)@\(negotiated.fps)，等待仪表逐帧拉取")
    }

    private func probe() throws {
        var lastError: Error?
        for attempt in 1...4 {
            if isClosed { throw TailingError.closed }
            do {
                let socket = try tracked(TailingSocket.create())
                defer { socket.close(); untrack(socket) }
                try socket.connect(localIP: localIP, remoteIP: targetIP, port: Port.probe, timeout: 3)
                let hello: [String: Any] = ["packageName": Self.packageName, "phoneType": "iOS"]
                try socket.write(try TailingProtocol.control(Command.probe, payload: try TailingProtocol.json(hello)))
                let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: 5, waitForFirstByte: true) }
                let text = String(data: reply.payload, encoding: .utf8) ?? ""
                guard reply.command == Command.probe + 1 else {
                    log("极核 AE8 握手指令异常 0x\(String(reply.command, radix: 16))：\(text.prefix(120))")
                    throw TailingError.protocolFailure(CWL("仪表未受理投屏握手"))
                }
                guard text.contains("\"status\":true") || text.contains("\"status\": true") else {
                    log("极核 AE8 仪表拒绝投屏握手：\(text.prefix(120))")
                    throw TailingError.protocolFailure(CWL("仪表拒绝投屏握手（可能正在被官方 App 占用）"))
                }
                log("极核 AE8 握手成功：\(text.prefix(80))")
                return
            } catch {
                lastError = error
                if isClosed { throw error }
                log("极核 AE8 握手第 \(attempt) 次失败：\(error.localizedDescription)")
                Thread.sleep(forTimeInterval: 1.0)
            }
        }
        throw lastError ?? TailingError.timeout(CWL("连接 AE8 仪表 10930"))
    }

    // MARK: - 入站

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP))
                log("极核 AE8 ★ 仪表回连 TCP\(port)")
                DispatchQueue.global(qos: .userInitiated).async { [self] in serve(socket, port: port) }
            }
        } catch { fail(error) }
    }

    private func serve(_ socket: TailingSocket, port: UInt16) {
        do {
            switch port {
            case Port.control:
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readControl { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try control(socket, request)
                }
            case Port.media:
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readAuxiliary { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try media(socket, request)
                }
            default:
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readAuxiliary { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try videoChannel(request)
                }
            }
        } catch {
            if let tailing = error as? TailingError, case .closed = tailing { return }
            if !isClosed { log("极核 AE8 TCP\(port) 链路中断：\(error.localizedDescription)") }
            fail(error)
        }
    }

    // MARK: - 控制面（10922）

    private func control(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        switch request.command {
        case Command.channelControl:
            try reply(socket, request, payload: Data())
        case Command.clientInfo:
            try clientInfo(socket, request)
        case Command.querySpeed:
            log("极核 AE8 链路速度查询：\(String(data: request.payload, encoding: .utf8) ?? "")")
            try reply(socket, request, payload: Data())
        case Command.heartBeat:
            try reply(socket, request, payload: try TailingProtocol.json(["status": 0]))
        case Command.carTime:
            try reply(socket, request, payload: Data())
        case Command.deviceHeartBeat:
            try reply(socket, request, payload: Data())
        case Command.appPageList:
            try reply(socket, request, payload: Data())
        case Command.appStatusMirror:
            try reply(socket, request, payload: Data())
        case Command.gpsQuery:
            try reply(socket, request, payload: try TailingProtocol.json(["status": false]))
        case Command.commandBus:
            // 这条连接才是指令总线：官方把 APPSTATUS 与 JSON 指令全发在这一条上。
            condition.lock()
            if commandBus == nil && !closed { commandBus = socket; commandBusReady = true; condition.broadcast() }
            condition.unlock()
            try reply(socket, request, payload: Data())
            log("极核 AE8 ★ 指令总线就绪（TCP\(Port.control) 第 2 条）")
        case Command.otaFTP:
            // 官方客户端对 OTA FTP 通告不回应；回执会被判为不支持。
            log("极核 AE8 仪表通告 OTA FTP 通道（不应答）")
        case Command.unsupported:
            break
        default:
            log(String(format: "极核 AE8 控制通道未命名命令 0x%08x（%d 字节）",
                       request.command, request.payload.count))
        }
    }

    private func clientInfo(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        let name = (object["HUName"] ?? object["huName"]).map { "\($0)" } ?? "-"
        let huid = (object["HUID"] ?? object["huid"]).map { "\($0)" } ?? "-"
        let channel = object["channel"].map { "\($0)" } ?? "-"
        let version = object["version_name"].map { "\($0)" } ?? "-"
        self.huid = huid
        log("极核 AE8 仪表身份：\(name) HUID=\(huid) channel=\(channel) 固件=\(version)")

        var payload: [String: Any] = [
            "bluetoothAddress": "",
            "bluetoothName": phone.model,
            "phoneBrand": "Apple",
            "phoneModel": phone.model,
            "phoneOs": "iOS",
            "phoneOsVersion": phone.systemVersion,
            "package": Self.packageName,
            "pxcVersion": "1.0.2",
            "phoneUUID": Self.storedPhoneUUID,
            "currentHUTime": Int(Date().timeIntervalSince1970 * 1000),
            "supportH264IFrame": true,
            "supportScreenTouch": false,
            "supportHID": true,
            "token": 0,
            "versionCode": 7
        ]
        if let identity = try? TailingIdentity.load(), let key = try? identity.publicKey() {
            payload["pubkey"] = key.base64EncodedString()
        } else if let identity = try? TailingIdentity.generate(), let key = try? identity.publicKey() {
            payload["pubkey"] = key.base64EncodedString()
        }
        try reply(socket, request, payload: try TailingProtocol.json(payload))
        log("极核 AE8 已回 clientInformation（\(phone.model)，\(phone.systemVersion)）")
    }

    private func reply(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {
        // 顺序号必须原样回显：车机按 (identifier) 匹配应答。
        try socket.write(try TailingProtocol.control(request.command &+ 1,
                                                     identifier: request.identifier,
                                                     payload: payload))
    }

    // MARK: - 媒体面（10711）

    private func media(_ socket: TailingSocket, _ request: TailingProtocol.Auxiliary) throws {
        switch request.command {
        case Command.configCapture:
            let body = request.payload
            let configured = try Self.captureConfiguration(body)
            condition.lock()
            negotiated = configured.size
            self.configured = true
            condition.broadcast()
            condition.unlock()
            var reply = Data()
            reply.appendLE(UInt32(2))
            reply.appendLE(UInt16(configured.size.width))
            reply.appendLE(UInt16(configured.size.height))
            try socket.write(try TailingProtocol.auxiliary(Command.configCapture + 1, token: request.token, payload: reply))
            log("极核 AE8 媒体配置：面板 \(configured.panelWidth)×\(configured.panelHeight) codec=\(configured.codec) → 回 \(configured.size.width)×\(configured.size.height)")
            if let fps = configured.reportedFPS, fps > 0 {
                condition.lock(); negotiated = MediaSize(width: configured.size.width, height: configured.size.height, fps: fps); condition.unlock()
            }
        case Command.getVersion:
            try socket.write(try TailingProtocol.auxiliary(Command.getVersion + 1, token: request.token,
                                                           payload: Data([0x8a, 0x13, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00])))
        case Command.heartbeat:
            try socket.write(try TailingProtocol.auxiliary(Command.heartbeat + 1, token: request.token))
        case Command.extendedConfig:
            let payload = try TailingProtocol.json(["viewAreaConfig": ["state": 0], "supportFunction": 0])
            try socket.write(try TailingProtocol.auxiliary(Command.extendedConfig + 1, token: request.token, payload: payload))
        case Command.startCast:
            try socket.write(try TailingProtocol.auxiliary(Command.startCast + 1, token: request.token))
            condition.lock()
            casting = true
            condition.broadcast()
            condition.unlock()
            log("极核 AE8 *** 仪表进入投屏态（10711 0x70）")
            startCasting()
        case Command.frameRequest:
            condition.lock(); frameRequested = true; condition.broadcast(); condition.unlock()
        default:
            log(String(format: "极核 AE8 媒体通道未命名命令 0x%04x（%d 字节）", request.command, request.payload.count))
        }
    }

    struct CaptureConfiguration {
        let panelWidth: Int
        let panelHeight: Int
        let size: MediaSize
        let codec: UInt32
        let reportedFPS: Int?
    }

    /// 车机上报的是**面板**尺寸（1280×675）；H.264 4:2:0 要偶数，官方客户端回 672。
    static func captureConfiguration(_ body: Data) throws -> CaptureConfiguration {
        guard body.count >= 12 else { throw TailingError.protocolFailure(CWL("AE8 媒体配置缺少尺寸")) }
        let panelWidth = Int(body.uint16LE(0)), panelHeight = Int(body.uint16LE(2))
        guard (240...3840).contains(panelWidth), (240...2160).contains(panelHeight) else {
            throw TailingError.protocolFailure("AE8 媒体尺寸超出安全范围：\(panelWidth)×\(panelHeight)")
        }
        let codec = body.uint32LE(8)
        let reportedFPS = body.count >= 8 ? Int(body.uint32LE(4)) : 0
        let width = panelWidth & ~1
        let height = max(16, panelHeight & ~15)
        return CaptureConfiguration(panelWidth: panelWidth, panelHeight: panelHeight,
                                    size: MediaSize(width: width, height: height,
                                                    fps: (1...60).contains(reportedFPS) ? reportedFPS : 30),
                                    codec: codec == 0 ? 2 : codec,
                                    reportedFPS: (1...60).contains(reportedFPS) ? reportedFPS : nil)
    }

    // MARK: - 视频面（10710）

    private func videoChannel(_ request: TailingProtocol.Auxiliary) throws {
        condition.lock()
        switch request.command {
        case Command.frameRequest:
            videoRequestCount += 1
            frameRequested = true
            condition.broadcast()
        default:
            condition.unlock()
            log(String(format: "极核 AE8 视频通道未命名命令 0x%04x", request.command))
            return
        }
        condition.unlock()
    }

    private var videoRequestCount = 0

    /// 与官方客户端一致：同一个 UUID 反复出现在 clientInformation 里，不用 UIKit。
    private static var storedPhoneUUID: String {
        let key = "CarWithin.ae8.phoneUUID"
        if let value = UserDefaults.standard.string(forKey: key) { return value }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    // MARK: - 投屏指令（指令总线）

    private func startCasting() {
        condition.lock()
        let alreadyRequested = castRequested
        castRequested = true
        condition.unlock()
        guard !alreadyRequested else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            // 等指令总线就绪，再给车机 1 秒缓冲（官方时序里 0x20000 与 APPSTATUS 相隔约 1 秒）。
            let deadline = Date().addingTimeInterval(12)
            condition.lock()
            while !closed && failure == nil && !commandBusReady {
                if !condition.wait(until: deadline) { break }
            }
            let ready = commandBusReady && !closed && failure == nil
            condition.unlock()
            guard ready else {
                log("极核 AE8 指令总线 12 秒内未就绪，放弃本次投屏请求")
                return
            }
            Thread.sleep(forTimeInterval: 1.0)
            do {
                try sendMirrorRequest()
            } catch {
                log("极核 AE8 投屏指令发送失败：\(error.localizedDescription)")
            }
        }
    }

    private func sendMirrorRequest() throws {
        condition.lock()
        guard let socket = commandBus, !closed else { condition.unlock(); throw TailingError.closed }
        condition.unlock()

        let screen: [String: Any] = ["height": phoneHeight, "width": phoneWidth,
                                     "mode": 1, "displayRotation": 0]
        let screenBody = try TailingProtocol.json(screen)
        // 先报"退到后台"再报"在前台"：官方时序如此；只发一条时报文会被判为不在前台 → 保持投屏态但画黑。
        try socket.write(try TailingProtocol.control(Command.appStatusBackground, identifier: 0xf0, payload: screenBody))
        try socket.write(try TailingProtocol.control(Command.appStatusForeground, identifier: 0xf1, payload: screenBody))

        var sequence = nextSequence
        var counter = nextCounter
        let cast: [String: Any] = ["type": "COMMAND", "action": "CAST_SCREEN_TYPE", "params": ["type": "MIRROR"]]
        try socket.write(try Self.commandFrame(action: Self.actionCastScreenType,
                                               payload: try TailingProtocol.json(cast),
                                               sequence: &sequence, counter: &counter))
        condition.lock(); nextSequence = sequence; nextCounter = counter; condition.unlock()
        log("极核 AE8 → CAST_SCREEN_TYPE=MIRROR 已发出（seq=\(sequence)，counter=\(counter)）")

        // 前台状态要定期重申，否则车机会在锁屏/切后台判据上退回黑屏。
        var refresh = 0
        while !isClosed && refresh < 1200 {
            Thread.sleep(forTimeInterval: 3.0)
            guard !isClosed else { return }
            do {
                try socket.write(try TailingProtocol.control(Command.appStatusForeground, identifier: 0xf1, payload: screenBody))
            } catch { return }
            refresh += 1
        }
    }

    private func commandFrame(action: UInt32, payload: Data,
                              sequence: inout UInt32, counter: inout UInt32) throws -> Data {
        let command = Command.command
        let size = UInt32(32 + payload.count)
        var data = Data()
        data.appendLE(command)
        data.appendLE(size)
        data.appendLE(command ^ size)
        data.appendLE(sequence); sequence = sequence &+ 1
        data.appendLE(action)
        data.appendLE(Self.channel)
        data.appendLE(counter); counter = counter &+ 1
        data.appendLE(UInt32(0))
        data.append(payload)
        return data
    }

    private var nextSequence: UInt32 = 0x118
    private var nextCounter: UInt32 = 10_000

    // MARK: - 帧投递

    func waitForH264Request() throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(10)
        while !closed && failure == nil && !frameRequested {
            if !condition.wait(until: deadline) { throw TailingError.timeout(CWL("等待 AE8 仪表逐帧拉取画面")) }
        }
        try checkLocked()
        frameRequested = false
    }

    func sendH264(_ accessUnit: Data) throws {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure(CWL("H.264 Annex B 帧无效或过长"))
        }
        condition.lock()
        guard let socket = video, !closed else { condition.unlock(); throw TailingError.closed }
        condition.unlock()
        var packet = Data()
        packet.appendLE(UInt32(accessUnit.count))
        packet.append(accessUnit)
        do {
            try socket.write(packet)
        } catch {
            throw terminalError(or: TailingError.channel(CWL("发送 H.264"), error))
        }
        condition.lock()
        framesSent += 1
        let count = framesSent
        condition.unlock()
        if count <= 3 || count % 120 == 0 {
            log("极核 AE8 第 \(count) 帧 \(accessUnit.count) 字节 已送")
        }
    }

    // MARK: - 生命周期

    func checkHealth() throws {
        condition.lock(); defer { condition.unlock() }
        try checkLocked()
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }

    private func terminalError(or fallback: Error) -> Error {
        condition.lock(); defer { condition.unlock() }
        if let failure { return failure }
        if closed { return TailingError.closed }
        return fallback
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock(); defer { condition.unlock() }
        if closed { throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    private func untrack(_ socket: TailingSocket) {
        condition.lock()
        resources.removeAll { $0 === socket }
        condition.unlock()
    }

    private func fail(_ error: Error) {
        condition.lock()
        if failure == nil { failure = error }
        condition.broadcast()
        let sockets = resources
        condition.unlock()
        for socket in sockets { socket.close() }
    }

    func close() {
        condition.lock()
        if closed { condition.unlock(); return }
        closed = true
        let sockets = resources
        resources.removeAll()
        video = nil
        commandBus = nil
        condition.broadcast()
        condition.unlock()
        for socket in sockets { socket.close() }
    }
}
