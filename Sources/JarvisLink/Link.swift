import Foundation
import Network
import Security

public struct Pairing: Codable, Sendable, Equatable {
    public let host: String
    public let port: UInt16
    public let key: Data
    public let remoteHost: String?
    public let memberName: String?

    public init(host: String, port: UInt16, key: Data, remoteHost: String? = nil, memberName: String? = nil) {
        self.host = host
        self.port = port
        self.key = key
        let trimmedRemote = remoteHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.remoteHost = (trimmedRemote?.isEmpty == false) ? trimmedRemote : nil
        let trimmedMember = memberName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.memberName = (trimmedMember?.isEmpty == false) ? trimmedMember : nil
    }

    public static func parameters(key: Data, allowCellular: Bool = false) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("home-jarvis".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, identity as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: TLS_PSK_WITH_AES_128_GCM_SHA256)!)
        let params = NWParameters(tls: tls)
        if !allowCellular {
            params.prohibitedInterfaceTypes = [.cellular]
        }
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
                               onClose: (@Sendable () -> Void)? = nil,
                               then: @escaping @Sendable (Data) -> Void) {
        link.receive(minimumIncompleteLength: 4, maximumLength: 4) { bytes, _, _, error in
            guard error == nil, let bytes, bytes.count == 4 else { link.cancel(); onClose?(); return }
            let n = bytes.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...limit).contains(n) else { link.cancel(); onClose?(); return }
            link.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, error in
                guard error == nil, let data, data.count == n else { link.cancel(); onClose?(); return }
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
    case realtimeSession
    case imageQuestion(question: String, jpeg: Data)
}

/// Activity drives the UI and diagnostics independently of localized phrases.
public enum JarvisActivity: String, Codable, Sendable {
    case listening, thinking, looking, acting, preview, searchReady
}

// MARK: - Rich Media Downlink Attachments

public enum MediaAttachmentError: LocalizedError, Equatable, Sendable {
    case emptyData
    case exceedsImageLimit(actual: Int, limit: Int)
    case exceedsFileLimit(actual: Int, limit: Int)
    case invalidMetadata(String)

    public var errorDescription: String? {
        switch self {
        case .emptyData:
            return "附件内容为空，未发送。"
        case .exceedsImageLimit(let actual, let limit):
            let actualMB = String(format: "%.1f", Double(actual) / (1024.0 * 1024.0))
            let limitMB = String(format: "%.0f", Double(limit) / (1024.0 * 1024.0))
            return "图片体积（\(actualMB) MB）超过 \(limitMB) MB 安全上限，已拒绝发送。"
        case .exceedsFileLimit(let actual, let limit):
            let actualMB = String(format: "%.1f", Double(actual) / (1024.0 * 1024.0))
            let limitMB = String(format: "%.0f", Double(limit) / (1024.0 * 1024.0))
            return "文件体积（\(actualMB) MB）超过 \(limitMB) MB 安全上限，已拒绝发送。"
        case .invalidMetadata(let detail):
            return detail
        }
    }
}

public struct MediaAttachment: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case image
        case file
    }

    public static let maxImageBytes = 4 * 1024 * 1024
    public static let maxFileBytes = 12 * 1024 * 1024
    public static let maxUplinkPacketBytes = 6 * 1024 * 1024
    public static let maxWirePacketBytes = 18 * 1024 * 1024

    public let id: UUID
    public let kind: Kind
    public let filename: String
    public let mimeType: String
    public let byteCount: Int
    public let data: Data
    public let caption: String?

    private enum CodingKeys: String, CodingKey {
        case id, kind, filename, mimeType, byteCount, data, caption
    }

    public static func sanitizeFilename(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedPath = trimmed
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
        let noControl = String(strippedPath.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let effective = noControl.isEmpty ? fallback : noControl
        guard effective.count > 120 else { return effective }
        let ext = (effective as NSString).pathExtension
        if !ext.isEmpty && ext.count <= 12 {
            let stemMax = max(1, 120 - ext.count - 1)
            let stem = String((effective as NSString).deletingPathExtension.prefix(stemMax))
            return "\(stem).\(ext)"
        }
        return String(effective.prefix(120))
    }

    public static func sanitizeMIMEType(_ raw: String, kind: Kind) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789/+.-")
        guard !trimmed.isEmpty,
              trimmed.count <= 100,
              trimmed.contains("/"),
              trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return kind == .image ? "image/jpeg" : "application/octet-stream"
        }
        return trimmed
    }

    public static func sanitizeCaption(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return String(clean.prefix(160))
    }

    public static func maxBytes(for kind: Kind) -> Int {
        switch kind {
        case .image: maxImageBytes
        case .file: maxFileBytes
        }
    }

    public static func validated(
        id: UUID = UUID(),
        kind: Kind,
        filename: String,
        mimeType: String,
        data: Data,
        caption: String? = nil
    ) throws -> MediaAttachment {
        guard !data.isEmpty else {
            throw MediaAttachmentError.emptyData
        }
        switch kind {
        case .image:
            if data.count > maxImageBytes {
                throw MediaAttachmentError.exceedsImageLimit(actual: data.count, limit: maxImageBytes)
            }
        case .file:
            if data.count > maxFileBytes {
                throw MediaAttachmentError.exceedsFileLimit(actual: data.count, limit: maxFileBytes)
            }
        }
        let fallbackName = kind == .image ? "image.jpg" : "attachment.bin"
        return MediaAttachment(
            id: id,
            kind: kind,
            filename: sanitizeFilename(filename, fallback: fallbackName),
            mimeType: sanitizeMIMEType(mimeType, kind: kind),
            byteCount: data.count,
            data: data,
            caption: sanitizeCaption(caption)
        )
    }

    public init(
        id: UUID = UUID(),
        kind: Kind,
        filename: String,
        mimeType: String,
        byteCount: Int? = nil,
        data: Data,
        caption: String? = nil
    ) {
        let fallbackName = kind == .image ? "image.jpg" : "attachment.bin"
        self.id = id
        self.kind = kind
        self.filename = Self.sanitizeFilename(filename, fallback: fallbackName)
        self.mimeType = Self.sanitizeMIMEType(mimeType, kind: kind)
        self.byteCount = byteCount ?? data.count
        self.data = data
        self.caption = Self.sanitizeCaption(caption)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(UUID.self, forKey: .id)
        let kind = try c.decode(Kind.self, forKey: .kind)
        let filename = try c.decode(String.self, forKey: .filename)
        let mimeType = try c.decode(String.self, forKey: .mimeType)
        let byteCount = try c.decode(Int.self, forKey: .byteCount)
        let data = try c.decode(Data.self, forKey: .data)
        let caption = try c.decodeIfPresent(String.self, forKey: .caption)
        guard byteCount == data.count else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "MediaAttachment byteCount mismatch"
            ))
        }
        do {
            self = try Self.validated(
                id: id,
                kind: kind,
                filename: filename,
                mimeType: mimeType,
                data: data,
                caption: caption
            )
        } catch {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: error.localizedDescription
            ))
        }
    }

    public var formattedByteCount: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }
}

public struct Feedback: Codable, Equatable, Sendable {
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
    public let attachments: [MediaAttachment]?
    public init(_ message: String, pending: UUID? = nil, transcript: String? = nil,
                confidence: String? = nil, answer: String? = nil,
                actions: [String]? = nil, provider: String? = nil, inProgress: Bool = false, warning: Bool = false, usage:String? = nil,phoneScene:String? = nil,
                activity:JarvisActivity? = nil, observing:String? = nil,
                attachments: [MediaAttachment]? = nil) {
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
        self.attachments = (attachments?.isEmpty == false) ? attachments : nil
    }

