import Darwin
import Foundation
import Network
import Security

// MARK: - Hi-Fi Announcement Audio Preprocessing (Zero Disk I/O)

/// Prepares synthesized mono Int16 PCM speech for HomePod / HA `media_player` playback:
/// - Prepends 0.20 s leading silence and appends 0.20 s trailing silence to avoid AirPlay/pyatv syllable clipping.
/// - Gently peak-normalizes to ~88% full scale without clipping distortion.
/// - Encodes a standard 16-bit PCM RIFF/WAVE payload purely in memory.
public enum AnnouncementAudioProcessor {
    public static let defaultLeadingSilenceSeconds: Double = 0.20
    public static let defaultTrailingSilenceSeconds: Double = 0.20
    public static let defaultTargetPeakRatio: Double = 0.88
    public static let maxNormalizationGain: Double = 4.0

    public static func prepareAnnouncementWAV(
        pcm: Data,
        sampleRate: Int = LocalAudioCodec.ttsSampleRate,
        leadingSilenceSeconds: Double = defaultLeadingSilenceSeconds,
        trailingSilenceSeconds: Double = defaultTrailingSilenceSeconds,
        targetPeakRatio: Double = defaultTargetPeakRatio
    ) throws -> Data {
        let rate = max(8_000, min(96_000, sampleRate))
        let sampleCount = pcm.count / 2
        guard sampleCount > 0 else {
            throw Problem.message("语音播报音频数据为空")
        }

        let samples: [Int16] = pcm.withUnsafeBytes { raw in
            var out = [Int16]()
            out.reserveCapacity(sampleCount)
            for i in 0..<sampleCount {
                out.append(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))
            }
            return out
        }

        var peak: Int32 = 0
        for sample in samples {
            let absVal = abs(Int32(sample))
            if absVal > peak { peak = absVal }
        }

        let clampedRatio = min(0.95, max(0.1, targetPeakRatio))
        let gain: Double
        if peak > 0 {
            let targetPeak = 32767.0 * clampedRatio
            gain = min(maxNormalizationGain, targetPeak / Double(peak))
        } else {
            gain = 1.0
        }

        let leadSamples = max(0, Int((Double(rate) * max(0, leadingSilenceSeconds)).rounded()))
        let trailSamples = max(0, Int((Double(rate) * max(0, trailingSilenceSeconds)).rounded()))

        var padded = Data()
        padded.reserveCapacity((leadSamples + sampleCount + trailSamples) * 2)
        if leadSamples > 0 {
            padded.append(Data(count: leadSamples * 2))
        }
        for sample in samples {
            let scaled = (Double(sample) * gain).rounded()
            let clamped = Int16(max(Double(Int16.min), min(Double(Int16.max), scaled)))
            var le = clamped.littleEndian
            withUnsafeBytes(of: &le) { padded.append(contentsOf: $0) }
        }
        if trailSamples > 0 {
            padded.append(Data(count: trailSamples * 2))
        }

        return LocalAudioCodec.encodeWAV(pcm: padded, sampleRate: rate, channels: 1)
    }
}

// MARK: - Zero-Hardcoding LAN Route Resolver

