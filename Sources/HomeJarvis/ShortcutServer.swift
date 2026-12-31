import Foundation
import Network
import JarvisLink
import JarvisCore

/// A single HTTP request per connection. Only the small JSON format used by Shortcuts is accepted.
enum ShortcutRequest: Equatable {
    case incomplete, reject(Int), command(String)

    static func parse(_ data: Data, token: String) -> Self {
        struct Payload: Decodable { let text: String }
        guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > 8192 ? .reject(431) : .incomplete
        }
        guard boundary.lowerBound <= 8192,
              let head = String(data: data[..<boundary.lowerBound], encoding: .utf8) else { return .reject(400) }
        let lines = head.components(separatedBy: "\r\n")
        guard lines.first == "POST /command HTTP/1.1" || lines.first == "POST /command HTTP/1.0" else {
            return .reject(404)
        }
        var fields = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { return .reject(400) }
            let name = line[..<colon].lowercased()
            guard !name.contains(where: { $0.isWhitespace }), fields[name] == nil else { return .reject(400) }
            fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard fields["x-jarvis-token"] == token else { return .reject(401) }
        guard fields["transfer-encoding"] == nil,
              fields["content-type"]?.lowercased().components(separatedBy: ";").first == "application/json",
              let length = fields["content-length"], !length.isEmpty,
              length.utf8.allSatisfy({ (48...57).contains($0) }), let size = Int(length) else { return .reject(400) }
        guard size <= 2048 else { return .reject(413) }
        let body = data[boundary.upperBound...]
        guard body.count >= size else { return .incomplete }
        guard body.count == size, let payload = try? JSONDecoder().decode(Payload.self, from: body) else {
            return .reject(400)
        }
        return .command(payload.text)
    }
}

struct HomeSubnet {
    let address: UInt32
    let mask: UInt32

    init?(host: String) {
        guard Pairing.isLAN(host), let ip = Self.ip(host) else { return nil }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var node = head
        while let current = node {
            let entry = current.pointee
            node = entry.ifa_next
            guard String(cString: entry.ifa_name).hasPrefix("en"),
                  let addr = entry.ifa_addr, addr.pointee.sa_family == AF_INET,
                  let netmask = entry.ifa_netmask,
                  UnsafeRawPointer(addr).load(as: sockaddr_in.self).sin_addr.s_addr == ip else { continue }
            address = ip
            mask = UnsafeRawPointer(netmask).load(as: sockaddr_in.self).sin_addr.s_addr
            guard mask != 0 else { return nil }
            return
        }
        return nil
    }

    private static func ip(_ text: String) -> UInt32? {
        var ip = in_addr()
        guard inet_pton(AF_INET, text, &ip) == 1 else { return nil }
        return ip.s_addr
    }

    func allows(_ host: String) -> Bool {
        guard Pairing.isLAN(host), let peer = Self.ip(host) else { return false }
        return peer & mask == address & mask
    }
}

@MainActor
final class ShortcutServer {
    nonisolated static let port: UInt16 = 8787
    struct Session {
        let host: String
        let token: String
        let expires: Date
        var url: String { "http://\(host):\(ShortcutServer.port)/command" }
    }

    private var listener: NWListener?
    private var connections = [ObjectIdentifier: NWConnection]()
    private var pairedIP: String?
    private var expiry: Task<Void, Never>?
    private var session: Session?
    private var handle: (@MainActor (String) async -> String)?

    func stop() {
        expiry?.cancel()
        expiry = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        session = nil
        pairedIP = nil
        handle = nil
    }

    private func renew(_ host: String, _ server: NWListener,
                       _ state: @escaping @MainActor @Sendable (Session?, String) -> Void) {
        expiry?.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        pairedIP = nil
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let token = String((0..<16).map { _ in alphabet.randomElement()! })
        let session = Session(host: host, token: token, expires: Date().addingTimeInterval(3600))
        self.session = session
        state(session, "快捷指令已就绪")
        self.expiry = Task { @MainActor [weak self, weak server] in
            do { try await Task.sleep(for: .seconds(3600)) } catch { return }
            guard let self, let server, self.listener === server else { return }
            self.stop()
            state(nil, "快捷指令已到期，请重新开启")
        }
    }

    func start(host: String, state: @escaping @MainActor @Sendable (Session?, String) -> Void,
               handle: @escaping @MainActor (String) async -> String) throws {
        if let listener, session?.host == host {
            self.handle = handle
            renew(host, listener, state)
            return
        }
        stop()
        guard let subnet = HomeSubnet(host: host) else { throw Problem.message("请选择家庭网络地址") }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .init(host), port: .init(rawValue: Self.port)!)
        parameters.allowLocalEndpointReuse = true
        let server = try NWListener(using: parameters)
        self.handle = handle
        listener = server
        server.stateUpdateHandler = { [weak self, weak server] event in
            Task { @MainActor in
                guard let self, let server, self.listener === server else { return }
                switch event {
                case .ready:
                    guard self.session == nil else { return }
                    self.renew(host, server, state)
                case .waiting(let error), .failed(let error):
                    self.stop()
                    state(nil, "快捷指令监听失败 · \(error.localizedDescription)")
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] link in
            Task { @MainActor in
                guard let self, let server, self.listener === server, self.connections.count < 6,
                      case .hostPort(.ipv4(let ip), _) = link.endpoint, subnet.allows(ip.debugDescription)
                else { link.cancel(); return }
                let id = ObjectIdentifier(link)
                self.connections[id] = link
                link.stateUpdateHandler = { [weak self] event in
                    switch event {
                    case .cancelled, .failed:
                        Task { @MainActor in self?.connections[id] = nil }
                    default: break
                    }
                }
                link.start(queue: .main)
                DispatchQueue.main.asyncAfter(deadline: .now() + 28) { link.cancel() }
                self.read(link, from: ip.debugDescription, prefix: Data())
            }
        }
        server.start(queue: .main)
    }

    private func read(_ link: NWConnection, from peer: String, prefix: Data) {
        link.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, done, error in
            Task { @MainActor in
                guard let self, self.connections[ObjectIdentifier(link)] === link,
                      let session = self.session, session.expires > Date(),
                      let chunk, !chunk.isEmpty, error == nil else { link.cancel(); return }
                let data = prefix + chunk
                switch ShortcutRequest.parse(data, token: session.token) {
                case .incomplete:
                    if done { link.cancel() } else { self.read(link, from: peer, prefix: data) }
                case .reject(let code):
                    self.send(link, code, code == 401 ? "请核对 Mac 显示的 Token" : "请使用 POST 和 JSON 文本字段 text")
                case .command(let text):
                    guard let handle = self.handle, self.pairedIP == nil || self.pairedIP == peer else {
                        self.send(link, 403, "已绑定其他设备，请在 Mac 重新开启")
                        return
                    }
                    self.pairedIP = peer
                    self.send(link, 200, await handle(text))
                }
            }
        }
    }

    private func send(_ link: NWConnection, _ status: Int, _ text: String) {
        let line = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\n"
        let headers = "Content-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\n"
        let body = line + headers + "Content-Length: \(text.utf8.count)\r\n\r\n" + text
        link.send(content: Data(body.utf8), completion: .contentProcessed { _ in link.cancel() })
    }
}