    public func withoutAttachments() -> Feedback {
        Feedback(
            message,
            pending: pending,
            transcript: transcript,
            confidence: confidence,
            answer: answer,
            actions: actions,
            provider: provider,
            inProgress: inProgress == true,
            warning: warning == true,
            usage: usage,
            phoneScene: phoneScene,
            activity: activity,
            observing: observing,
            attachments: nil
        )
    }
}

// MARK: - Persistent Realtime Binary Frame Protocol

public enum StreamFrameKind: UInt8, Sendable, Equatable {
    case audioUp = 0x01
    case audioDown = 0x02
    case control = 0x03
    case event = 0x04
    case mediaDown = 0x05
}

public enum StreamControl: Codable, Equatable, Sendable {
    case startTalk(turnID: UUID)
    case commitTalk(turnID: UUID)
    case cancelTalk(turnID: UUID)
    case interrupt
    case textTurn(turnID: UUID, text: String, speakReply: Bool = false)
    case confirm(id: UUID)
    case cancelPending(id: UUID)
    case ping
    case imageTurn(turnID: UUID, question: String, jpeg: Data)
    case identify(memberName: String?, deviceID: String?)

    private enum CodingKeys: String, CodingKey {
        case startTalk
        case commitTalk
        case cancelTalk
        case interrupt
        case textTurn
        case confirm
        case cancelPending
        case ping
        case imageTurn
        case identify
    }

    private enum EmptyCodingKeys: CodingKey {}

    private enum TurnIDCodingKeys: String, CodingKey {
        case turnID
    }

    private enum IDCodingKeys: String, CodingKey {
        case id
    }

    private enum TextTurnCodingKeys: String, CodingKey {
        case turnID, text, speakReply
    }

    private enum ImageTurnCodingKeys: String, CodingKey {
        case turnID, question, jpeg
    }

    private enum IdentifyCodingKeys: String, CodingKey {
        case memberName, deviceID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Missing StreamControl case key"))
        }
        switch key {
        case .startTalk:
            let nested = try container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .startTalk)
            self = .startTalk(turnID: try nested.decode(UUID.self, forKey: .turnID))
        case .commitTalk:
            let nested = try container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .commitTalk)
            self = .commitTalk(turnID: try nested.decode(UUID.self, forKey: .turnID))
        case .cancelTalk:
            let nested = try container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .cancelTalk)
            self = .cancelTalk(turnID: try nested.decode(UUID.self, forKey: .turnID))
        case .interrupt:
            _ = try container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .interrupt)
            self = .interrupt
        case .textTurn:
            let nested = try container.nestedContainer(keyedBy: TextTurnCodingKeys.self, forKey: .textTurn)
            self = .textTurn(
                turnID: try nested.decode(UUID.self, forKey: .turnID),
                text: try nested.decode(String.self, forKey: .text),
                speakReply: try nested.decodeIfPresent(Bool.self, forKey: .speakReply) ?? false
            )
        case .confirm:
            let nested = try container.nestedContainer(keyedBy: IDCodingKeys.self, forKey: .confirm)
            self = .confirm(id: try nested.decode(UUID.self, forKey: .id))
        case .cancelPending:
            let nested = try container.nestedContainer(keyedBy: IDCodingKeys.self, forKey: .cancelPending)
            self = .cancelPending(id: try nested.decode(UUID.self, forKey: .id))
        case .ping:
            _ = try container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .ping)
            self = .ping
        case .imageTurn:
            let nested = try container.nestedContainer(keyedBy: ImageTurnCodingKeys.self, forKey: .imageTurn)
            self = .imageTurn(
                turnID: try nested.decode(UUID.self, forKey: .turnID),
                question: try nested.decode(String.self, forKey: .question),
                jpeg: try nested.decode(Data.self, forKey: .jpeg)
            )
        case .identify:
            let nested = try container.nestedContainer(keyedBy: IdentifyCodingKeys.self, forKey: .identify)
            self = .identify(
                memberName: try nested.decodeIfPresent(String.self, forKey: .memberName),
                deviceID: try nested.decodeIfPresent(String.self, forKey: .deviceID)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .startTalk(let turnID):
            var nested = container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .startTalk)
            try nested.encode(turnID, forKey: .turnID)
        case .commitTalk(let turnID):
            var nested = container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .commitTalk)
            try nested.encode(turnID, forKey: .turnID)
        case .cancelTalk(let turnID):
            var nested = container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .cancelTalk)
            try nested.encode(turnID, forKey: .turnID)
        case .interrupt:
            _ = container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .interrupt)
        case .textTurn(let turnID, let text, let speakReply):
            var nested = container.nestedContainer(keyedBy: TextTurnCodingKeys.self, forKey: .textTurn)
            try nested.encode(turnID, forKey: .turnID)
            try nested.encode(text, forKey: .text)
            if speakReply {
                try nested.encode(true, forKey: .speakReply)
            }
        case .confirm(let id):
            var nested = container.nestedContainer(keyedBy: IDCodingKeys.self, forKey: .confirm)
            try nested.encode(id, forKey: .id)
        case .cancelPending(let id):
            var nested = container.nestedContainer(keyedBy: IDCodingKeys.self, forKey: .cancelPending)
            try nested.encode(id, forKey: .id)
        case .ping:
            _ = container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .ping)
        case .imageTurn(let turnID, let question, let jpeg):
            var nested = container.nestedContainer(keyedBy: ImageTurnCodingKeys.self, forKey: .imageTurn)
            try nested.encode(turnID, forKey: .turnID)
            try nested.encode(question, forKey: .question)
            try nested.encode(jpeg, forKey: .jpeg)
        case .identify(let memberName, let deviceID):
            var nested = container.nestedContainer(keyedBy: IdentifyCodingKeys.self, forKey: .identify)
            try nested.encodeIfPresent(memberName, forKey: .memberName)
            try nested.encodeIfPresent(deviceID, forKey: .deviceID)
        }
    }
}

/// The phone owns the recording ID until release. A legacy interrupt has no
/// owner, so it may silence playback but must never retire a newer request.
struct PhoneTurnState {
    enum Interruption { case ignore, playbackOnly, finish }

    private(set) var activeTurnID: UUID?
    private(set) var recording = false
    private(set) var acceptsPlayback = true

    mutating func begin(_ id: UUID, recording: Bool) {
        activeTurnID = id
        self.recording = recording
        acceptsPlayback = false
    }

    mutating func end(cancel: Bool) -> StreamControl? {
        guard recording, let id = activeTurnID else { return nil }
        recording = false
        if cancel { stop() }
        return cancel ? .cancelTalk(turnID: id) : .commitTalk(turnID: id)
    }

    mutating func stop() {
        activeTurnID = nil
        recording = false
        acceptsPlayback = false
    }

    // PCM frames have no ID. Both Mac pipelines send a tagged status before
    // audio, providing a FIFO boundary even on a very short press.
    mutating func acknowledge(_ id: UUID) {
        if !recording, activeTurnID == id { acceptsPlayback = true }
    }

    mutating func interrupt(turnID: UUID?) -> Interruption {
        guard let turnID else { return .playbackOnly }
        guard turnID == activeTurnID else { return .ignore }
        stop()
        return .finish
    }
}

public enum StreamEvent: Codable, Equatable, Sendable {
    case pong
    case ready(model: String, realtimeEnabled: Bool, localVoiceEnabled: Bool = false)
    case userTranscript(turnID: UUID, text: String, isFinal: Bool)
    case assistantTranscriptDelta(turnID: UUID, delta: String)
    case assistantAudioDone(turnID: UUID)
    case toolStatus(turnID: UUID, label: String, activity: JarvisActivity, completed: Bool, observing: String?)
    case mediaAttachment(turnID: UUID, attachment: MediaAttachment)
    case turnDone(turnID: UUID, feedback: Feedback)
    case pending(id: UUID, summary: String)
    case phoneScene(name: String)
    case interrupted(turnID: UUID? = nil)
    case error(message: String)