/// Resolves the local interface IPv4 address used by macOS to reach a configured LAN host (e.g. Home Assistant)
/// via a packetless UDP `connect()` + `getsockname()` lookup, with zero hardcoded private IPs.
public enum LANRouteResolver {
    public static func resolveLocalIP(forTargetHost targetHost: String, targetPort: UInt16 = 8123) -> String? {
        let trimmed = targetHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if DataPolicy.isLoopbackHost(trimmed) {
            return "127.0.0.1"
        }

        guard let targetIPv4 = resolveTargetIPs(forHost: trimmed).first else {
            return nil
        }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = targetPort.bigEndian
        guard targetIPv4.withCString({ inet_pton(AF_INET, $0, &remote.sin_addr) }) == 1 else {
            return nil
        }

        let connectOK = withUnsafePointer(to: &remote) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connectOK else { return nil }

        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameOK = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len) == 0
            }
        }
        guard nameOK else { return nil }

        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &local.sin_addr, &buffer, socklen_t(buffer.count)) != nil else {
            return nil
        }
        let endIdx = buffer.firstIndex(of: 0) ?? buffer.endIndex
        let bytes = buffer[..<endIdx].map { UInt8(bitPattern: $0) }
        let ip = String(decoding: bytes, as: UTF8.self)
        return ip.isEmpty ? nil : ip
    }

    public static func resolveTargetIPs(forHost host: String) -> Set<String> {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return [] }
        if DataPolicy.isLoopbackHost(trimmed) {
            return ["127.0.0.1", "::1"]
        }

        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM

        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(trimmed, nil, &hints, &list) == 0, let head = list else {
            return []
        }
        defer { freeaddrinfo(head) }

        var results = Set<String>()
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let current = cursor {
            if current.pointee.ai_family == AF_INET, let addrPtr = current.pointee.ai_addr {
                var sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(buffer.count)) != nil {
                    let endIdx = buffer.firstIndex(of: 0) ?? buffer.endIndex
                    let bytes = buffer[..<endIdx].map { UInt8(bitPattern: $0) }
                    let ip = String(decoding: bytes, as: UTF8.self)
                    if !ip.isEmpty { results.insert(ip) }
                }
            }
            cursor = current.pointee.ai_next
        }
        return results
    }

    /// Normalizes peer IP strings (strips IPv4-mapped IPv6 `::ffff:` prefix and `%interface` scope).
    public static func normalizePeerIP(_ raw: String) -> String {
        var ip = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let pct = ip.firstIndex(of: "%") {
            ip = String(ip[..<pct])
        }
        if ip.hasPrefix("::ffff:") {
            ip = String(ip.dropFirst("::ffff:".count))
        }
        return ip
    }
}

// MARK: - HTTP Request & Byte-Range Parser (HEAD / GET / 206 Partial Content)

public struct LANAudioHTTPRequest: Equatable, Sendable {
    public enum Method: String, Equatable, Sendable {
        case get = "GET"
        case head = "HEAD"
    }

    public let method: Method
    public let path: String
    public let rangeHeader: String?
}

public enum LANAudioHTTPParseOutcome: Equatable, Sendable {
    case incomplete
    case parsed(LANAudioHTTPRequest)
    case unsupportedMethod
    case badRequest
}

public enum LANAudioHTTPParser {
    public static let maxHeaderBytes = 8_192

    public static func parseRequest(_ data: Data) -> LANAudioHTTPParseOutcome {
        guard data.count <= maxHeaderBytes else { return .badRequest }
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: delimiter) else {
            return .incomplete
        }
        guard let headerText = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else {
            return .badRequest
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .badRequest
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else {
            return .badRequest
        }
        let methodStr = String(parts[0]).uppercased()
        let method: LANAudioHTTPRequest.Method
        switch methodStr {
        case "GET": method = .get
        case "HEAD": method = .head
        default: return .unsupportedMethod
        }
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if name == "range" {
                    rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }
        return .parsed(LANAudioHTTPRequest(method: method, path: path, rangeHeader: rangeHeader))
    }

    public enum ByteRangeResult: Equatable, Sendable {
        case full
        case partial(ClosedRange<Int>)
        case unsatisfiable
    }

