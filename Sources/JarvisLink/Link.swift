import Foundation
import Network
import Security

public struct Pairing: Codable, Sendable {
    public let host: String
    public let port: UInt16
    public let key: Data

    public init(host: String, port: UInt16, key: Data) {
        self.host = host
        self.port = port
        self.key = key
    }

    public static func parameters(key: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("home-jarvis".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, identity as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: TLS_PSK_WITH_AES_128_GCM_SHA256)!)
        let params = NWParameters(tls: tls)
        params.prohibitedInterfaceTypes = [.cellular]
        return params
    }
}

public enum PairingStore {
    #if os(macOS)
    private static let service = "local.homejarvis.mac.pairing"
    #else
    private static let service = "local.homejarvis.remote.pairing"
    #endif

    private static var query: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service,
         kSecAttrAccount as String:"HomeJarvis"]
    }

    public static func load() throws -> Data? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let code = SecItemCopyMatching(lookup as CFDictionary, &result)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let bytes = result as? Data else {
            throw NSError(domain:NSOSStatusErrorDomain,code:Int(code))
        }
        return bytes
    }

    public static func save(_ bytes: Data) throws {
        let attrs = [kSecValueData as String:bytes]
        var code = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if code == errSecItemNotFound {
            var item = query
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            item[kSecValueData as String] = bytes
            code = SecItemAdd(item as CFDictionary,nil)
        }
        guard code == errSecSuccess else { throw NSError(domain:NSOSStatusErrorDomain,code:Int(code)) }
    }
}

public enum Packet {
    public static func send(_ data: Data, on link: NWConnection, then: @escaping @Sendable () -> Void) {
        var length = UInt32(data.count).bigEndian
        let packet = withUnsafeBytes(of: &length) { Data($0) } + data
        link.send(content: packet, completion: .contentProcessed { error in
            if error == nil { then() } else { link.cancel() }
        })
    }

    public static func receive(on link: NWConnection, limit: Int,
                               then: @escaping @Sendable (Data) -> Void) {
        link.receive(minimumIncompleteLength: 4, maximumLength: 4) { bytes, _, _, error in
            guard error == nil, let bytes, bytes.count == 4 else { link.cancel(); return }
            let n = bytes.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...limit).contains(n) else { link.cancel(); return }
            link.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, error in
                guard error == nil, let data, data.count == n else { link.cancel(); return }
                then(data)
            }
        }
    }
}

public enum Request: Codable, Sendable {
    case ping
    case stop
    case live
    case dictation(UUID)
    case interrupt(UUID)
    case audio(Data)
    case text(String)
    case conversation(String)
    case confirm(UUID)
    case cancel(UUID)
}

/// Activity drives the UI and diagnostics independently of localized phrases.
public enum JarvisActivity: String, Codable, Sendable {
    case listening, thinking, looking, acting, preview, searchReady
}

public struct Feedback: Codable, Sendable {
    public let message: String
    public let pending: UUID?
    public let transcript: String?
    public let confidence: String?
    public let answer: String?
    public let actions: [String]?
    public let provider: String?
    public let phoneScene: String?
    public let usage: String?
    public let warning: Bool?
    public let inProgress: Bool?
    public let activity: JarvisActivity?
    public let observing: String?
    public init(_ message: String, pending: UUID? = nil, transcript: String? = nil,
                confidence: String? = nil, answer: String? = nil,
                actions: [String]? = nil, provider: String? = nil, inProgress: Bool = false, warning: Bool = false, usage:String? = nil,phoneScene:String? = nil,
                activity:JarvisActivity? = nil, observing:String? = nil) {
        self.activity = activity
        self.observing = observing
        self.phoneScene = phoneScene
        self.usage = usage
        self.warning = warning
        self.inProgress = inProgress
        self.transcript = transcript
        self.confidence = confidence
        self.answer = answer
        self.actions = actions
        self.provider = provider
        self.message = message
        self.pending = pending
    }
}

@MainActor
public final class Remote {
    public typealias Voice = AsyncThrowingStream<Data, Error>
    public var live: (@MainActor (Voice, @escaping Progress) async -> Feedback)?
    public var dictation: (@MainActor (UUID, Voice, @escaping Progress) async -> Feedback)?
    private var streams = [ObjectIdentifier: Voice.Continuation]()

    // The authenticated connection carries raw 16 kHz PCM in even-sized frames.
    // Only an explicit single zero commits. A disconnect or timeout discards it.
    private func readVoice(_ link:NWConnection, text:Bool, count:Int = 0) {
        let id = ObjectIdentifier(link)
        Packet.receive(on:link,limit:32768) { [weak self] bytes in
            Task { @MainActor in
                guard let self, let input = self.streams[id] else { return }
                if bytes == Data([0]), count >= (text ? 1 : 8000) {
                    self.streams.removeValue(forKey:id)?.finish()
                } else if text && count < 128 && Self.transcript(bytes) != nil {
                    input.yield(bytes)
                    self.readVoice(link,text:true,count:count + 1)
                } else if !text, bytes.count.isMultiple(of:2), count + bytes.count <= 384000 {
                    input.yield(bytes)
                    self.readVoice(link,text:false,count:count + bytes.count)
                } else {
                    self.streams.removeValue(forKey:id)?.finish(throwing:CancellationError())
                }
            }
        }
    }