    private enum CodingKeys: String, CodingKey {
        case pong
        case ready
        case userTranscript
        case assistantTranscriptDelta
        case assistantAudioDone
        case toolStatus
        case mediaAttachment
        case turnDone
        case pending
        case phoneScene
        case interrupted
        case error
    }

    private enum EmptyCodingKeys: CodingKey {}

    private enum ReadyCodingKeys: String, CodingKey {
        case model, realtimeEnabled, localVoiceEnabled
    }

    private enum UserTranscriptCodingKeys: String, CodingKey {
        case turnID, text, isFinal
    }

    private enum AssistantDeltaCodingKeys: String, CodingKey {
        case turnID, delta
    }

    private enum TurnIDCodingKeys: String, CodingKey {
        case turnID
    }

    private enum ToolStatusCodingKeys: String, CodingKey {
        case turnID, label, activity, completed, observing
    }

    private enum MediaAttachmentCodingKeys: String, CodingKey {
        case turnID, attachment
    }

    private enum TurnDoneCodingKeys: String, CodingKey {
        case turnID, feedback
    }

    private enum PendingCodingKeys: String, CodingKey {
        case id, summary
    }

    private enum PhoneSceneCodingKeys: String, CodingKey {
        case name
    }

    private enum ErrorCodingKeys: String, CodingKey {
        case message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Missing StreamEvent case key"))
        }
        switch key {
        case .pong:
            _ = try container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .pong)
            self = .pong
        case .ready:
            let nested = try container.nestedContainer(keyedBy: ReadyCodingKeys.self, forKey: .ready)
            let model = try nested.decode(String.self, forKey: .model)
            let realtimeEnabled = try nested.decode(Bool.self, forKey: .realtimeEnabled)
            let localVoiceEnabled = try nested.decodeIfPresent(Bool.self, forKey: .localVoiceEnabled) ?? false
            self = .ready(model: model, realtimeEnabled: realtimeEnabled, localVoiceEnabled: localVoiceEnabled)
        case .userTranscript:
            let nested = try container.nestedContainer(keyedBy: UserTranscriptCodingKeys.self, forKey: .userTranscript)
            self = .userTranscript(
                turnID: try nested.decode(UUID.self, forKey: .turnID),
                text: try nested.decode(String.self, forKey: .text),
                isFinal: try nested.decode(Bool.self, forKey: .isFinal)
            )
        case .assistantTranscriptDelta:
            let nested = try container.nestedContainer(keyedBy: AssistantDeltaCodingKeys.self, forKey: .assistantTranscriptDelta)
            self = .assistantTranscriptDelta(
                turnID: try nested.decode(UUID.self, forKey: .turnID),
                delta: try nested.decode(String.self, forKey: .delta)
            )
        case .assistantAudioDone:
            let nested = try container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .assistantAudioDone)
            self = .assistantAudioDone(turnID: try nested.decode(UUID.self, forKey: .turnID))
        case .toolStatus:
            let nested = try container.nestedContainer(keyedBy: ToolStatusCodingKeys.self, forKey: .toolStatus)
            self = .toolStatus(
                turnID: try nested.decode(UUID.self, forKey: .turnID),
                label: try nested.decode(String.self, forKey: .label),
                activity: try nested.decode(JarvisActivity.self, forKey: .activity),
                completed: try nested.decode(Bool.self, forKey: .completed),
                observing: try nested.decodeIfPresent(String.self, forKey: .observing)
            )
        case .mediaAttachment:
            let nested = try container.nestedContainer(keyedBy: MediaAttachmentCodingKeys.self, forKey: .mediaAttachment)
            self = .mediaAttachment(
                turnID: try nested.decode(UUID.self, forKey: .turnID),
                attachment: try nested.decode(MediaAttachment.self, forKey: .attachment)
            )
        case .turnDone:
            let nested = try container.nestedContainer(keyedBy: TurnDoneCodingKeys.self, forKey: .turnDone)
            self = .turnDone(
                turnID: try nested.decode(UUID.self, forKey: .turnID),
                feedback: try nested.decode(Feedback.self, forKey: .feedback)
            )
        case .pending:
            let nested = try container.nestedContainer(keyedBy: PendingCodingKeys.self, forKey: .pending)
            self = .pending(
                id: try nested.decode(UUID.self, forKey: .id),
                summary: try nested.decode(String.self, forKey: .summary)
            )
        case .phoneScene:
            let nested = try container.nestedContainer(keyedBy: PhoneSceneCodingKeys.self, forKey: .phoneScene)
            self = .phoneScene(name: try nested.decode(String.self, forKey: .name))
        case .interrupted:
            let nested = try container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .interrupted)
            self = .interrupted(turnID: try nested.decodeIfPresent(UUID.self, forKey: .turnID))
        case .error:
            let nested = try container.nestedContainer(keyedBy: ErrorCodingKeys.self, forKey: .error)
            self = .error(message: try nested.decode(String.self, forKey: .message))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pong:
            _ = container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .pong)
        case .ready(let model, let realtimeEnabled, let localVoiceEnabled):
            var nested = container.nestedContainer(keyedBy: ReadyCodingKeys.self, forKey: .ready)
            try nested.encode(model, forKey: .model)
            try nested.encode(realtimeEnabled, forKey: .realtimeEnabled)
            try nested.encode(localVoiceEnabled, forKey: .localVoiceEnabled)
        case .userTranscript(let turnID, let text, let isFinal):
            var nested = container.nestedContainer(keyedBy: UserTranscriptCodingKeys.self, forKey: .userTranscript)
            try nested.encode(turnID, forKey: .turnID)
            try nested.encode(text, forKey: .text)
            try nested.encode(isFinal, forKey: .isFinal)
        case .assistantTranscriptDelta(let turnID, let delta):
            var nested = container.nestedContainer(keyedBy: AssistantDeltaCodingKeys.self, forKey: .assistantTranscriptDelta)
            try nested.encode(turnID, forKey: .turnID)
            try nested.encode(delta, forKey: .delta)
        case .assistantAudioDone(let turnID):
            var nested = container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .assistantAudioDone)
            try nested.encode(turnID, forKey: .turnID)
        case .toolStatus(let turnID, let label, let activity, let completed, let observing):
            var nested = container.nestedContainer(keyedBy: ToolStatusCodingKeys.self, forKey: .toolStatus)
            try nested.encode(turnID, forKey: .turnID)
            try nested.encode(label, forKey: .label)
            try nested.encode(activity, forKey: .activity)
            try nested.encode(completed, forKey: .completed)
            try nested.encodeIfPresent(observing, forKey: .observing)
        case .mediaAttachment(let turnID, let attachment):
            var nested = container.nestedContainer(keyedBy: MediaAttachmentCodingKeys.self, forKey: .mediaAttachment)
            try nested.encode(turnID, forKey: .turnID)
            try nested.encode(attachment, forKey: .attachment)
        case .turnDone(let turnID, let feedback):
            var nested = container.nestedContainer(keyedBy: TurnDoneCodingKeys.self, forKey: .turnDone)
            try nested.encode(turnID, forKey: .turnID)
            try nested.encode(feedback, forKey: .feedback)
        case .pending(let id, let summary):
            var nested = container.nestedContainer(keyedBy: PendingCodingKeys.self, forKey: .pending)
            try nested.encode(id, forKey: .id)
            try nested.encode(summary, forKey: .summary)
        case .phoneScene(let name):
            var nested = container.nestedContainer(keyedBy: PhoneSceneCodingKeys.self, forKey: .phoneScene)
            try nested.encode(name, forKey: .name)
        case .interrupted(let turnID):
            var nested = container.nestedContainer(keyedBy: TurnIDCodingKeys.self, forKey: .interrupted)
            try nested.encodeIfPresent(turnID, forKey: .turnID)
        case .error(let message):
            var nested = container.nestedContainer(keyedBy: ErrorCodingKeys.self, forKey: .error)
            try nested.encode(message, forKey: .message)
        }
    }
}