    /// Parses RFC 7233 single byte ranges (`bytes=start-end`, `bytes=start-`, `bytes=-suffix`).
    public static func parseByteRange(_ rawHeader: String?, totalLength: Int) -> ByteRangeResult {
        guard let rawHeader, !rawHeader.isEmpty else { return .full }
        guard totalLength > 0 else { return .unsatisfiable }
        let trimmed = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return .unsatisfiable }
        let spec = String(trimmed.dropFirst("bytes=".count)).trimmingCharacters(in: .whitespaces)
        // Reject multi-range specs for simplicity & safety.
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return .unsatisfiable }
        let startPart = String(spec[..<dash]).trimmingCharacters(in: .whitespaces)
        let endPart = String(spec[spec.index(after: dash)...]).trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            // Suffix range: bytes=-N
            guard let suffix = Int(endPart), suffix > 0 else { return .unsatisfiable }
            let start = max(0, totalLength - suffix)
            return .partial(start...(totalLength - 1))
        }
        guard let start = Int(startPart), start >= 0, start < totalLength else {
            return .unsatisfiable
        }
        if endPart.isEmpty {
            return .partial(start...(totalLength - 1))
        }
        guard let end = Int(endPart), end >= start else {
            return .unsatisfiable
        }
        return .partial(start...min(end, totalLength - 1))
    }

    public static func buildResponse(
        for request: LANAudioHTTPRequest,
        expectedPath: String,
        wavData: Data,
        isAvailable: Bool
    ) -> Data {
        guard request.path == expectedPath else {
            return simpleResponse(status: 404, reason: "Not Found")
        }
        guard isAvailable else {
            return simpleResponse(status: 410, reason: "Gone")
        }

        let total = wavData.count
        switch parseByteRange(request.rangeHeader, totalLength: total) {
        case .full:
            var headers = "HTTP/1.1 200 OK\r\n"
            headers += "Content-Type: audio/wav\r\n"
            headers += "Accept-Ranges: bytes\r\n"
            headers += "Content-Length: \(total)\r\n"
            headers += "Cache-Control: no-store\r\n"
            headers += "Connection: close\r\n\r\n"
            var response = Data(headers.utf8)
            if request.method == .get {
                response.append(wavData)
            }
            return response

        case .partial(let range):
            let slice = wavData[range.lowerBound...range.upperBound]
            var headers = "HTTP/1.1 206 Partial Content\r\n"
            headers += "Content-Type: audio/wav\r\n"
            headers += "Accept-Ranges: bytes\r\n"
            headers += "Content-Range: bytes \(range.lowerBound)-\(range.upperBound)/\(total)\r\n"
            headers += "Content-Length: \(slice.count)\r\n"
            headers += "Cache-Control: no-store\r\n"
            headers += "Connection: close\r\n\r\n"
            var response = Data(headers.utf8)
            if request.method == .get {
                response.append(contentsOf: slice)
            }
            return response

        case .unsatisfiable:
            var headers = "HTTP/1.1 416 Range Not Satisfiable\r\n"
            headers += "Content-Range: bytes */\(total)\r\n"
            headers += "Content-Length: 0\r\n"
            headers += "Cache-Control: no-store\r\n"
            headers += "Connection: close\r\n\r\n"
            return Data(headers.utf8)
        }
    }

    public static func simpleResponse(status: Int, reason: String) -> Data {
        let headers = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data(headers.utf8)
    }
}

// MARK: - Ephemeral In-Memory LAN WAV Broadcaster (HomePod / pyatv Compatible, Swift 6 Strict Concurrency Safe)

/// Hosts an ephemeral in-memory WAV clip on the Mac's LAN interface for Home Assistant `media_player.play_media`
/// (including Apple HomePod via `pyatv`, which requires `HEAD`, `GET`, and `Range: bytes=...` 206 Partial Content).
///
/// Security invariants:
/// - Zero disk writes: WAV data lives strictly in RAM and is wiped on invalidation.
/// - 128-bit cryptographic random hex token path (`/clip/<token>.wav`).
/// - Strict private-network peer IP check: permits RFC1918 LAN / loopback peers (supporting both HA proxy
///   and direct LAN speaker pulls such as HomePod / Sonos / XiaoAi) and hard-rejects all public internet IPs.
/// - Bounded request budget (default max 6 valid HEAD/GET/Range 206 requests per clip) and hard TTL (default 25 s).
public final class LANAudioBroadcaster: @unchecked Sendable {
    public static let defaultTTLSeconds: TimeInterval = 25.0
    public static let defaultMaxRequests: Int = 6