    // A dictation frame replaces the entire provisional transcript. Like PCM it
    // needs an explicit commit. A failed connection can never submit partial text.
    public static func transcript(_ bytes:Data) -> String? {
        guard bytes.count <= 4096, let line = String(data:bytes,encoding:.utf8),
              (1...240).contains(line.count), !line.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)
        else { return nil }
        return line
    }

    private func receiveVoice(_ link:NWConnection,_ progress:@escaping Progress,turn:UUID? = nil) async -> Feedback {
        let id = ObjectIdentifier(link)
        let (stream, input) = Voice.makeStream()
        streams[id] = input
        defer { streams.removeValue(forKey:id)?.finish(throwing:CancellationError()) }
        readVoice(link,text:turn != nil)
        let deadline = Task { @MainActor in
            try? await Task.sleep(for:.seconds(16))
            if !Task.isCancelled { streams.removeValue(forKey:id)?.finish(throwing:CancellationError()) }
        }
        defer { deadline.cancel() }
        if let turn {
            guard let dictation else { return Feedback("免按键不可用",warning:true) }
            return await dictation(turn,stream,progress)
        }
        guard let live else { return Feedback("实时语音不可用",warning:true) }
        return await live(stream,progress)
    }

    private var listener: NWListener?
    private var connections = [ObjectIdentifier: NWConnection]()
    public init() {}

    public func stop() {
        for stream in streams.values { stream.finish(throwing:CancellationError()) }
        streams.removeAll()
        listener?.cancel()
        listener = nil
        for link in connections.values { link.cancel() }
        connections.removeAll()
    }

    public typealias Progress = @MainActor @Sendable (Feedback) -> Void

    public static func newKey() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: 0...255, using:&generator) })
    }

    public func start(host: String, ready: @escaping @MainActor @Sendable (Pairing?) -> Void,
                      handle: @escaping @MainActor @Sendable (Request) async -> Feedback) throws {
        try start(host:host, port:0, key:Self.newKey(), ready:ready) { request, _ in await handle(request) }
    }

    public func start(host: String, port: UInt16, key: Data,
                      ready: @escaping @MainActor @Sendable (Pairing?) -> Void,
                      handle: @escaping @MainActor @Sendable (Request, @escaping Progress) async -> Feedback) throws {
        guard key.count == 32, host == "127.0.0.1" || Pairing.isLAN(host) else { throw CocoaError(.coderInvalidValue) }
        stop()
        let params = Pairing.parameters(key:key)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host:.init(host),port:port == 0 ? .any : .init(rawValue:port)!)
        let server = try NWListener(using: params)
        listener = server
        server.stateUpdateHandler = { [weak self, weak server] state in
            Task { @MainActor in
                guard let server, self?.listener === server else { return }
                switch state {
                case .ready:
                    if let port = server.port { ready(Pairing(host: host, port: port.rawValue, key: key)) }
                case .failed, .waiting: self?.stop(); ready(nil)
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] link in
            Task { @MainActor in
                guard let self, let server, self.listener === server, self.connections.count < 4 else {
                    link.cancel(); return
                }
                let id = ObjectIdentifier(link)
                self.connections[id] = link
                link.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .cancelled, .failed:
                        Task { @MainActor in
                            self?.streams.removeValue(forKey:id)?.finish(throwing:CancellationError())
                            self?.connections[id] = nil
                        }
                    default: break
                    }
                }
                link.start(queue: .main)
                DispatchQueue.main.asyncAfter(deadline: .now() + 120) { link.cancel() }
                Packet.receive(on: link, limit: 520000) { [weak self, weak server] data in
                    Task { @MainActor in
                        guard let self, let server, self.listener === server,
                              let request = try? JSONDecoder().decode(Request.self, from: data) else {
                            link.cancel(); return
                        }
                        let progress: Progress = { [weak self, weak server] update in
                            guard let self, let server, self.listener === server, update.inProgress == true,
                                  self.connections[id] === link, let bytes = try? JSONEncoder().encode(update) else { return }
                            Packet.send(bytes,on:link) {}
                        }
                        let reply: Feedback
                        if case .live = request { reply = await self.receiveVoice(link,progress) }
                        else if case .dictation(let id) = request { reply = await self.receiveVoice(link,progress,turn:id) }
                        else { reply = await handle(request, progress) }
                        guard self.listener === server, self.connections[id] === link else { return }
                        if let body = try? JSONEncoder().encode(reply) {
                            Packet.send(body, on: link) { link.cancel() }
                        }
                    }
                }
            }
        }
        server.start(queue: .main)
    }
}