public struct StreamFrame: Equatable, Sendable {
    public let kind: StreamFrameKind
    public let payload: Data

    public init(kind: StreamFrameKind, payload: Data) {
        self.kind = kind
        self.payload = payload
    }

    public init?(wireData: Data) {
        guard let first = wireData.first, let kind = StreamFrameKind(rawValue: first) else { return nil }
        self.kind = kind
        self.payload = wireData.count > 1 ? wireData.subdata(in: 1..<wireData.count) : Data()
    }

    public func encode() -> Data {
        var bytes = Data(capacity: 1 + payload.count)
        bytes.append(kind.rawValue)
        bytes.append(payload)
        return bytes
    }

    public static func audioUp(_ pcm: Data) -> Self { Self(kind: .audioUp, payload: pcm) }
    public static func audioDown(_ pcm: Data) -> Self { Self(kind: .audioDown, payload: pcm) }

    public static func control(_ value: StreamControl) throws -> Self {
        Self(kind: .control, payload: try JSONEncoder().encode(value))
    }

    private struct MediaDownHeader: Codable {
        let turnID: UUID
        let id: UUID
        let kind: MediaAttachment.Kind
        let filename: String
        let mimeType: String
        let byteCount: Int
        let caption: String?
    }

    public static func event(_ value: StreamEvent) throws -> Self {
        Self(kind: .event, payload: try JSONEncoder().encode(value))
    }

    /// Encodes a validated rich-media downlink attachment into a compact binary frame (zero base64 overhead).
    public static func mediaDown(turnID: UUID, attachment: MediaAttachment) throws -> Self {
        let validated = try MediaAttachment.validated(
            id: attachment.id,
            kind: attachment.kind,
            filename: attachment.filename,
            mimeType: attachment.mimeType,
            data: attachment.data,
            caption: attachment.caption
        )
        let header = MediaDownHeader(
            turnID: turnID,
            id: validated.id,
            kind: validated.kind,
            filename: validated.filename,
            mimeType: validated.mimeType,
            byteCount: validated.byteCount,
            caption: validated.caption
        )
        let headerData = try JSONEncoder().encode(header)
        guard headerData.count <= 16_384 else {
            throw MediaAttachmentError.invalidMetadata("附件元数据超出限制")
        }
        var headerLen = UInt32(headerData.count).bigEndian
        var payload = Data(capacity: 4 + headerData.count + validated.data.count)
        withUnsafeBytes(of: &headerLen) { payload.append(contentsOf: $0) }
        payload.append(headerData)
        payload.append(validated.data)
        return Self(kind: .mediaDown, payload: payload)
    }

    public func decodeControl() -> StreamControl? {
        guard kind == .control else { return nil }
        return try? JSONDecoder().decode(StreamControl.self, from: payload)
    }

    public func decodeEvent() -> StreamEvent? {
        guard kind == .event else { return nil }
        return try? JSONDecoder().decode(StreamEvent.self, from: payload)
    }

    public func decodeMediaDown() -> (turnID: UUID, attachment: MediaAttachment)? {
        guard kind == .mediaDown, payload.count > 4 else { return nil }
        let headerLen = payload.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (2...16_384).contains(headerLen), payload.count > 4 + headerLen else { return nil }
        let headerSlice = payload.subdata(in: 4..<(4 + headerLen))
        guard let header = try? JSONDecoder().decode(MediaDownHeader.self, from: headerSlice) else { return nil }
        let body = payload.subdata(in: (4 + headerLen)..<payload.count)
        guard body.count == header.byteCount,
              let attachment = try? MediaAttachment.validated(
                id: header.id,
                kind: header.kind,
                filename: header.filename,
                mimeType: header.mimeType,
                data: body,
                caption: header.caption
              ) else {
            return nil
        }
        return (header.turnID, attachment)
    }
}

/// Server-side handle for an upgraded persistent TLS-PSK frame stream.
public final class RealtimeLink: @unchecked Sendable {
    public let id: ObjectIdentifier
    public let incoming: AsyncStream<StreamFrame>
    private let sendRaw: @Sendable (Data) -> Void
    private let closeLink: @Sendable () -> Void

    init(id: ObjectIdentifier, incoming: AsyncStream<StreamFrame>,
         sendRaw: @escaping @Sendable (Data) -> Void,
         closeLink: @escaping @Sendable () -> Void) {
        self.id = id
        self.incoming = incoming
        self.sendRaw = sendRaw
        self.closeLink = closeLink
    }

    public func send(_ frame: StreamFrame) {
        sendRaw(frame.encode())
    }

    public func sendAudioDown(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        send(.audioDown(pcm))
    }

    public func send(_ event: StreamEvent) {
        if case .mediaAttachment(let turnID, let attachment) = event {
            _ = sendAttachment(turnID: turnID, attachment: attachment)
            return
        }
        guard let frame = try? StreamFrame.event(event) else { return }
        send(frame)
    }

    /// Sends a validated rich-media downlink attachment via binary `.mediaDown` framing.
    /// Returns `false` and refuses to transmit if the attachment violates size caps.
    @discardableResult
    public func sendAttachment(turnID: UUID, attachment: MediaAttachment) -> Bool {
        guard let frame = try? StreamFrame.mediaDown(turnID: turnID, attachment: attachment) else {
            return false
        }
        send(frame)
        return true
    }

    public func close() {
        closeLink()
    }
}