    /// Active handle to a published in-memory clip; call `invalidate()` when finished to release the listener immediately.
    public final class HostedClip: @unchecked Sendable {
        public let id: UUID
        public let url: URL
        public let token: String
        public let port: UInt16
        private let onInvalidate: @Sendable () -> Void
        private let stateReader: @Sendable () -> (active: Bool, served: Int, delivered: Bool)
        private let deliveryAwaiter: @Sendable () async -> Bool

        init(
            id: UUID,
            url: URL,
            token: String,
            port: UInt16,
            onInvalidate: @escaping @Sendable () -> Void,
            stateReader: @escaping @Sendable () -> (active: Bool, served: Int, delivered: Bool),
            deliveryAwaiter: @escaping @Sendable () async -> Bool
        ) {
            self.id = id
            self.url = url
            self.token = token
            self.port = port
            self.onInvalidate = onInvalidate
            self.stateReader = stateReader
            self.deliveryAwaiter = deliveryAwaiter
        }

        public var isActive: Bool { stateReader().active }
        public var servedRequests: Int { stateReader().served }
        /// True once a LAN client (HA / HomePod) has fully received the WAV audio body via GET 200 or 206.
        public var hasDeliveredAudio: Bool { stateReader().delivered }

        /// Suspends until the WAV audio body has been fully delivered to a client (`true`),
        /// or until the clip is invalidated/cancelled before delivery (`false`).
        public func waitForAudioDelivery() async -> Bool {
            await deliveryAwaiter()
        }

        public func invalidate() {
            onInvalidate()
        }
    }

    private final class SessionBox: @unchecked Sendable {
        let id = UUID()
        let token: String
        let expectedPath: String
        /// Optional explicit IP allowlist; when `nil`, permits any RFC1918 private LAN / loopback IP and blocks all public IPs.
        let allowedPeerIPs: Set<String>?
        let maxRequests: Int
        let queue: DispatchQueue

        private let lock = NSLock()
        private var wavData: Data?
        private var listener: NWListener?
        private var connections = [ObjectIdentifier: NWConnection]()
        private var ttlTimer: DispatchSourceTimer?
        private var servedCount = 0
        private var deliveredAudio = false
        private var deliveredBytesTotal = 0
        private var deliveryWaiters = [UUID: CheckedContinuation<Bool, Never>]()
        private var invalidated = false
        private var readyResumed = false

        init(
            token: String,
            wavData: Data,
            allowedPeerIPs: Set<String>?,
            maxRequests: Int,
            queue: DispatchQueue
        ) {
            self.token = token
            self.expectedPath = "/clip/\(token).wav"
            self.wavData = wavData
            self.allowedPeerIPs = allowedPeerIPs.map { Set($0.map(LANRouteResolver.normalizePeerIP)) }
            self.maxRequests = max(1, maxRequests)
            self.queue = queue
        }

        func attach(listener: NWListener, ttlSeconds: TimeInterval, onExpire: @escaping @Sendable () -> Void) {
            lock.withLock {
                self.listener = listener
                let timer = DispatchSource.makeTimerSource(queue: queue)
                let delayMs = max(50, Int((ttlSeconds * 1000.0).rounded()))
                timer.schedule(deadline: .now() + .milliseconds(delayMs))
                timer.setEventHandler {
                    onExpire()
                }
                self.ttlTimer = timer
                timer.resume()
            }
        }

        func markReadyOnce() -> Bool {
            lock.withLock {
                guard !readyResumed else { return false }
                readyResumed = true
                return true
            }
        }

        func snapshotState() -> (active: Bool, served: Int, delivered: Bool) {
            lock.withLock {
                (!invalidated && wavData != nil, servedCount, deliveredAudio)
            }
        }