@MainActor
public final class Client {
    private var voiceQueue: [Data]?
    private var capturing = false
    private var dictating = false
    public func appendTranscript(_ text:String) {
        guard capturing, dictating else { return }
        let bytes = Data(text.utf8)
        guard Remote.transcript(bytes) != nil else { endVoice(cancel:true); return }
        write(bytes)
    }
    private func write(_ bytes:Data) {
        if voiceQueue != nil { voiceQueue?.append(bytes) }
        else if let link { Packet.send(bytes,on:link) {} }
    }
    public func appendVoice(_ bytes:Data) {
        guard capturing, !dictating, !bytes.isEmpty else { return }
        guard bytes.count.isMultiple(of:2) else { endVoice(cancel:true); return }
        for i in stride(from:0,to:bytes.count,by:16384) {
            write(bytes.subdata(in:i..<min(i+16384,bytes.count)))
        }
    }
    public func endVoice(cancel:Bool) {
        guard capturing else { return }
        capturing = false
        write(Data([cancel ? 1 : 0]))
    }
    private var link: NWConnection?
    private var deadline: Task<Void,Never>?
    public private(set) var failure: String?
    public init() {}

    public func send(_ request: Request, to pair: Pairing,
                     progress: @escaping Remote.Progress = { _ in },
                     done: @escaping @MainActor @Sendable (Feedback?) -> Void) {
        failure = nil
        guard pair.key.count == 32, pair.port > 0, let port = NWEndpoint.Port(rawValue: pair.port),
              let data = try? JSONEncoder().encode(request) else {
            failure = "配对信息无效，请重新扫码"
            done(nil)
            return
        }
        deadline?.cancel()
        link?.cancel()
        switch request {
        case .live: voiceQueue = []; capturing = true; dictating = false
        case .dictation: voiceQueue = []; capturing = true; dictating = true
        default: voiceQueue = nil; capturing = false; dictating = false
        }
        let connection = NWConnection(host:.init(pair.host), port:port, using:Pairing.parameters(key:pair.key))
        link = connection
        let complete: RemoteCompletion = { [weak self, weak connection] reply, error in
            guard let self, let connection, self.link === connection else { return }
            self.deadline?.cancel()
            self.deadline = nil
            self.link = nil
            self.voiceQueue = nil
            self.capturing = false
            self.failure = error
            connection.cancel()
            done(reply)
        }
        let offline = "连不上 Mac。请确认 Mac 已唤醒、家庭助手在运行、两端同一网络。地址或配对码变更后请重新扫码。"
        arm(seconds:5, message:offline, complete:complete)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor in
                guard let self, let connection, self.link === connection else { return }
                switch state {
                case .ready:
                    self.arm(seconds:8,message:"Mac 已连接但未回执，请检查家庭助手。",complete:complete)
                    Packet.send(data,on:connection) { [weak self] in
                        Task { @MainActor in self?.receive(connection, progress:progress, complete:complete) }
                    }
                    if let frames = self.voiceQueue {
                        self.voiceQueue = nil
                        for frame in frames { Packet.send(frame,on:connection) {} }
                    }
                case .failed(let error):
                    if case .tls = error { complete(nil,"配对验证失败，请在 Mac 打开配对码并重新扫码。") }
                    else { complete(nil,offline) }
                case .cancelled: complete(nil,offline)
                default: break
                }
            }
        }
        connection.start(queue:.main)
    }

    private typealias RemoteCompletion = @MainActor @Sendable (Feedback?, String?) -> Void

    private func arm(seconds: Int, message: String, complete: @escaping RemoteCompletion) {
        deadline?.cancel()
        deadline = Task {
            do { try await Task.sleep(for:.seconds(seconds)) } catch { return }
            complete(nil,message)
        }
    }

    private func receive(_ connection: NWConnection, progress: @escaping Remote.Progress,
                         complete: @escaping RemoteCompletion) {
        guard link === connection else { return }
        Packet.receive(on:connection,limit:32768) { [weak self] bytes in
            Task { @MainActor in
                guard let self, self.link === connection else { return }
                guard let feedback = try? JSONDecoder().decode(Feedback.self,from:bytes) else {
                    complete(nil,"回执格式不正确，请更新家庭遥控")
                    return
                }
                if feedback.inProgress == true {
                    self.arm(seconds:28,message:"Mac 处理超时，请查看最后一步结果，避免重复提交。",complete:complete)
                    progress(feedback)
                    self.receive(connection,progress:progress,complete:complete)
                } else { complete(feedback,nil) }
            }
        }
    }
}

extension Pairing {
    public static func isLAN(_ host: String) -> Bool {
        guard IPv4Address(host) != nil else { return false }
        return host.hasPrefix("192.168.") || host.hasPrefix("10.") ||
            (16...31).contains(where: { host.hasPrefix("172.\($0).") })
    }
}

public enum SceneLink {
    public static func url(for name:String) -> URL? {
        guard !name.isEmpty, name.count <= 63, !name.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else { return nil }
        var link = URLComponents()
        link.scheme = "shortcuts"
        link.host = "run-shortcut"
        link.queryItems = [.init(name:"name",value:name)]
        return link.url
    }
}