@MainActor
public final class Remote {
    public typealias Voice = AsyncThrowingStream<Data, Error>
    public var live: (@MainActor (Voice, @escaping Progress) async -> Feedback)?
    public var dictation: (@MainActor (UUID, Voice, @escaping Progress) async -> Feedback)?
    public var realtimeSession: (@MainActor (RealtimeLink) async -> Void)?
    private var streams = [ObjectIdentifier: Voice.Continuation]()
    private var persistentStreams = [ObjectIdentifier: AsyncStream<StreamFrame>.Continuation]()
    private var persistentDeadlines = [ObjectIdentifier: Task<Void, Never>]()
    private var shortDeadlines = [ObjectIdentifier: Task<Void, Never>]()
    private let frameQueue = DispatchQueue(label: "local.homejarvis.remote.frames")
    public var persistentIdleTimeout: Duration = .seconds(65)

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
        for stream in persistentStreams.values { stream.finish() }
        persistentStreams.removeAll()
        for task in persistentDeadlines.values { task.cancel() }
        persistentDeadlines.removeAll()
        for task in shortDeadlines.values { task.cancel() }
        shortDeadlines.removeAll()
        listener?.cancel()
        listener = nil
        for link in connections.values { link.cancel() }
        connections.removeAll()
    }

    private func armPersistentWatchdog(_ link: NWConnection) {
        let id = ObjectIdentifier(link)
        persistentDeadlines[id]?.cancel()
        let timeout = persistentIdleTimeout
        persistentDeadlines[id] = Task { @MainActor [weak self, weak link] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, let link, self.connections[id] === link else { return }
            link.cancel()
        }
    }

    private func readPersistentFrames(_ link: NWConnection) {
        let id = ObjectIdentifier(link)
        Packet.receive(on: link, limit: MediaAttachment.maxUplinkPacketBytes, onClose: { [weak self] in
            Task { @MainActor in
                self?.persistentDeadlines.removeValue(forKey: id)?.cancel()
                self?.persistentStreams.removeValue(forKey: id)?.finish()
            }
        }) { [weak self] bytes in
            Task { @MainActor in
                guard let self, let input = self.persistentStreams[id] else { return }
                guard let frame = StreamFrame(wireData: bytes) else {
                    link.cancel()
                    return
                }
                self.armPersistentWatchdog(link)
                if frame.kind == .control, frame.decodeControl() == .ping {
                    if let pong = try? StreamFrame.event(.pong).encode() {
                        self.frameQueue.async { Packet.send(pong, on: link) {} }
                    }
                } else {
                    input.yield(frame)
                }
                self.readPersistentFrames(link)
            }
        }
    }

    private func upgradePersistent(_ link: NWConnection) {
        let id = ObjectIdentifier(link)
        shortDeadlines.removeValue(forKey: id)?.cancel()
        guard let handler = realtimeSession else {
            if let err = try? StreamFrame.event(.error(message: "实时语音服务未就绪")).encode() {
                Packet.send(err, on: link) { link.cancel() }
            } else {
                link.cancel()
            }
            return
        }
        let (stream, input) = AsyncStream<StreamFrame>.makeStream(bufferingPolicy: .bufferingOldest(256))
        persistentStreams[id] = input
        armPersistentWatchdog(link)
        readPersistentFrames(link)
        let queue = frameQueue
        let handle = RealtimeLink(
            id: id,
            incoming: stream,
            sendRaw: { [weak link] data in
                guard let link else { return }
                queue.async { Packet.send(data, on: link) {} }
            },
            closeLink: { [weak link] in
                link?.cancel()
            }
        )
        Task { @MainActor [weak self] in
            await handler(handle)
            self?.persistentDeadlines.removeValue(forKey: id)?.cancel()
            self?.persistentStreams.removeValue(forKey: id)?.finish()
            link.cancel()
        }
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

    public func start(host: String, port: UInt16, key: Data, remoteHost: String? = nil,
                      ready: @escaping @MainActor @Sendable (Pairing?) -> Void,
                      handle: @escaping @MainActor @Sendable (Request, @escaping Progress) async -> Feedback) throws {
        guard key.count == 32, host == "127.0.0.1" || Pairing.isLAN(host) else { throw CocoaError(.coderInvalidValue) }
        let cleanRemote = remoteHost.flatMap { Pairing.isValidRemoteHost($0) ? $0.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
        stop()
        let params = Pairing.parameters(key: key, allowCellular: cleanRemote != nil)
        params.allowLocalEndpointReuse = true
        let server: NWListener
        if cleanRemote != nil, host != "127.0.0.1" {
            // Listen across both LAN and Tailscale utun interfaces; TLS-PSK 256-bit key guards every connection.
            let nwPort: NWEndpoint.Port = port == 0 ? .any : NWEndpoint.Port(rawValue: port)!
            server = try NWListener(using: params, on: nwPort)
        } else {
            params.requiredLocalEndpoint = .hostPort(host: .init(host), port: port == 0 ? .any : .init(rawValue: port)!)
            server = try NWListener(using: params)
        }
        listener = server
        server.stateUpdateHandler = { [weak self, weak server] state in
            Task { @MainActor in
                guard let server, self?.listener === server else { return }
                switch state {
                case .ready:
                    if let port = server.port {
                        ready(Pairing(host: host, port: port.rawValue, key: key, remoteHost: cleanRemote))
                    }
                case .failed, .waiting: self?.stop(); ready(nil)
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] link in
            Task { @MainActor in
                guard let self, let server, self.listener === server, self.connections.count < 8 else {
                    link.cancel(); return
                }
                let id = ObjectIdentifier(link)
                self.connections[id] = link
                link.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .cancelled, .failed:
                        Task { @MainActor in
                            self?.shortDeadlines.removeValue(forKey: id)?.cancel()
                            self?.persistentDeadlines.removeValue(forKey: id)?.cancel()
                            self?.streams.removeValue(forKey:id)?.finish(throwing:CancellationError())
                            self?.persistentStreams.removeValue(forKey: id)?.finish()
                            self?.connections[id] = nil
                        }
                    default: break
                    }
                }
                link.start(queue: .main)
                let weakLink = link
                self.shortDeadlines[id] = Task { @MainActor [weak weakLink] in
                    do { try await Task.sleep(for: .seconds(120)) } catch { return }
                    weakLink?.cancel()
                }
                Packet.receive(on: link, limit: MediaAttachment.maxUplinkPacketBytes) { [weak self, weak server] data in
                    Task { @MainActor in
                        guard let self, let server, self.listener === server,
                              let request = try? JSONDecoder().decode(Request.self, from: data) else {
                            link.cancel(); return
                        }
                        if case .realtimeSession = request {
                            self.upgradePersistent(link)
                            return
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
    private var waitingFallback: Task<Void,Never>?
    private var currentAttemptReady = false
    public private(set) var failure: String?
    public private(set) var lastUsedRoute: PersistentClient.Route = .lan
    public var lanConnectTimeout: Duration = .milliseconds(1500)
    public var lanWaitingFallbackDelay: Duration = .milliseconds(300)
    public var remoteConnectTimeout: Duration = .seconds(5)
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
        deadline = nil
        waitingFallback?.cancel()
        waitingFallback = nil
        link?.cancel()
        link = nil
        currentAttemptReady = false
        switch request {
        case .live: voiceQueue = []; capturing = true; dictating = false
        case .dictation: voiceQueue = []; capturing = true; dictating = true
        default: voiceQueue = nil; capturing = false; dictating = false
        }
        let hasRemote = pair.remoteHost.map(Pairing.isValidRemoteHost) == true
        attemptSend(data: data, to: pair, port: port, useRemote: false, hasRemote: hasRemote,
                    progress: progress, done: done)
    }

    private func attemptSend(data: Data, to pair: Pairing, port: NWEndpoint.Port,
                             useRemote: Bool, hasRemote: Bool,
                             progress: @escaping Remote.Progress,
                             done: @escaping @MainActor @Sendable (Feedback?) -> Void) {
        deadline?.cancel()
        deadline = nil
        waitingFallback?.cancel()
        waitingFallback = nil
        link?.cancel()
        currentAttemptReady = false

        let targetHost = useRemote ? (pair.remoteHost ?? pair.host) : pair.host
        lastUsedRoute = useRemote ? .remote : .lan
        let connection = NWConnection(
            host: .init(targetHost),
            port: port,
            using: Pairing.parameters(key: pair.key, allowCellular: useRemote)
        )
        link = connection

        let offline = hasRemote
            ? "连不上 Mac。请确认 Mac 已唤醒、家庭助手在运行，以及局域网或 Tailscale 远程网络正常。"
            : "连不上 Mac。请确认 Mac 已唤醒、家庭助手在运行、两端同一网络。地址或配对码变更后请重新扫码。"

        let complete: RemoteCompletion = { [weak self, weak connection] reply, error in
            guard let self, let connection, self.link === connection else { return }
            self.deadline?.cancel()
            self.deadline = nil
            self.waitingFallback?.cancel()
            self.waitingFallback = nil
            self.link = nil
            self.currentAttemptReady = false
            self.voiceQueue = nil
            self.capturing = false
            self.failure = error
            connection.cancel()
            done(reply)
        }

        let fallbackToRemote: @MainActor @Sendable () -> Void = { [weak self, weak connection] in
            guard let self, let connection, self.link === connection, !self.currentAttemptReady, hasRemote, !useRemote else { return }
            self.deadline?.cancel()
            self.deadline = nil
            self.waitingFallback?.cancel()
            self.waitingFallback = nil
            self.link = nil
            self.currentAttemptReady = false
            connection.cancel()
            self.attemptSend(data: data, to: pair, port: port, useRemote: true, hasRemote: hasRemote,
                             progress: progress, done: done)
        }

        let connectTimeout: Duration = useRemote ? remoteConnectTimeout : (hasRemote ? lanConnectTimeout : .seconds(5))
        deadline = Task { @MainActor [weak self, weak connection] in
            do { try await Task.sleep(for: connectTimeout) } catch { return }
            guard let self, let connection, self.link === connection else { return }
            if hasRemote && !useRemote && !self.currentAttemptReady {
                fallbackToRemote()
            } else {
                complete(nil, offline)
            }
        }

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor in
                guard let self, let connection, self.link === connection else { return }
                switch state {
                case .ready:
                    self.currentAttemptReady = true
                    self.waitingFallback?.cancel()
                    self.waitingFallback = nil
                    self.arm(seconds: 8, message: "Mac 已连接但未回执，请检查家庭助手。", complete: complete)
                    Packet.send(data, on: connection) { [weak self] in
                        Task { @MainActor in self?.receive(connection, progress: progress, complete: complete) }
                    }
                    if let frames = self.voiceQueue {
                        self.voiceQueue = nil
                        for frame in frames { Packet.send(frame, on: connection) {} }
                    }
                case .waiting:
                    if hasRemote && !useRemote && !self.currentAttemptReady && self.waitingFallback == nil {
                        let delay = self.lanWaitingFallbackDelay
                        self.waitingFallback = Task { @MainActor [weak self, weak connection] in
                            do { try await Task.sleep(for: delay) } catch { return }
                            guard let self, let connection, self.link === connection, !self.currentAttemptReady else { return }
                            fallbackToRemote()
                        }
                    }
                case .failed(let error):
                    if hasRemote && !useRemote && !self.currentAttemptReady {
                        fallbackToRemote()
                    } else if case .tls = error {
                        complete(nil, "配对验证失败，请在 Mac 打开配对码并重新扫码。")
                    } else {
                        complete(nil, offline)
                    }
                case .cancelled:
                    complete(nil, offline)
                default: break
                }
            }
        }
        connection.start(queue: .main)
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
        Packet.receive(on:connection,limit:MediaAttachment.maxWirePacketBytes) { [weak self] bytes in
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

/// Persistent bidirectional TLS-PSK frame client with heartbeat and exponential backoff reconnect.
/// Audio and control frames flow through a single serial queue so startTalk -> audioUp -> commitTalk
/// remain strictly ordered without bouncing through the main actor.
@MainActor
public final class PersistentClient {
    public enum State: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
    }

    public enum Route: String, Equatable, Sendable {
        case lan
        case remote
    }

    /// Snapshot of active network interfaces reported by `NWPathMonitor`.
    public struct NetworkPathSnapshot: Equatable, Sendable {
        public let isSatisfied: Bool
        public let usesWiFiOrWired: Bool
        public let usesCellular: Bool
        public let signature: String

        public init(isSatisfied: Bool, usesWiFiOrWired: Bool, usesCellular: Bool, signature: String) {
            self.isSatisfied = isSatisfied
            self.usesWiFiOrWired = usesWiFiOrWired
            self.usesCellular = usesCellular
            self.signature = signature
        }

        public var isCellularOnly: Bool {
            isSatisfied && usesCellular && !usesWiFiOrWired
        }

        static func from(_ path: NWPath) -> NetworkPathSnapshot {
            let satisfied = path.status == .satisfied
            let wifiOrWired = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let cellular = path.usesInterfaceType(.cellular)
            let ifaceSignature = path.availableInterfaces
                .map { "\($0.name):\($0.type)" }
                .sorted()
                .joined(separator: ",")
            let sig = "\(satisfied ? "up" : "down")|\(wifiOrWired ? "lan" : "nolan")|\(cellular ? "cell" : "nocell")|\(ifaceSignature)"
            return NetworkPathSnapshot(
                isSatisfied: satisfied,
                usesWiFiOrWired: wifiOrWired,
                usesCellular: cellular,
                signature: sig
            )
        }
    }

    private final class Wire: @unchecked Sendable {
        let queue = DispatchQueue(label: "local.homejarvis.link.persistent")
        private var connection: NWConnection?
        private var ready = false
        private var buffering = false
        private var pendingFrames: [Data] = []
        private var audioDownHandler: (@Sendable (Data) -> Void)?

        func setAudioDownHandler(_ handler: (@Sendable (Data) -> Void)?) {
            queue.async { self.audioDownHandler = handler }
        }

        func beginConnecting() {
            queue.async {
                self.ready = false
                self.buffering = true
            }
        }

        func activate(_ conn: NWConnection) {
            queue.async {
                self.connection = conn
                self.ready = true
                self.buffering = false
                let queued = self.pendingFrames
                self.pendingFrames.removeAll()
                for bytes in queued {
                    Packet.send(bytes, on: conn) {}
                }
            }
        }

        func deactivate(_ conn: NWConnection?, keepBuffer: Bool = false) {
            queue.async {
                if let conn, self.connection !== conn { return }
                self.connection = nil
                self.ready = false
                if !keepBuffer {
                    self.buffering = false
                    self.pendingFrames.removeAll()
                }
            }
        }

        func sendAudioUp(_ pcm: Data) {
            guard !pcm.isEmpty else { return }
            let encoded = StreamFrame.audioUp(pcm).encode()
            queue.async {
                if self.ready, let conn = self.connection {
                    Packet.send(encoded, on: conn) {}
                } else if self.buffering, self.pendingFrames.count < 160 {
                    // Buffer up to ~5s of 24kHz PCM while handshake finishes so press-to-talk never drops initial speech.
                    self.pendingFrames.append(encoded)
                }
            }
        }

        func sendControl(_ control: StreamControl, queueIfConnecting: Bool = true) {
            guard let encoded = try? StreamFrame.control(control).encode() else { return }
            queue.async {
                if self.ready, let conn = self.connection {
                    Packet.send(encoded, on: conn) {}
                } else if queueIfConnecting && self.buffering && self.pendingFrames.count < 160 {
                    if case .cancelTalk = control {
                        // Drop queued audio frames if user cancelled before handshake completed.
                        self.pendingFrames.removeAll()
                    } else if case .ping = control {
                        return
                    } else {
                        self.pendingFrames.append(encoded)
                    }
                }
            }
        }

        func dispatchAudioDown(_ pcm: Data) {
            // Already running on or forwarded to wire queue.
            audioDownHandler?(pcm)
        }
    }

    private let wire = Wire()
    private let pathMonitorQueue = DispatchQueue(label: "local.homejarvis.link.pathmonitor")
    private var pathMonitor: NWPathMonitor?
    private var pathDebounceTask: Task<Void, Never>?
    private var currentPath: NetworkPathSnapshot?
    private var pairing: Pairing?
    private var connection: NWConnection?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var waitingFallbackTask: Task<Void, Never>?
    private var lastReceivedAt = ContinuousClock.now
    private var retryAttempt = 0
    private var shouldRun = false
    private var suspended = false

    public var heartbeatInterval: Duration = .seconds(20)
    public var staleTimeout: Duration = .seconds(45)
    public var lanProbeTimeout: Duration = .milliseconds(1500)
    public var lanWaitingFallbackDelay: Duration = .milliseconds(300)
    public var remoteProbeTimeout: Duration = .seconds(5)
    public var reconnectBaseDelay: Duration = .milliseconds(250)
    public var reconnectMaxDelay: Duration = .seconds(4)
    public var pathChangeDebounceDelay: Duration = .milliseconds(350)
    /// Exposed internally so tests can disable real OS path callbacks while exercising deterministic snapshots.
    var enableSystemPathMonitor = true

    private var preferRemoteOnNextTry = false

    public private(set) var state: State = .disconnected {
        didSet {
            if oldValue != state { onStateChange?(state) }
        }
    }
    public private(set) var activeRoute: Route = .lan {
        didSet {
            if oldValue != activeRoute { onRouteChange?(activeRoute) }
        }
    }
    public private(set) var lastError: String?

    public var onStateChange: (@MainActor @Sendable (State) -> Void)?
    public var onRouteChange: (@MainActor @Sendable (Route) -> Void)?
    public var onEvent: (@MainActor @Sendable (StreamEvent) -> Void)?
    public var onAudioDown: (@MainActor @Sendable (Data) -> Void)?

    public init() {}

    /// High-priority background callback for 24 kHz downlink PCM, avoiding main-actor hops.
    public func setAudioDownHandler(_ handler: (@Sendable (Data) -> Void)?) {
        wire.setAudioDownHandler(handler)
    }

    public func connect(to pair: Pairing) {
        guard pair.key.count == 32, pair.port > 0, NWEndpoint.Port(rawValue: pair.port) != nil else {
            lastError = "配对信息无效，请重新扫码"
            disconnect()
            return
        }
        if pairing == pair, shouldRun, !suspended, (state == .connected || state == .connecting) {
            return
        }
        pairing = pair
        shouldRun = true
        suspended = false
        retryAttempt = 0
        preferRemoteOnNextTry = currentPath?.isCellularOnly == true
        reconnectTask?.cancel()
        reconnectTask = nil
        startPathMonitorIfNeeded()
        openConnection()
    }

    /// Triggers an immediate reconnect only when disconnected; never cancels an in-flight handshake.
    public func reconnectNow() {
        guard shouldRun, !suspended, pairing != nil else { return }
        if state == .connected || state == .connecting { return }
        retryAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        startPathMonitorIfNeeded()
        openConnection()
    }

    /// Cleanly closes the socket when entering iOS background so returning to foreground never hits a half-open zombie TCP connection.
    public func suspendForBackground() {
        guard shouldRun else { return }
        suspended = true
        stopPathMonitor()
        reconnectTask?.cancel()
        reconnectTask = nil
        teardownConnection(keepBuffer: false)
        state = .disconnected
    }

    /// Immediately opens a fresh TLS-PSK session upon returning to foreground.
    public func resumeFromBackground() {
        guard shouldRun, pairing != nil else { return }
        if suspended {
            suspended = false
            retryAttempt = 0
            preferRemoteOnNextTry = currentPath?.isCellularOnly == true
            reconnectTask?.cancel()
            reconnectTask = nil
            startPathMonitorIfNeeded()
            openConnection()
            return
        }
        reconnectNow()
    }

    public func disconnect() {
        shouldRun = false
        suspended = false
        retryAttempt = 0
        stopPathMonitor()
        reconnectTask?.cancel()
        reconnectTask = nil
        teardownConnection(keepBuffer: false)
        state = .disconnected
    }

    private func startPathMonitorIfNeeded() {
        guard enableSystemPathMonitor, pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let snapshot = NetworkPathSnapshot.from(path)
            Task { @MainActor [weak self] in
                self?.handleNetworkPathUpdate(snapshot)
            }
        }
        pathMonitor = monitor
        monitor.start(queue: pathMonitorQueue)
    }

    private func stopPathMonitor() {
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    /// Debounces native `NWPathMonitor` transitions and proactively rebuilds stale sockets when
    /// switching between Wi-Fi and 5G/Tailscale instead of waiting 45–65s for heartbeat timeout.
    func handleNetworkPathUpdate(_ snapshot: NetworkPathSnapshot) {
        let previous = currentPath
        currentPath = snapshot
        guard shouldRun, !suspended, let pair = pairing else { return }
        let hasRemote = pair.remoteHost.map(Pairing.isValidRemoteHost) == true

        // First baseline callback: only intervene if we started on LAN while already cellular-only.
        if previous == nil {
            if snapshot.isCellularOnly && hasRemote && activeRoute == .lan {
                scheduleDebouncedPathSwitch(snapshot: snapshot, hasRemote: hasRemote)
            }
            return
        }
        guard previous?.signature != snapshot.signature else { return }
        scheduleDebouncedPathSwitch(snapshot: snapshot, hasRemote: hasRemote)
    }

    private func scheduleDebouncedPathSwitch(snapshot: NetworkPathSnapshot, hasRemote: Bool) {
        pathDebounceTask?.cancel()
        let delay = pathChangeDebounceDelay
        pathDebounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.shouldRun, !self.suspended else { return }
            guard self.currentPath == snapshot else { return }
            self.applyNetworkPathTransition(snapshot, hasRemote: hasRemote)
        }
    }

    private func applyNetworkPathTransition(_ snapshot: NetworkPathSnapshot, hasRemote: Bool) {
        guard shouldRun, !suspended, pairing != nil else { return }
        guard snapshot.isSatisfied else {
            lastError = "当前网络不可用，等待网络恢复…"
            teardownConnection(keepBuffer: false)
            state = .disconnected
            return
        }
        if snapshot.isCellularOnly && hasRemote {
            preferRemoteOnNextTry = true
            retryAttempt = 0
            reconnectTask?.cancel()
            reconnectTask = nil
            if activeRoute != .remote || state == .disconnected {
                lastError = "已切换蜂窝网络，正在直连远程地址…"
                teardownConnection(keepBuffer: true)
                state = .disconnected
                openConnection()
            } else {
                // Already on remote route, but interface signature changed (e.g. Tailscale utun refreshed): rebuild proactively.
                lastError = "网络已切换，正在重建远程连接…"
                teardownConnection(keepBuffer: true)
                state = .disconnected
                openConnection()
            }
            return
        }

        // Wi-Fi / wired interface available or interface switched:
        // prefer LAN when returning to Wi-Fi, and proactively rebuild stale sockets without waiting for heartbeat timeout.
        if snapshot.usesWiFiOrWired {
            preferRemoteOnNextTry = false
        }
        retryAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        lastError = snapshot.usesWiFiOrWired ? "网络已切换，正在重新连接 Mac…" : "网络变化，正在重连…"
        teardownConnection(keepBuffer: true)
        state = .disconnected
        openConnection()
    }

    /// Sends raw 24 kHz mono Int16 PCM directly on the serial wire queue.
    public nonisolated func sendAudioUp(_ pcm: Data) {
        wire.sendAudioUp(pcm)
    }

    /// Sends a control frame on the same serial wire queue as audio frames to preserve FIFO ordering.
    public nonisolated func sendControl(_ control: StreamControl, queueIfConnecting: Bool = true) {
        wire.sendControl(control, queueIfConnecting: queueIfConnecting)
    }

    private func teardownConnection(keepBuffer: Bool) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        waitingFallbackTask?.cancel()
        waitingFallbackTask = nil
        let old = connection
        connection = nil
        wire.deactivate(old, keepBuffer: keepBuffer)
        old?.cancel()
    }

    private func scheduleWaitingRemoteFallback(for conn: NWConnection) {
        guard waitingFallbackTask == nil else { return }
        let delay = lanWaitingFallbackDelay
        waitingFallbackTask = Task { @MainActor [weak self, weak conn] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, let conn, self.connection === conn, self.state == .connecting else { return }
            self.handleDrop(conn, fastFallbackToRemote: true)
        }
    }

    /// Exposed internally so unit tests can deterministically exercise the `.waiting` fast-fallback timer.
    func triggerWaitingStateForTesting() {
        guard let conn = connection, state == .connecting, activeRoute == .lan,
              pairing?.remoteHost.map(Pairing.isValidRemoteHost) == true else { return }
        lastError = "局域网不可达，正在切换远程连接…"
        scheduleWaitingRemoteFallback(for: conn)
    }

    private func openConnection() {
        teardownConnection(keepBuffer: true)
        guard shouldRun, !suspended, let pair = pairing,
              let port = NWEndpoint.Port(rawValue: pair.port),
              let upgradeBytes = try? JSONEncoder().encode(Request.realtimeSession) else {
            wire.deactivate(nil, keepBuffer: false)
            state = .disconnected
            return
        }
        let hasRemote = pair.remoteHost.map(Pairing.isValidRemoteHost) == true
        let cellularOnly = currentPath?.isCellularOnly == true
        let useRemote = hasRemote && (preferRemoteOnNextTry || cellularOnly)
        let targetHost = useRemote ? (pair.remoteHost ?? pair.host) : pair.host
        let timeout: Duration = useRemote ? remoteProbeTimeout : (hasRemote ? lanProbeTimeout : .seconds(3))

        activeRoute = useRemote ? .remote : .lan
        wire.beginConnecting()
        state = .connecting
        lastError = nil
        let conn = NWConnection(
            host: .init(targetHost),
            port: port,
            using: Pairing.parameters(key: pair.key, allowCellular: useRemote)
        )
        connection = conn

        connectTimeoutTask = Task { @MainActor [weak self, weak conn] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, let conn, self.connection === conn, self.state == .connecting else { return }
            self.lastError = useRemote ? "远程连接 Mac 超时，正在重试…" : (hasRemote ? "局域网不可达，正在切换远程连接…" : "连接 Mac 超时，正在重试…")
            self.handleDrop(conn, fastFallbackToRemote: hasRemote && !useRemote)
        }

        conn.stateUpdateHandler = { [weak self, weak conn] newState in
            Task { @MainActor in
                guard let self, let conn, self.connection === conn else { return }
                switch newState {
                case .ready:
                    self.connectTimeoutTask?.cancel()
                    self.connectTimeoutTask = nil
                    self.waitingFallbackTask?.cancel()
                    self.waitingFallbackTask = nil
                    self.retryAttempt = 0
                    self.lastReceivedAt = .now
                    let wire = self.wire
                    wire.queue.async { [weak self, weak conn] in
                        guard let conn else { return }
                        Packet.send(upgradeBytes, on: conn) {
                            Task { @MainActor in
                                guard let self, self.connection === conn else { return }
                                self.wire.activate(conn)
                                self.state = .connected
                                self.startHeartbeat(for: conn)
                                self.receiveLoop(conn)
                            }
                        }
                    }
                case .waiting:
                    if hasRemote && !useRemote {
                        self.lastError = "局域网不可达，正在切换远程连接…"
                        self.scheduleWaitingRemoteFallback(for: conn)
                    } else {
                        self.lastError = useRemote ? "等待远程网络恢复…" : "等待家庭网络恢复…"
                    }
                case .failed(let error):
                    if case .tls = error {
                        self.lastError = "配对验证失败，请在 Mac 打开配对码并重新扫码。"
                    } else {
                        self.lastError = useRemote ? "远程连接断开，正在重连…" : (hasRemote ? "局域网不可达，正在切换远程连接…" : "与 Mac 断开连接，正在重连…")
                    }
                    self.handleDrop(conn, fastFallbackToRemote: hasRemote && !useRemote)
                case .cancelled:
                    self.handleDrop(conn)
                default:
                    break
                }
            }
        }
        conn.start(queue: wire.queue)
    }

    private func startHeartbeat(for conn: NWConnection) {
        heartbeatTask?.cancel()
        let interval = heartbeatInterval
        let stale = staleTimeout
        heartbeatTask = Task { @MainActor [weak self, weak conn] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, let conn, self.connection === conn else { return }
                if self.lastReceivedAt.duration(to: .now) >= stale {
                    self.lastError = "心跳超时，正在重连…"
                    self.handleDrop(conn)
                    return
                }
                self.sendControl(.ping)
            }
        }
    }

    private func receiveLoop(_ conn: NWConnection) {
        let wire = self.wire
        Packet.receive(on: conn, limit: MediaAttachment.maxWirePacketBytes, onClose: { [weak self, weak conn] in
            Task { @MainActor in
                guard let self, let conn, self.connection === conn else { return }
                self.handleDrop(conn)
            }
        }) { [weak self, weak conn] bytes in
            guard let frame = StreamFrame(wireData: bytes) else {
                conn?.cancel()
                return
            }
            if frame.kind == .audioDown {
                wire.dispatchAudioDown(frame.payload)
                Task { @MainActor in
                    guard let self, let conn, self.connection === conn else { return }
                    self.lastReceivedAt = .now
                    self.onAudioDown?(frame.payload)
                    self.receiveLoop(conn)
                }
                return
            }
            if frame.kind == .mediaDown {
                let decoded = frame.decodeMediaDown()
                Task { @MainActor in
                    guard let self, let conn, self.connection === conn else { return }
                    self.lastReceivedAt = .now
                    if let (turnID, attachment) = decoded {
                        self.onEvent?(.mediaAttachment(turnID: turnID, attachment: attachment))
                    }
                    self.receiveLoop(conn)
                }
                return
            }
            Task { @MainActor in
                guard let self, let conn, self.connection === conn else { return }
                self.lastReceivedAt = .now
                if frame.kind == .event, let event = frame.decodeEvent() {
                    self.onEvent?(event)
                }
                self.receiveLoop(conn)
            }
        }
    }

    private func handleDrop(_ conn: NWConnection, fastFallbackToRemote: Bool = false) {
        guard connection === conn else { return }
        teardownConnection(keepBuffer: fastFallbackToRemote)
        state = .disconnected
        guard shouldRun, !suspended, let pair = pairing else { return }
        let hasRemote = pair.remoteHost.map(Pairing.isValidRemoteHost) == true
        if fastFallbackToRemote && hasRemote {
            preferRemoteOnNextTry = true
            reconnectTask?.cancel()
            reconnectTask = nil
            openConnection()
            return
        }
        if hasRemote {
            // Alternate between LAN and remote on subsequent retries so returning home automatically switches back to LAN.
            preferRemoteOnNextTry.toggle()
        } else {
            preferRemoteOnNextTry = false
        }
        let baseNanos = reconnectBaseDelay.components
        let baseSeconds = Double(baseNanos.seconds) + Double(baseNanos.attoseconds) / 1e18
        let maxNanos = reconnectMaxDelay.components
        let maxSeconds = Double(maxNanos.seconds) + Double(maxNanos.attoseconds) / 1e18
        let delay = min(maxSeconds, baseSeconds * pow(2.0, Double(min(retryAttempt, 6))))
        retryAttempt += 1
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.shouldRun else { return }
            self.openConnection()
        }
    }
}

extension Pairing {
    public static func isLAN(_ host: String) -> Bool {
        guard IPv4Address(host) != nil else { return false }
        return host.hasPrefix("192.168.") || host.hasPrefix("10.") ||
            (16...31).contains(where: { host.hasPrefix("172.\($0).") })
    }

    /// True for Tailscale CGNAT IPv4 (100.64.0.0/10), private LAN IPv4, or valid MagicDNS / domain hostnames.
    public static func isTailscaleIPv4(_ host: String) -> Bool {
        guard IPv4Address(host) != nil else { return false }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts[0] == 100 else { return false }
        return (64...127).contains(parts[1])
    }

    public static func isValidRemoteHost(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, host.count <= 253, !host.contains(where: \.isWhitespace) else { return false }
        if host == "127.0.0.1" || isLAN(host) || isTailscaleIPv4(host) { return true }
        // Standard RFC-1123 hostname / MagicDNS (e.g. mac-mini.tail12345.ts.net)
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 &&
            !label.hasPrefix("-") && !label.hasSuffix("-") &&
            label.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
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