        func waitForAudioDelivery() async -> Bool {
            let waiterID = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: Bool? = lock.withLock {
                        if deliveredAudio { return true }
                        if invalidated || wavData == nil { return false }
                        deliveryWaiters[waiterID] = continuation
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Bool, Never>? = lock.withLock {
                    deliveryWaiters.removeValue(forKey: waiterID)
                }
                cancelled?.resume(returning: false)
            }
        }

        func recordCompletedGetDelivery(bytesSent: Int, reachedEnd: Bool, totalLength: Int) {
            let waitersToResume: [CheckedContinuation<Bool, Never>] = lock.withLock {
                guard !deliveredAudio else { return [] }
                deliveredBytesTotal += max(0, bytesSent)
                if reachedEnd || (totalLength > 0 && deliveredBytesTotal >= totalLength) {
                    deliveredAudio = true
                    let list = Array(deliveryWaiters.values)
                    deliveryWaiters.removeAll()
                    return list
                }
                return []
            }
            for waiter in waitersToResume {
                waiter.resume(returning: true)
            }
        }

        func isPeerAllowed(_ peerIP: String) -> Bool {
            let normalized = LANRouteResolver.normalizePeerIP(peerIP)
            guard !normalized.isEmpty else { return false }
            // Hard safety rule: NEVER allow public internet IPs regardless of configuration.
            guard Self.isPrivateLANOrLoopbackIP(normalized) else { return false }
            guard let explicit = allowedPeerIPs else {
                return true
            }
            if explicit.contains(normalized) { return true }
            if DataPolicy.isLoopbackHost(normalized),
               explicit.contains(where: DataPolicy.isLoopbackHost) {
                return true
            }
            return false
        }

        static func isPrivateLANOrLoopbackIP(_ normalizedIP: String) -> Bool {
            if DataPolicy.isLoopbackHost(normalizedIP) { return true }
            // Reject mDNS hostnames here; TCP peer endpoints are raw numeric IPs.
            guard !normalizedIP.hasSuffix(".local") else { return false }
            return DataPolicy.isLANHost(normalizedIP)
        }

        func registerConnection(_ conn: NWConnection) -> Bool {
            lock.withLock {
                guard !invalidated, connections.count < 8 else { return false }
                connections[ObjectIdentifier(conn)] = conn
                return true
            }
        }

        func unregisterConnection(_ conn: NWConnection) {
            lock.withLock {
                _ = connections.removeValue(forKey: ObjectIdentifier(conn))
            }
        }

        /// Builds the HTTP response for a parsed request and updates the served budget atomically.
        func handleParsedRequest(_ req: LANAudioHTTPRequest) -> (response: Data, deliveryBytes: Int, reachedEnd: Bool, totalLength: Int) {
            lock.withLock {
                guard req.path == expectedPath else {
                    return (LANAudioHTTPParser.simpleResponse(status: 404, reason: "Not Found"), 0, false, 0)
                }
                guard !invalidated, let data = wavData, servedCount < maxRequests else {
                    return (LANAudioHTTPParser.simpleResponse(status: 410, reason: "Gone"), 0, false, 0)
                }
                servedCount += 1
                let response = LANAudioHTTPParser.buildResponse(
                    for: req,
                    expectedPath: expectedPath,
                    wavData: data,
                    isAvailable: true
                )
                guard req.method == .get else {
                    return (response, 0, false, data.count)
                }
                switch LANAudioHTTPParser.parseByteRange(req.rangeHeader, totalLength: data.count) {
                case .full:
                    return (response, data.count, true, data.count)
                case .partial(let range):
                    let sent = range.upperBound - range.lowerBound + 1
                    let reachedEnd = range.upperBound >= data.count - 1
                    return (response, sent, reachedEnd, data.count)
                case .unsatisfiable:
                    return (response, 0, false, data.count)
                }
            }
        }

        func invalidate() {
            let (listenerToCancel, connsToCancel, timerToCancel, pendingWaiters): (NWListener?, [NWConnection], DispatchSourceTimer?, [CheckedContinuation<Bool, Never>]) = lock.withLock {
                guard !invalidated else { return (nil, [], nil, []) }
                invalidated = true
                wavData = nil
                let l = listener
                listener = nil
                let c = Array(connections.values)
                connections.removeAll()
                let t = ttlTimer
                ttlTimer = nil
                let w = Array(deliveryWaiters.values)
                deliveryWaiters.removeAll()
                return (l, c, t, w)
            }
            timerToCancel?.cancel()
            listenerToCancel?.cancel()
            for conn in connsToCancel {
                conn.cancel()
            }
            for waiter in pendingWaiters {
                waiter.resume(returning: false)
            }
        }
    }

    private let queue = DispatchQueue(label: "local.homejarvis.lan-audio-broadcaster")
    private let lock = NSLock()
    private var activeSessions = [UUID: SessionBox]()

    public init() {}

    deinit {
        stopAll()
    }

    public var activeSessionCount: Int {
        lock.withLock { activeSessions.count }
    }

    public func stopAll() {
        let sessions = lock.withLock { () -> [SessionBox] in
            let list = Array(activeSessions.values)
            activeSessions.removeAll()
            return list
        }
        for session in sessions {
            session.invalidate()
        }
    }

    /// Pure helper exposed for unit tests to verify the private LAN / loopback peer IP gate.
    public static func isAllowedLANPeerIP(_ peerIP: String, explicitAllowlist: Set<String>? = nil) -> Bool {
        let normalized = LANRouteResolver.normalizePeerIP(peerIP)
        guard !normalized.isEmpty, SessionBox.isPrivateLANOrLoopbackIP(normalized) else {
            return false
        }
        guard let explicitAllowlist else { return true }
        let normalizedSet = Set(explicitAllowlist.map(LANRouteResolver.normalizePeerIP))
        if normalizedSet.contains(normalized) { return true }
        if DataPolicy.isLoopbackHost(normalized), normalizedSet.contains(where: DataPolicy.isLoopbackHost) {
            return true
        }
        return false
    }

    /// Publishes an in-memory WAV payload on an ephemeral TCP port reachable by RFC1918 LAN / loopback peers
    /// (or an explicit private-IP subset when `allowedPeerIPs` is specified). Public internet peers are always rejected.
    public func publish(
        wavData: Data,
        allowedPeerIPs: Set<String>? = nil,
        advertisedHost: String,
        ttlSeconds: TimeInterval = LANAudioBroadcaster.defaultTTLSeconds,
        maxRequests: Int = LANAudioBroadcaster.defaultMaxRequests
    ) async throws -> HostedClip {
        guard !wavData.isEmpty else {
            throw Problem.message("播报音频为空，无法发布")
        }
        let cleanHost = advertisedHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, DataPolicy.isLANHost(cleanHost) else {
            throw Problem.message("无法确定有效的局域网播报主机地址")
        }
        if let allowedPeerIPs, allowedPeerIPs.isEmpty {
            throw Problem.message("缺少允许访问播报音频的局域网目标 IP")
        }

        let token = Self.generateRandomHexToken(byteCount: 16)
        let box = SessionBox(
            token: token,
            wavData: wavData,
            allowedPeerIPs: allowedPeerIPs,
            maxRequests: maxRequests,
            queue: queue
        )

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if DataPolicy.isLoopbackHost(cleanHost) {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        } else {
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(cleanHost), port: .any)
        }

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw Problem.message("无法启动本地临时播报监听：\(error.localizedDescription)")
        }

        lock.withLock {
            activeSessions[box.id] = box
        }

        let cleanup: @Sendable () -> Void = { [weak self, box] in
            box.invalidate()
            if let self {
                self.lock.withLock {
                    _ = self.activeSessions.removeValue(forKey: box.id)
                }
            }
        }

        box.attach(listener: listener, ttlSeconds: ttlSeconds, onExpire: cleanup)

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard box.markReadyOnce() else { return }
                    if let port = listener.port?.rawValue, port > 0 {
                        continuation.resume(returning: port)
                    } else {
                        cleanup()
                        continuation.resume(throwing: Problem.message("临时播报端口分配失败"))
                    }
                case .failed(let error):
                    guard box.markReadyOnce() else { return }
                    cleanup()
                    continuation.resume(throwing: Problem.message("临时播报监听启动失败：\(error.localizedDescription)"))
                case .cancelled:
                    guard box.markReadyOnce() else { return }
                    continuation.resume(throwing: Problem.message("临时播报监听已取消"))
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [box] connection in
                Self.handleIncomingConnection(connection, box: box)
            }

            listener.start(queue: queue)
        }

        guard let url = URL(string: "http://\(cleanHost):\(boundPort)/clip/\(token).wav") else {
            cleanup()
            throw Problem.message("临时播报音频地址构造失败")
        }

        return HostedClip(
            id: box.id,
            url: url,
            token: token,
            port: boundPort,
            onInvalidate: cleanup,
            stateReader: { [box] in box.snapshotState() },
            deliveryAwaiter: { [box] in await box.waitForAudioDelivery() }
        )
    }

    private static func handleIncomingConnection(_ connection: NWConnection, box: SessionBox) {
        let peerIP = extractPeerIP(from: connection.endpoint)
        guard let peerIP, box.isPeerAllowed(peerIP) else {
            connection.cancel()
            return
        }
        guard box.registerConnection(connection) else {
            connection.cancel()
            return
        }

        connection.stateUpdateHandler = { [box] state in
            switch state {
            case .cancelled, .failed:
                box.unregisterConnection(connection)
            default:
                break
            }
        }
        connection.start(queue: box.queue)
        readHTTPHeader(on: connection, box: box, accumulated: Data())
    }

    private static func readHTTPHeader(on connection: NWConnection, box: SessionBox, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { chunk, _, isComplete, error in
            guard error == nil else {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let chunk, !chunk.isEmpty {
                buffer.append(chunk)
            }
            switch LANAudioHTTPParser.parseRequest(buffer) {
            case .incomplete:
                if isComplete || buffer.count >= LANAudioHTTPParser.maxHeaderBytes {
                    let bad = LANAudioHTTPParser.simpleResponse(status: 400, reason: "Bad Request")
                    connection.send(content: bad, completion: .contentProcessed { _ in connection.cancel() })
                } else {
                    readHTTPHeader(on: connection, box: box, accumulated: buffer)
                }
            case .badRequest:
                let bad = LANAudioHTTPParser.simpleResponse(status: 400, reason: "Bad Request")
                connection.send(content: bad, completion: .contentProcessed { _ in connection.cancel() })
            case .unsupportedMethod:
                let resp = LANAudioHTTPParser.simpleResponse(status: 405, reason: "Method Not Allowed")
                connection.send(content: resp, completion: .contentProcessed { _ in connection.cancel() })
            case .parsed(let request):
                let result = box.handleParsedRequest(request)
                connection.send(content: result.response, completion: .contentProcessed { error in
                    if error == nil, result.deliveryBytes > 0 {
                        box.recordCompletedGetDelivery(
                            bytesSent: result.deliveryBytes,
                            reachedEnd: result.reachedEnd,
                            totalLength: result.totalLength
                        )
                    }
                    connection.cancel()
                })
            }
        }
    }

    private static func extractPeerIP(from endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let addr):
            return addr.debugDescription
        case .ipv6(let addr):
            return addr.debugDescription
        case .name(let name, _):
            return name
        @unknown default:
            return nil
        }
    }

    public static func generateRandomHexToken(byteCount: Int = 16) -> String {
        let count = max(8, byteCount)
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
