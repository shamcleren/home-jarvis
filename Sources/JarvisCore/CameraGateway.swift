import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Generic go2rtc / LAN Camera Gateway Endpoint

/// Validated base endpoint for a generic local/LAN `go2rtc` camera gateway (zero hardcoded IPs or vendor lock-in).
/// Allows loopback/LAN `http://` or `https://`; strictly rejects embedded credentials, queries, fragments,
/// path traversal, and full API paths.
public struct CameraGatewayEndpoint: Equatable, Sendable {
    public let baseURL: URL
    public let isLoopback: Bool

    public var isLAN: Bool { DataPolicy.isLANHost(baseURL.host ?? "") }
    public var streamsURL: URL { baseURL.appending(path: "api/streams") }
    public var keychainService: String { "local.homejarvis.mac.camera." + baseURL.absoluteString }

    public func isAllowed(by policy: DataPolicy, allowLAN: Bool = false) -> Bool {
        policy.allowsCameraGateway(self, allowLAN: allowLAN)
    }

    public func validate(against policy: DataPolicy, allowLAN: Bool = false) throws {
        try policy.validateCameraGateway(self, allowLAN: allowLAN)
    }

    public func frameJPEGURL(stream: String) throws -> URL {
        let clean = stream.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidStreamName(clean) else {
            throw Problem.message("摄像头流名称无效，仅支持字母、数字、点、下划线和连字符")
        }
        guard var comps = URLComponents(url: baseURL.appending(path: "api/frame.jpeg"), resolvingAgainstBaseURL: false) else {
            throw Problem.message("摄像头抓拍地址无效")
        }
        comps.queryItems = [URLQueryItem(name: "src", value: clean)]
        guard let url = comps.url else {
            throw Problem.message("摄像头抓拍地址无效")
        }
        return url
    }

    public init(_ address: String) throws {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var parts = URLComponents(string: trimmed, encodingInvalidCharacters: false),
              let rawHost = parts.host, !rawHost.isEmpty,
              let scheme = parts.scheme?.lowercased(),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? (scheme == "https" ? 443 : 80)) else {
            throw Problem.message("请填写有效的摄像头网关地址（如 http://homeassistant.local:1984），不要包含账号、密码或查询参数")
        }

        let host = rawHost.lowercased()
        isLoopback = DataPolicy.isLoopbackHost(host)
        let isLocalNet = isLoopback || DataPolicy.isLANHost(host)
        guard scheme == "https" || (scheme == "http" && isLocalNet) else {
            throw Problem.message("摄像头网关仅允许本机/局域网 HTTP 或 HTTPS 地址")
        }

        let encodedSegments = parts.percentEncodedPath.lowercased().split(separator: "/")
        let decodedSegments = parts.path.split(separator: "/")
        let hasTraversal = encodedSegments.contains(where: Self.isTraversalSegment)
            || decodedSegments.contains(where: Self.isTraversalSegment)
            || parts.percentEncodedPath.lowercased().contains("%2f")
            || parts.percentEncodedPath.lowercased().contains("%5c")
            || parts.path.contains("\\")
        guard !hasTraversal else {
            throw Problem.message("摄像头网关地址包含非法路径跳转")
        }

        let normalizedPath = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalizedPath.hasSuffix("api/frame.jpeg"),
              !normalizedPath.hasSuffix("api/streams"),
              !normalizedPath.hasSuffix("frame.jpeg") else {
            throw Problem.message("请填写摄像头网关基础地址（例如 http://homeassistant.local:1984），不要包含接口路径")
        }

        parts.scheme = scheme
        parts.host = host
        parts.path = normalizedPath.isEmpty ? "" : "/" + normalizedPath
        guard let url = parts.url else {
            throw Problem.message("摄像头网关地址无效")
        }
        baseURL = url
    }

    public static func isValidStreamName(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(trimmed.count),
              trimmed == raw,
              !trimmed.contains("..") else {
            return false
        }
        return trimmed.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-")
        }
    }

    public static func isValidHACameraEntityID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline) else { return false }
        return trimmed.range(of: #"^camera\.[a-z0-9_]{1,128}$"#, options: .regularExpression) != nil
    }

    public static func isValidPrivacySwitchEntityID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline) else { return false }
        return trimmed.range(of: #"^(switch|binary_sensor|input_boolean)\.[a-z0-9_]{1,128}$"#, options: .regularExpression) != nil
    }

    public static func isValidPTZEntityID(_ raw: String, allowedDomains: Set<String> = ["text", "number", "switch", "select", "button"]) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isNewline),
              trimmed.range(of: #"^[a-z_]+\.[a-z0-9_]{1,128}$"#, options: .regularExpression) != nil,
              let domain = trimmed.split(separator: ".", maxSplits: 1).first else {
            return false
        }
        return allowedDomains.contains(String(domain))
    }

    private static func isTraversalSegment(_ segment: Substring) -> Bool {
        segment == "." || segment == ".."
            || segment == "%2e" || segment == "%2e%2e"
            || segment == ".%2e" || segment == "%2e."
    }
}

// MARK: - Camera Binding & Privacy Semantics

public enum CameraPrivacyState: Equatable, Sendable {
    case open
    case masked
    case unavailable
}

/// Generic camera configuration binding a friendly Chinese alias to a `go2rtc` stream and/or HA camera proxy.
public struct CameraBinding: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var alias: String
    public var streamName: String
    public var room: String
    /// Marks private rooms (e.g. bedroom/nursery). Restricted roles (`child`/`guest`) are always denied.
    public var privacyZone: Bool
    /// Fail-closed: only public cameras with `allowRestrictedLook == true && !privacyZone` permit `child`/`guest`.
    public var allowRestrictedLook: Bool
    /// Enables on-demand snapshot viewing (`camera_look`).
    public var canLook: Bool
    /// Optional Home Assistant `camera.*` fallback proxy entity ID (used when no `go2rtc` gateway/stream is set).
    public var haCameraEntityID: String?
    /// Optional Home Assistant privacy/power switch entity ID checked read-only before every snapshot.
    public var privacySwitchEntityID: String?
    /// Dual-semantics toggle for `privacySwitchEntityID`:
    /// - `true` (default, e.g. Xiaomi Camera 4 `switch.*_on_p_2_1`): `"off"` means camera is sleeping/masked -> refuse snapshot.
    /// - `false` (dedicated privacy-mask switch): `"on"` means privacy mask is enabled -> refuse snapshot.
    public var privacySwitchMeansCameraOn: Bool
    /// Optional explicit HA PTZ entities (auto-discovered from `privacySwitchEntityID` / `haCameraEntityID` prefix when omitted).
    public var ptzFavAreaEntityID: String?
    public var ptzActiveFavAreaEntityID: String?
    public var ptzCruiseSwitchEntityID: String?
    public var ptzCruiseModeEntityID: String?
    public var ptzCalibrateButtonEntityID: String?

    enum CodingKeys: String, CodingKey {
        case id, alias, streamName, room, privacyZone, allowRestrictedLook, canLook
        case haCameraEntityID, privacySwitchEntityID, privacySwitchMeansCameraOn
        case ptzFavAreaEntityID, ptzActiveFavAreaEntityID, ptzCruiseSwitchEntityID
        case ptzCruiseModeEntityID, ptzCalibrateButtonEntityID
    }

    public init(
        id: String = UUID().uuidString,
        alias: String,
        streamName: String = "",
        room: String = "",
        privacyZone: Bool = false,
        allowRestrictedLook: Bool = false,
        canLook: Bool = true,
        haCameraEntityID: String? = nil,
        privacySwitchEntityID: String? = nil,
        privacySwitchMeansCameraOn: Bool = true,
        ptzFavAreaEntityID: String? = nil,
        ptzActiveFavAreaEntityID: String? = nil,
        ptzCruiseSwitchEntityID: String? = nil,
        ptzCruiseModeEntityID: String? = nil,
        ptzCalibrateButtonEntityID: String? = nil
    ) {
        self.id = id
        self.alias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        self.streamName = streamName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.room = room.trimmingCharacters(in: .whitespacesAndNewlines)
        self.privacyZone = privacyZone
        self.allowRestrictedLook = allowRestrictedLook
        self.canLook = canLook
        let cleanHA = haCameraEntityID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.haCameraEntityID = (cleanHA?.isEmpty == false) ? cleanHA : nil
        let cleanPriv = privacySwitchEntityID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.privacySwitchEntityID = (cleanPriv?.isEmpty == false) ? cleanPriv : nil
        self.privacySwitchMeansCameraOn = privacySwitchMeansCameraOn
        func cleanOpt(_ raw: String?) -> String? {
            let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (t?.isEmpty == false) ? t : nil
        }
        self.ptzFavAreaEntityID = cleanOpt(ptzFavAreaEntityID)
        self.ptzActiveFavAreaEntityID = cleanOpt(ptzActiveFavAreaEntityID)
        self.ptzCruiseSwitchEntityID = cleanOpt(ptzCruiseSwitchEntityID)
        self.ptzCruiseModeEntityID = cleanOpt(ptzCruiseModeEntityID)
        self.ptzCalibrateButtonEntityID = cleanOpt(ptzCalibrateButtonEntityID)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        alias = try c.decode(String.self, forKey: .alias).trimmingCharacters(in: .whitespacesAndNewlines)
        streamName = (try c.decodeIfPresent(String.self, forKey: .streamName) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        room = (try c.decodeIfPresent(String.self, forKey: .room) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        privacyZone = try c.decodeIfPresent(Bool.self, forKey: .privacyZone) ?? false
        allowRestrictedLook = try c.decodeIfPresent(Bool.self, forKey: .allowRestrictedLook) ?? false
        canLook = try c.decodeIfPresent(Bool.self, forKey: .canLook) ?? true
        func cleanOpt(_ raw: String?) -> String? {
            let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (t?.isEmpty == false) ? t : nil
        }
        haCameraEntityID = cleanOpt(try c.decodeIfPresent(String.self, forKey: .haCameraEntityID))
        privacySwitchEntityID = cleanOpt(try c.decodeIfPresent(String.self, forKey: .privacySwitchEntityID))
        privacySwitchMeansCameraOn = try c.decodeIfPresent(Bool.self, forKey: .privacySwitchMeansCameraOn) ?? true
        ptzFavAreaEntityID = cleanOpt(try c.decodeIfPresent(String.self, forKey: .ptzFavAreaEntityID))
        ptzActiveFavAreaEntityID = cleanOpt(try c.decodeIfPresent(String.self, forKey: .ptzActiveFavAreaEntityID))
        ptzCruiseSwitchEntityID = cleanOpt(try c.decodeIfPresent(String.self, forKey: .ptzCruiseSwitchEntityID))
        ptzCruiseModeEntityID = cleanOpt(try c.decodeIfPresent(String.self, forKey: .ptzCruiseModeEntityID))
        ptzCalibrateButtonEntityID = cleanOpt(try c.decodeIfPresent(String.self, forKey: .ptzCalibrateButtonEntityID))
    }

    public var isValid: Bool {
        guard (1...32).contains(alias.count),
              !alias.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return false
        }
        let hasStream = !streamName.isEmpty
        if hasStream && !CameraGatewayEndpoint.isValidStreamName(streamName) {
            return false
        }
        let hasHA: Bool
        if let ha = haCameraEntityID {
            guard CameraGatewayEndpoint.isValidHACameraEntityID(ha) else { return false }
            hasHA = true
        } else {
            hasHA = false
        }
        guard hasStream || hasHA else { return false }
        if let priv = privacySwitchEntityID, !CameraGatewayEndpoint.isValidPrivacySwitchEntityID(priv) {
            return false
        }
        if let fav = ptzFavAreaEntityID, !CameraGatewayEndpoint.isValidPTZEntityID(fav, allowedDomains: ["text"]) {
            return false
        }
        if let active = ptzActiveFavAreaEntityID, !CameraGatewayEndpoint.isValidPTZEntityID(active, allowedDomains: ["number"]) {
            return false
        }
        if let cruise = ptzCruiseSwitchEntityID, !CameraGatewayEndpoint.isValidPTZEntityID(cruise, allowedDomains: ["switch"]) {
            return false
        }
        if let mode = ptzCruiseModeEntityID, !CameraGatewayEndpoint.isValidPTZEntityID(mode, allowedDomains: ["select"]) {
            return false
        }
        if let cal = ptzCalibrateButtonEntityID, !CameraGatewayEndpoint.isValidPTZEntityID(cal, allowedDomains: ["button"]) {
            return false
        }
        return true
    }

    /// Evaluates the Home Assistant state of `privacySwitchEntityID` under `privacySwitchMeansCameraOn`.
    public func privacyState(forHAState rawState: String) -> CameraPrivacyState {
        let lower = rawState.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "unavailable", "unknown", "":
            return .unavailable
        case "on":
            return privacySwitchMeansCameraOn ? .open : .masked
        case "off":
            return privacySwitchMeansCameraOn ? .masked : .open
        default:
            // Fail closed on unrecognized switch states.
            return .unavailable
        }
    }
}

// MARK: - UserDefaults Persistence (Zero Hardcoded IPs or Credentials)

public enum CameraSettings {
    public static let gatewayAddressKey = "jarvis.camera.gatewayAddress"
    public static let bindingsKey = "jarvis.camera.bindings"
    public static let hasKeyPreferenceKey = "jarvis.camera.hasKey"
    public static let maxBindings = 16

    public static func loadGatewayAddress(from defaults: UserDefaults = .standard) -> String {
        (defaults.string(forKey: gatewayAddressKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func saveGatewayAddress(_ address: String, to defaults: UserDefaults = .standard) {
        defaults.set(address.trimmingCharacters(in: .whitespacesAndNewlines), forKey: gatewayAddressKey)
    }

    public static func loadBindings(from defaults: UserDefaults = .standard) -> [CameraBinding] {
        guard let data = defaults.data(forKey: bindingsKey),
              let decoded = try? JSONDecoder().decode([CameraBinding].self, from: data) else {
            return []
        }
        return normalize(decoded)
    }

    public static func saveBindings(_ bindings: [CameraBinding], to defaults: UserDefaults = .standard) {
        let clean = normalize(bindings)
        if let data = try? JSONEncoder().encode(clean) {
            defaults.set(data, forKey: bindingsKey)
        }
    }

    public static func normalize(_ bindings: [CameraBinding]) -> [CameraBinding] {
        var seenAliases = Set<String>()
        var result = [CameraBinding]()
        for item in bindings {
            guard result.count < maxBindings, item.isValid else { continue }
            let key = item.alias.lowercased()
            guard seenAliases.insert(key).inserted else { continue }
            result.append(item)
        }
        return result
    }

    /// Resolves a user/model-supplied camera reference strictly against configured bindings.
    /// Never invents or guesses an unconfigured camera.
    public static func findBinding(_ rawQuery: String, in bindings: [CameraBinding]) -> CameraBinding? {
        guard !bindings.isEmpty else { return nil }
        var cleaned = rawQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
        // Strip optional trailing room annotation echoed from prompts (e.g. "主摄（客厅）" -> "主摄").
        if let idx = cleaned.range(of: "（")?.lowerBound, cleaned.hasSuffix("）") {
            cleaned = String(cleaned[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let idx = cleaned.range(of: "(")?.lowerBound, cleaned.hasSuffix(")") {
            cleaned = String(cleaned[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let compact = cleaned.filter { !$0.isWhitespace }

        if compact.isEmpty || ["摄像头", "摄像机", "监控", "相机", "画面", "default"].contains(compact.lowercased()) {
            return bindings.count == 1 ? bindings.first : nil
        }
        if let exact = bindings.first(where: { $0.alias == cleaned || $0.alias.filter { !$0.isWhitespace } == compact }) {
            return exact
        }
        let withoutDe = compact.replacingOccurrences(of: "的", with: "")
        let compactMatches = bindings.filter { $0.alias.filter { !$0.isWhitespace } == withoutDe }
        if compactMatches.count == 1 { return compactMatches[0] }

        // Strip trailing camera nouns to match by room or prefix (e.g. "客厅" / "客厅画面" -> "客厅摄像头").
        var stem = withoutDe
        for suffix in ["摄像头", "摄像机", "监控", "相机", "画面"] where stem.hasSuffix(suffix) && stem.count > suffix.count {
            stem.removeLast(suffix.count)
            break
        }
        let roomMatches = bindings.filter { binding in
            let r = binding.room.filter { !$0.isWhitespace }
            let a = binding.alias.filter { !$0.isWhitespace }
            return (!r.isEmpty && r == stem) || a.hasPrefix(stem)
        }
        if roomMatches.count == 1 { return roomMatches[0] }
        return nil
    }
}

// MARK: - Speaker Announcement Settings, Quiet Hours & Rate Limiter

public struct QuietHours: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var startHour: Int
    public var endHour: Int

    public static let `default` = QuietHours(enabled: true, startHour: 22, endHour: 7)

    public init(enabled: Bool = true, startHour: Int = 22, endHour: Int = 7) {
        self.enabled = enabled
        self.startHour = max(0, min(23, startHour))
        self.endHour = max(0, min(23, endHour))
    }

    public func isQuiet(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard enabled else { return false }
        let hour = calendar.component(.hour, from: date)
        if startHour == endHour { return false }
        if startHour < endHour {
            return hour >= startHour && hour < endHour
        }
        // Overnight range (e.g. 22:00 -> 07:00)
        return hour >= startHour || hour < endHour
    }

    public var label: String {
        guard enabled else { return "已关闭" }
        return String(format: "%02d:00–%02d:00", startHour, endHour)
    }
}

public enum SpeakerAnnouncementSettings {
    public static let defaultEntityIDKey = "jarvis.speaker.defaultAnnouncementEntityID"
    public static let quietHoursEnabledKey = "jarvis.speaker.quietHoursEnabled"
    public static let quietHoursStartHourKey = "jarvis.speaker.quietHoursStartHour"
    public static let quietHoursEndHourKey = "jarvis.speaker.quietHoursEndHour"
    public static let maxMessageLength = 80
    public static let defaultCooldownSeconds: TimeInterval = 5.0

    public static func loadDefaultEntityID(from defaults: UserDefaults = .standard) -> String {
        (defaults.string(forKey: defaultEntityIDKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func saveDefaultEntityID(_ entityID: String, to defaults: UserDefaults = .standard) {
        defaults.set(entityID.trimmingCharacters(in: .whitespacesAndNewlines), forKey: defaultEntityIDKey)
    }

    public static func loadQuietHours(from defaults: UserDefaults = .standard) -> QuietHours {
        let enabled = defaults.object(forKey: quietHoursEnabledKey) as? Bool ?? QuietHours.default.enabled
        let start = defaults.object(forKey: quietHoursStartHourKey) as? Int ?? QuietHours.default.startHour
        let end = defaults.object(forKey: quietHoursEndHourKey) as? Int ?? QuietHours.default.endHour
        return QuietHours(enabled: enabled, startHour: start, endHour: end)
    }

    public static func saveQuietHours(_ quietHours: QuietHours, to defaults: UserDefaults = .standard) {
        defaults.set(quietHours.enabled, forKey: quietHoursEnabledKey)
        defaults.set(quietHours.startHour, forKey: quietHoursStartHourKey)
        defaults.set(quietHours.endHour, forKey: quietHoursEndHourKey)
    }
}

/// Per-speaker cooldown (default 5 s) and concurrency guard preventing spam or overlapping broadcasts.
public actor SpeakerAnnouncementLimiter {
    private let cooldownSeconds: TimeInterval
    private var inFlight = Set<String>()
    private var lastCompletedAt = [String: Date]()

    public init(cooldownSeconds: TimeInterval = SpeakerAnnouncementSettings.defaultCooldownSeconds) {
        self.cooldownSeconds = max(0, cooldownSeconds)
    }

    public func acquire(entityIDs: [String], now: Date = Date()) throws {
        for entityID in entityIDs {
            if inFlight.contains(entityID) {
                throw Problem.message("该音箱正在播报中，请稍后再试。")
            }
            if cooldownSeconds > 0, let last = lastCompletedAt[entityID] {
                let elapsed = now.timeIntervalSince(last)
                if elapsed < cooldownSeconds {
                    let wait = max(1, Int((cooldownSeconds - elapsed).rounded(.up)))
                    throw Problem.message("播报太频繁了，请过 \(wait) 秒再试。")
                }
            }
        }
        for entityID in entityIDs {
            inFlight.insert(entityID)
        }
    }

    public func release(entityIDs: [String], recordCooldown: Bool = true, now: Date = Date()) {
        for entityID in entityIDs {
            inFlight.remove(entityID)
            if recordCooldown {
                lastCompletedAt[entityID] = now
            }
        }
    }

    public func reset() {
        inFlight.removeAll()
        lastCompletedAt.removeAll()
    }
}

// MARK: - Compile-Time Policy Approval Tokens

/// Compile-time approval token for on-demand camera snapshot inspection (`camera_look`).
/// Initializer is strictly `internal` so external modules cannot capture snapshots without `ExecutionPolicy`.
public struct CameraResolvedLook: Equatable, Sendable {
    public let binding: CameraBinding
    public let question: String
    public let rawUtterance: String
    public let sendPhoto: Bool

    init(binding: CameraBinding, question: String, rawUtterance: String, sendPhoto: Bool = false) {
        self.binding = binding
        self.question = question
        self.rawUtterance = rawUtterance
        self.sendPhoto = sendPhoto
    }
}

// MARK: - Generic Home Assistant Camera PTZ Protocol (Zero Hardcoded Device IDs)

/// Sanitized Home Assistant `/api/states` snapshot entry used for generic PTZ capability discovery & readback.
public struct HAEntityStateSnapshot: Equatable, Sendable {
    public let entityID: String
    public let state: String
    public let options: [String]
    public let minValue: Double?
    public let maxValue: Double?
    public let friendlyName: String?

    public init(
        entityID: String,
        state: String,
        options: [String] = [],
        minValue: Double? = nil,
        maxValue: Double? = nil,
        friendlyName: String? = nil
    ) {
        self.entityID = entityID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.state = state.trimmingCharacters(in: .whitespacesAndNewlines)
        self.options = options
        self.minValue = minValue
        self.maxValue = maxValue
        self.friendlyName = friendlyName
    }
}

extension HAEntityStateSnapshot: Decodable {
    private enum CodingKeys: String, CodingKey {
        case entity_id
        case state
        case attributes
    }

    private struct Attributes: Decodable {
        let options: [String]?
        let min: Double?
        let max: Double?
        let friendly_name: String?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .entity_id)
        let st = try c.decode(String.self, forKey: .state)
        let attrs = try c.decodeIfPresent(Attributes.self, forKey: .attributes)
        self.init(
            entityID: id,
            state: st,
            options: attrs?.options ?? [],
            minValue: attrs?.min,
            maxValue: attrs?.max,
            friendlyName: attrs?.friendly_name
        )
    }
}

/// Discovered or explicitly configured HA PTZ entities for a bound camera.
public struct CameraPTZCapabilities: Equatable, Sendable {
    public let devicePrefix: String?
    public let favAreaEntityID: String?
    public let activeFavAreaEntityID: String?
    public let cruiseSwitchEntityID: String?
    public let cruiseModeEntityID: String?
    public let calibrateButtonEntityID: String?

    public init(
        devicePrefix: String? = nil,
        favAreaEntityID: String? = nil,
        activeFavAreaEntityID: String? = nil,
        cruiseSwitchEntityID: String? = nil,
        cruiseModeEntityID: String? = nil,
        calibrateButtonEntityID: String? = nil
    ) {
        self.devicePrefix = devicePrefix
        self.favAreaEntityID = favAreaEntityID
        self.activeFavAreaEntityID = activeFavAreaEntityID
        self.cruiseSwitchEntityID = cruiseSwitchEntityID
        self.cruiseModeEntityID = cruiseModeEntityID
        self.calibrateButtonEntityID = calibrateButtonEntityID
    }

    public var hasAnyCapability: Bool {
        favAreaEntityID != nil
            || activeFavAreaEntityID != nil
            || cruiseSwitchEntityID != nil
            || cruiseModeEntityID != nil
            || calibrateButtonEntityID != nil
    }
}

public enum CameraPTZAction: String, CaseIterable, Codable, Sendable {
    case status
    case listPresets = "list_presets"
    case gotoPreset = "goto_preset"
    case startCruise = "start_cruise"
    case stopCruise = "stop_cruise"
    case calibrate

    public var isReadOnly: Bool {
        self == .status || self == .listPresets
    }

    public var isWrite: Bool {
        !isReadOnly
    }

    public var label: String {
        switch self {
        case .status: "查询云台状态"
        case .listPresets: "查询常看位置"
        case .gotoPreset: "切换常看位置"
        case .startCruise: "开启云台巡航"
        case .stopCruise: "停止云台巡航"
        case .calibrate: "云台校准"
        }
    }
}

public struct CameraPTZPreset: Equatable, Sendable {
    public let id: Int
    public let name: String

    public init(id: Int, name: String) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var displayLabel: String {
        name.isEmpty ? "\(id)号位置" : "\(id)号\(name)"
    }
}

public struct CameraPTZPayload: Codable, Equatable, Sendable {
    public let camera: String?
    public let action: CameraPTZAction
    public let preset: String?
    public let mode: String?

    public init(
        camera: String? = nil,
        action: CameraPTZAction,
        preset: String? = nil,
        mode: String? = nil
    ) {
        let cleanCam = camera?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.camera = (cleanCam?.isEmpty == false) ? cleanCam : nil
        self.action = action
        let cleanPreset = preset?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.preset = (cleanPreset?.isEmpty == false) ? cleanPreset : nil
        let cleanMode = mode?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.mode = (cleanMode?.isEmpty == false) ? cleanMode : nil
    }

    public func encodedText() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard let text = String(data: data, encoding: .utf8), text.count <= 600 else {
            throw Problem.message("云台控制参数过长，请重试。")
        }
        return text
    }

    public static func decode(from text: String) throws -> CameraPTZPayload {
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(CameraPTZPayload.self, from: data) else {
            throw Problem.message("没太听明白要怎么控制摄像头云台，麻烦再说一遍。")
        }
        return decoded
    }
}

/// Compile-time approval token for Home Assistant camera PTZ actions (`camera_ptz`).
/// Initializer is strictly `internal` so external modules cannot control camera PTZ without `ExecutionPolicy`.
public struct CameraResolvedPTZ: Equatable, Sendable {
    public let binding: CameraBinding
    public let action: CameraPTZAction
    public let preset: String?
    public let mode: String?
    public let rawUtterance: String
    public let downgradedFromQuestion: Bool

    init(
        binding: CameraBinding,
        action: CameraPTZAction,
        preset: String? = nil,
        mode: String? = nil,
        rawUtterance: String = "",
        downgradedFromQuestion: Bool = false
    ) {
        self.binding = binding
        self.action = action
        self.preset = preset
        self.mode = mode
        self.rawUtterance = rawUtterance
        self.downgradedFromQuestion = downgradedFromQuestion
    }
}

public struct CameraPTZResult: Equatable, Sendable {
    public let verified: Bool
    public let denied: Bool
    public let action: CameraPTZAction
    public let cameraAlias: String
    public let spokenReply: String
    public let detail: String
    public let presets: [CameraPTZPreset]
    public let activePresetID: Int?
    public let cruiseEnabled: Bool?
    public let cruiseMode: String?
    public let availableCruiseModes: [String]
    public let capabilities: CameraPTZCapabilities

    public init(
        verified: Bool,
        denied: Bool = false,
        action: CameraPTZAction,
        cameraAlias: String,
        spokenReply: String,
        detail: String,
        presets: [CameraPTZPreset] = [],
        activePresetID: Int? = nil,
        cruiseEnabled: Bool? = nil,
        cruiseMode: String? = nil,
        availableCruiseModes: [String] = [],
        capabilities: CameraPTZCapabilities = CameraPTZCapabilities()
    ) {
        self.verified = verified
        self.denied = denied
        self.action = action
        self.cameraAlias = cameraAlias
        self.spokenReply = spokenReply
        self.detail = detail
        self.presets = presets
        self.activePresetID = activePresetID
        self.cruiseEnabled = cruiseEnabled
        self.cruiseMode = cruiseMode
        self.availableCruiseModes = availableCruiseModes
        self.capabilities = capabilities
    }
}

/// Generic, vendor-agnostic Home Assistant PTZ capability discovery and preset parser.
/// Derives `<prefix>` dynamically from `CameraBinding.privacySwitchEntityID` (or `haCameraEntityID`)
/// and matches HA `/api/states` snapshots with zero hardcoded device IDs.
public enum CameraPTZDiscovery {
    public static let emptyPresetsGuidance = "尚未设置常看位置，可在米家 App 添加常用角度，或让我直接开启全景巡航。"

    private static let privacySuffixRegexes: [NSRegularExpression] = {
        let patterns = [
            #"_on_p_\d+_\d+$"#,
            #"_power_p_\d+_\d+$"#,
            #"_privacy_p_\d+_\d+$"#,
            #"_privacy_switch$"#,
            #"_privacy_mask$"#,
            #"_privacy$"#,
            #"_power$"#,
            #"_on$"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static let cameraSuffixRegexes: [NSRegularExpression] = {
        let patterns = [
            #"_camera_control$"#,
            #"_main_stream$"#,
            #"_sub_stream$"#,
            #"_main$"#,
            #"_sub$"#,
            #"_camera$"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    /// Extracts `<prefix>` dynamically from a `CameraBinding`'s `privacySwitchEntityID` (e.g.
    /// `switch.<prefix>_on_p_2_1` -> `<prefix>`) or falls back to `haCameraEntityID`.
    public static func extractDevicePrefix(from binding: CameraBinding) -> String? {
        if let priv = binding.privacySwitchEntityID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let dotIdx = priv.firstIndex(of: ".") {
            let objectID = String(priv[priv.index(after: dotIdx)...])
            for regex in privacySuffixRegexes {
                let range = NSRange(objectID.startIndex..<objectID.endIndex, in: objectID)
                if let match = regex.firstMatch(in: objectID, range: range),
                   let swiftRange = Range(match.range, in: objectID) {
                    let stripped = String(objectID[..<swiftRange.lowerBound])
                    if !stripped.isEmpty { return stripped }
                }
            }
            if !objectID.isEmpty { return objectID }
        }
        if let haCam = binding.haCameraEntityID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let dotIdx = haCam.firstIndex(of: ".") {
            let objectID = String(haCam[haCam.index(after: dotIdx)...])
            for regex in cameraSuffixRegexes {
                let range = NSRange(objectID.startIndex..<objectID.endIndex, in: objectID)
                if let match = regex.firstMatch(in: objectID, range: range),
                   let swiftRange = Range(match.range, in: objectID) {
                    let stripped = String(objectID[..<swiftRange.lowerBound])
                    if !stripped.isEmpty { return stripped }
                }
            }
            if !objectID.isEmpty { return objectID }
        }
        return nil
    }

    /// Discovers PTZ entities from a Home Assistant `/api/states` snapshot for `binding`.
    /// Explicit entity IDs on `binding` always take priority over auto-discovered ones.
    public static func discoverPTZCapabilities(
        for binding: CameraBinding,
        states: [HAEntityStateSnapshot]
    ) -> CameraPTZCapabilities {
        let prefix = extractDevicePrefix(from: binding)
        let idsByLower = Dictionary(uniqueKeysWithValues: states.map { ($0.entityID.lowercased(), $0.entityID) })
        let allIDs = states.map { $0.entityID.lowercased() }.sorted()

        func matchEntity(explicit: String?, domain: String, exactSuffix: String, keywords: [String]) -> String? {
            if let explicit, CameraGatewayEndpoint.isValidPTZEntityID(explicit, allowedDomains: [domain]) {
                return explicit
            }
            guard let prefix, !prefix.isEmpty else { return nil }
            let exact = "\(domain).\(prefix)\(exactSuffix)"
            if let found = idsByLower[exact] {
                return found
            }
            let head = "\(domain).\(prefix)_"
            for candidate in allIDs where candidate.hasPrefix(head) {
                let tail = String(candidate.dropFirst(head.count))
                if keywords.contains(where: { tail.contains($0) }) {
                    return idsByLower[candidate]
                }
            }
            return nil
        }

        let favArea = matchEntity(
            explicit: binding.ptzFavAreaEntityID,
            domain: "text",
            exactSuffix: "_fav_area_p_10_1",
            keywords: ["fav_area", "preset", "bookmark"]
        )
        let activeFavArea = matchEntity(
            explicit: binding.ptzActiveFavAreaEntityID,
            domain: "number",
            exactSuffix: "_active_fav_area_p_10_2",
            keywords: ["active_fav_area", "fav_area", "preset"]
        )
        let cruiseSwitch = matchEntity(
            explicit: binding.ptzCruiseSwitchEntityID,
            domain: "switch",
            exactSuffix: "_cruise_switch_p_11_1",
            keywords: ["cruise_switch", "cruise", "patrol"]
        )
        let cruiseMode = matchEntity(
            explicit: binding.ptzCruiseModeEntityID,
            domain: "select",
            exactSuffix: "_cruise_mode_p_11_6",
            keywords: ["cruise_mode", "cruise", "patrol_mode"]
        )
        let calibrate = matchEntity(
            explicit: binding.ptzCalibrateButtonEntityID,
            domain: "button",
            exactSuffix: "_ptz_calibrate_a_2_1",
            keywords: ["ptz_calibrate", "calibrate", "reset_ptz"]
        )

        return CameraPTZCapabilities(
            devicePrefix: prefix,
            favAreaEntityID: favArea,
            activeFavAreaEntityID: activeFavArea,
            cruiseSwitchEntityID: cruiseSwitch,
            cruiseModeEntityID: cruiseMode,
            calibrateButtonEntityID: calibrate
        )
    }

    /// Parses HA `fav_area` text into validated presets (`id` in 0...64).
    /// Supports JSON arrays of objects, JSON object wrappers/maps, JSON string arrays, and delimited text.
    public static func parsePresets(from raw: String) -> [CameraPTZPreset] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard !trimmed.isEmpty,
              lower != "unknown",
              lower != "unavailable",
              lower != "none",
              lower != "null",
              trimmed != "[]",
              trimmed != "{}" else {
            return []
        }

        var parsed = [CameraPTZPreset]()

        func parseInt(_ value: Any?) -> Int? {
            if let i = value as? Int { return i }
            if let d = value as? Double, d.rounded() == d { return Int(d) }
            if let s = value as? String {
                let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if let i = Int(clean) { return i }
                if let d = Double(clean), d.rounded() == d { return Int(d) }
            }
            return nil
        }

        func appendFromDictArray(_ items: [[String: Any]]) {
            for (idx, item) in items.enumerated() {
                let rawID = parseInt(item["id"])
                    ?? parseInt(item["index"])
                    ?? parseInt(item["area_id"])
                    ?? parseInt(item["fav_id"])
                    ?? parseInt(item["pos"])
                    ?? (idx + 1)
                let rawName = (item["name"] as? String)
                    ?? (item["label"] as? String)
                    ?? (item["title"] as? String)
                    ?? (item["desc"] as? String)
                    ?? ""
                let cleanName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                if (0...64).contains(rawID) {
                    parsed.append(CameraPTZPreset(id: rawID, name: cleanName.isEmpty ? "\(rawID)号位置" : cleanName))
                }
            }
        }

        func parseDelimitedToken(_ token: String, fallbackIndex: Int) -> CameraPTZPreset? {
            let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            let separators: [Character] = [":", "：", "=", "-", "."]
            for sep in separators {
                if let sepIdx = clean.firstIndex(of: sep) {
                    let left = String(clean[..<sepIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let right = String(clean[clean.index(after: sepIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let id = Int(left), (0...64).contains(id), !right.isEmpty {
                        return CameraPTZPreset(id: id, name: right)
                    }
                }
            }
            guard (0...64).contains(fallbackIndex) else { return nil }
            return CameraPTZPreset(id: fallbackIndex, name: clean)
        }

        if let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            if let dictArray = json as? [[String: Any]] {
                appendFromDictArray(dictArray)
            } else if let strArray = json as? [String] {
                for (idx, item) in strArray.enumerated() {
                    if let p = parseDelimitedToken(item, fallbackIndex: idx + 1) {
                        parsed.append(p)
                    }
                }
            } else if let dict = json as? [String: Any] {
                if let nested = (dict["areas"] ?? dict["list"] ?? dict["presets"] ?? dict["data"] ?? dict["items"]) as? [[String: Any]] {
                    appendFromDictArray(nested)
                } else if let nestedStr = (dict["areas"] ?? dict["list"] ?? dict["presets"] ?? dict["data"] ?? dict["items"]) as? [String] {
                    for (idx, item) in nestedStr.enumerated() {
                        if let p = parseDelimitedToken(item, fallbackIndex: idx + 1) {
                            parsed.append(p)
                        }
                    }
                } else {
                    for (k, v) in dict {
                        if let id = Int(k.trimmingCharacters(in: .whitespacesAndNewlines)),
                           (0...64).contains(id) {
                            if let name = v as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                parsed.append(CameraPTZPreset(id: id, name: name))
                            } else if let sub = v as? [String: Any],
                                      let name = (sub["name"] as? String ?? sub["label"] as? String),
                                      !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                parsed.append(CameraPTZPreset(id: id, name: name))
                            }
                        }
                    }
                }
            }
        } else {
            let delimiters = CharacterSet(charactersIn: ",，;；|\n\r")
            let tokens = trimmed.components(separatedBy: delimiters)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for (idx, token) in tokens.enumerated() {
                if let p = parseDelimitedToken(token, fallbackIndex: idx + 1) {
                    parsed.append(p)
                }
            }
        }

        // Deduplicate by preset ID and sort ascending.
        var byID = [Int: CameraPTZPreset]()
        for item in parsed where (0...64).contains(item.id) {
            if byID[item.id] == nil {
                byID[item.id] = item
            }
        }
        return byID.values.sorted { $0.id < $1.id }
    }

    /// Matches a user-requested preset name or numeric ID strictly against the live `presets` list.
    /// Never invents or accepts a preset ID that is not present in `presets`.
    public static func matchPreset(_ rawQuery: String, in presets: [CameraPTZPreset]) -> CameraPTZPreset? {
        guard !presets.isEmpty else { return nil }
        let cleaned = rawQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "「", with: "")
            .replacingOccurrences(of: "」", with: "")
        guard !cleaned.isEmpty else { return nil }
        let compact = cleaned.filter { !$0.isWhitespace }

        // 1. Numeric ID match (e.g. "1", "1号", "位置1", "点位1", "常看位置2").
        if let directID = Int(compact), let found = presets.first(where: { $0.id == directID }) {
            return found
        }
        let strippedNumber = compact
            .replacingOccurrences(of: "常看位置", with: "")
            .replacingOccurrences(of: "常看点位", with: "")
            .replacingOccurrences(of: "位置", with: "")
            .replacingOccurrences(of: "点位", with: "")
            .replacingOccurrences(of: "号", with: "")
        if let numID = Int(strippedNumber), let found = presets.first(where: { $0.id == numID }) {
            return found
        }

        // 2. Exact name match (case-insensitive).
        if let exact = presets.first(where: {
            $0.name.caseInsensitiveCompare(cleaned) == .orderedSame
                || $0.name.filter({ !$0.isWhitespace }).caseInsensitiveCompare(compact) == .orderedSame
        }) {
            return exact
        }

        // 3. Unique substring match (e.g. "沙发" -> "客厅沙发").
        let lowerCompact = compact.lowercased()
        let partial = presets.filter { preset in
            let p = preset.name.filter { !$0.isWhitespace }.lowercased()
            return !p.isEmpty && (p.contains(lowerCompact) || lowerCompact.contains(p))
        }
        if partial.count == 1 {
            return partial[0]
        }
        return nil
    }

    /// Dynamically matches a requested cruise mode against the real `attributes.options` exposed by HA `select`.
    public static func matchCruiseMode(_ rawMode: String, in options: [String]) -> String? {
        guard !options.isEmpty else { return nil }
        let cleaned = rawMode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let compact = cleaned.filter { !$0.isWhitespace }.lowercased()

        if let exact = options.first(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == compact
        }) {
            return exact
        }
        let containsMatches = options.filter { opt in
            let o = opt.filter { !$0.isWhitespace }.lowercased()
            return o.contains(compact) || compact.contains(o)
        }
        if containsMatches.count == 1 {
            return containsMatches[0]
        }

        // Semantic Chinese/English hints against live HA options.
        let panoramicHints = ["全景", "360", "panoramic", "all", "full", "horizontal"]
        let favoriteHints = ["定点", "常看", "收藏", "点位", "favorite", "fav", "preset", "bookmark"]
        if panoramicHints.contains(where: compact.contains) {
            if let hit = options.first(where: { opt in
                let o = opt.lowercased()
                return panoramicHints.contains(where: o.contains)
            }) {
                return hit
            }
        }
        if favoriteHints.contains(where: compact.contains) {
            if let hit = options.first(where: { opt in
                let o = opt.lowercased()
                return favoriteHints.contains(where: o.contains)
            }) {
                return hit
            }
        }
        return nil
    }
}

/// Compile-time approval token for Home Assistant `media_player` TTS announcements (`speaker_announce`).
/// Initializer is strictly `internal` so external modules cannot push audio without `ExecutionPolicy`.
public struct SpeakerResolvedAnnouncement: Equatable, Sendable {
    public let targets: [HomeBinding]
    public let message: String
    public let isBroadcast: Bool
    public let isQuietHours: Bool

    init(targets: [HomeBinding], message: String, isBroadcast: Bool, isQuietHours: Bool) {
        self.targets = targets
        self.message = message
        self.isBroadcast = isBroadcast
        self.isQuietHours = isQuietHours
    }

    public var targetNamesSummary: String {
        targets.map(\.name).joined(separator: "、")
    }
}

// MARK: - Pure In-Memory 4K JPEG Downsampler (Zero Disk I/O, Zero Third-Party Dependencies)

public enum CameraImageProcessor {
    public static let defaultMaxDimension = 1024
    public static let defaultQuality: Double = 0.76

    /// Decodes an incoming JPEG/PNG/HEIC snapshot purely in memory via `ImageIO` and downsamples it
    /// so the longest edge is `<= maxDimension` (e.g. 4K 3840x2160 -> 1280x720) and size `<= maxOutputBytes`.
    /// Never writes any temporary file to disk.
    public static func downsampleToJPEG(
        _ rawData: Data,
        maxDimension: Int = defaultMaxDimension,
        quality: Double = defaultQuality,
        maxOutputBytes: Int = VisionRouter.maxImageBytes
    ) throws -> (data: Data, width: Int, height: Int) {
        guard !rawData.isEmpty else {
            throw Problem.message("摄像头返回了空的画面数据，请稍后再试。")
        }
        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil) else {
            throw Problem.message("无法解码摄像头画面，请确认流媒体格式正常。")
        }

        let targetMax = max(64, maxDimension)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMax
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw Problem.message("摄像头画面缩放失败，请检查流解码状态。")
        }

        let clampedQuality = min(0.95, max(0.3, quality))
        let jpeg = try encodeJPEG(thumbnail, quality: clampedQuality)
        guard jpeg.count <= maxOutputBytes else {
            // Secondary lower-quality pass if a complex image still exceeds maxOutputBytes.
            let smaller = try encodeJPEG(thumbnail, quality: 0.55)
            guard smaller.count <= maxOutputBytes else {
                throw Problem.message("缩放后的摄像头画面仍超过安全上限，请调低分辨率后重试。")
            }
            return (smaller, thumbnail.width, thumbnail.height)
        }
        return (jpeg, thumbnail.width, thumbnail.height)
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) throws -> Data {
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            buffer as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw Problem.message("无法初始化内存 JPEG 编码器。")
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw Problem.message("无法编码摄像头缩放画面。")
        }
        return buffer as Data
    }
}

// MARK: - Camera Snapshot Result & Gateway Client

public struct CameraSnapshotResult: Equatable, Sendable {
    public let jpegData: Data
    public let width: Int
    public let height: Int
    public let sourceLabel: String
    public let latencyMs: Int

    public init(jpegData: Data, width: Int, height: Int, sourceLabel: String, latencyMs: Int) {
        self.jpegData = jpegData
        self.width = width
        self.height = height
        self.sourceLabel = sourceLabel
        self.latencyMs = max(0, latencyMs)
    }
}

/// Zero-dependency HTTP client for generic `go2rtc` (and optional HA `camera_proxy`) on-demand snapshot capture.
/// Enforces 15 s cold-handshake timeout, 8 MB streaming cap, `NoCloudRedirect`, `DataPolicy`, and in-memory downsampling.
public struct CameraGatewayClient: Sendable {
    public typealias StreamTransport = @Sendable (URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, Int)

    /// 15 s timeout accommodates Xiaomi Camera 4 cold P2P handshake + 4K H.265 keyframe decode (5.07s–7.72s measured).
    public static let snapshotTimeoutSeconds: TimeInterval = 15.0
    public static let streamsTimeoutSeconds: TimeInterval = 5.0
    /// Hard streaming ceiling protecting Mac memory against oversized or malformed frames.
    public static let maxRawSnapshotBytes: Int = 8 * 1024 * 1024

    private let transport: CloudBrain.Transport?
    private let streamTransport: StreamTransport?

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config, delegate: NoCloudRedirect(), delegateQueue: nil)
    }()

    public init(
        transport: CloudBrain.Transport? = nil,
        streamTransport: StreamTransport? = nil
    ) {
        self.transport = transport
        self.streamTransport = streamTransport
    }

    /// Discovers configured stream names from `GET /api/streams`, keeping only valid sanitized stream names.
    public func listStreams(
        endpoint: CameraGatewayEndpoint,
        key: String = "",
        policy: DataPolicy,
        allowLAN: Bool = false
    ) async throws -> [String] {
        try Task.checkCancellation()
        try endpoint.validate(against: policy, allowLAN: allowLAN)
        var request = URLRequest(url: endpoint.streamsURL, timeoutInterval: Self.streamsTimeoutSeconds)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        Self.applyAuthHeader(to: &request, key: key)

        let (data, status) = try await fetchBounded(request, maxBytes: 1_048_576)
        guard status == 200 else {
            throw Problem.message("摄像头网关返回 HTTP \(status)，请核对地址、端口和访问凭证。")
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Problem.message("未能解析摄像头网关的流列表。")
        }
        return root.keys.filter { CameraGatewayEndpoint.isValidStreamName($0) }.sorted()
    }

    /// Captures a single on-demand snapshot authorized by an `ExecutionPolicy`-issued `CameraResolvedLook` token,
    /// downsamples it purely in memory (<= 1280px, JPEG 0.78), and never touches disk.
    public func captureSnapshot(
        _ approved: CameraResolvedLook,
        endpoint: CameraGatewayEndpoint?,
        key: String = "",
        policy: DataPolicy,
        allowLAN: Bool = false,
        haProxyFetcher: (@Sendable (String) async throws -> Data)? = nil,
        maxDimension: Int = CameraImageProcessor.defaultMaxDimension
    ) async throws -> CameraSnapshotResult {
        try await performCapture(
            binding: approved.binding,
            endpoint: endpoint,
            key: key,
            policy: policy,
            allowLAN: allowLAN,
            haProxyFetcher: haProxyFetcher,
            maxDimension: maxDimension
        )
    }

    /// Read-only diagnostic capture used strictly by the Settings UI "测试抓拍" button;
    /// discards image bytes immediately and returns only non-sensitive metadata (width, height, byte count, latency).
    public func probeCapture(
        binding: CameraBinding,
        endpoint: CameraGatewayEndpoint?,
        key: String = "",
        policy: DataPolicy,
        allowLAN: Bool = false,
        haProxyFetcher: (@Sendable (String) async throws -> Data)? = nil
    ) async throws -> (width: Int, height: Int, bytes: Int, sourceLabel: String, latencyMs: Int) {
        let result = try await performCapture(
            binding: binding,
            endpoint: endpoint,
            key: key,
            policy: policy,
            allowLAN: allowLAN,
            haProxyFetcher: haProxyFetcher,
            maxDimension: CameraImageProcessor.defaultMaxDimension
        )
        return (result.width, result.height, result.jpegData.count, result.sourceLabel, result.latencyMs)
    }

    private func performCapture(
        binding: CameraBinding,
        endpoint: CameraGatewayEndpoint?,
        key: String,
        policy: DataPolicy,
        allowLAN: Bool,
        haProxyFetcher: (@Sendable (String) async throws -> Data)?,
        maxDimension: Int
    ) async throws -> CameraSnapshotResult {
        try Task.checkCancellation()
        let started = ContinuousClock.now
        let rawBytes: Data
        let sourceLabel: String

        if let endpoint, !binding.streamName.isEmpty {
            try endpoint.validate(against: policy, allowLAN: allowLAN)
            let url = try endpoint.frameJPEGURL(stream: binding.streamName)
            var request = URLRequest(url: url, timeoutInterval: Self.snapshotTimeoutSeconds)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("image/jpeg", forHTTPHeaderField: "Accept")
            Self.applyAuthHeader(to: &request, key: key)

            let (data, status) = try await fetchBounded(request, maxBytes: Self.maxRawSnapshotBytes)
            guard status == 200 else {
                throw Problem.message("「\(binding.alias)」抓拍失败（HTTP \(status)），请检查摄像头在线状态与网关配置。")
            }
            rawBytes = data
            sourceLabel = "go2rtc"
        } else if let haEntity = binding.haCameraEntityID, let haProxyFetcher {
            let data = try await haProxyFetcher(haEntity)
            guard data.count <= Self.maxRawSnapshotBytes else {
                throw Problem.message("「\(binding.alias)」返回的原始画面超过 8 MB 安全上限，已拒绝加载。")
            }
            rawBytes = data
            sourceLabel = "Home Assistant"
        } else {
            throw Problem.message("「\(binding.alias)」尚未配置可用的摄像头网关地址或 Home Assistant 摄像头实体。")
        }

        try Task.checkCancellation()
        let resized = try CameraImageProcessor.downsampleToJPEG(
            rawBytes,
            maxDimension: maxDimension,
            quality: CameraImageProcessor.defaultQuality,
            maxOutputBytes: VisionRouter.maxImageBytes
        )
        let elapsed = started.duration(to: .now).components
        let ms = Int(max(0, elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
        return CameraSnapshotResult(
            jpegData: resized.data,
            width: resized.width,
            height: resized.height,
            sourceLabel: sourceLabel,
            latencyMs: ms
        )
    }

    private func fetchBounded(_ request: URLRequest, maxBytes: Int) async throws -> (Data, Int) {
        try Task.checkCancellation()
        if let streamTransport {
            let (stream, status): (AsyncThrowingStream<Data, Error>, Int)
            do {
                (stream, status) = try await streamTransport(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw CancellationError()
            } catch let nsErr as NSError where nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                throw CancellationError()
            } catch {
                throw Problem.message("无法连接摄像头网关或抓拍超时，请检查局域网连接与设备状态。")
            }
            var buffer = Data()
            do {
                for try await chunk in stream {
                    try Task.checkCancellation()
                    if buffer.count + chunk.count > maxBytes {
                        throw Problem.message("摄像头返回的画面体积超过 8 MB 安全上限，已拒绝加载。")
                    }
                    buffer.append(chunk)
                }
            } catch let problem as Problem {
                throw problem
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw CancellationError()
            } catch let nsErr as NSError where nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                throw CancellationError()
            } catch {
                throw Problem.message("读取摄像头画面中断，请稍后再试。")
            }
            return (buffer, status)
        }

        if let transport {
            let (data, status): (Data, Int)
            do {
                (data, status) = try await transport(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                throw CancellationError()
            } catch let nsErr as NSError where nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                throw CancellationError()
            } catch {
                throw Problem.message("无法连接摄像头网关或抓拍超时，请检查局域网连接与设备状态。")
            }
            guard data.count <= maxBytes else {
                throw Problem.message("摄像头返回的画面体积超过 8 MB 安全上限，已拒绝加载。")
            }
            return (data, status)
        }

        do {
            let (asyncBytes, response) = try await Self.session.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let expected = (response as? HTTPURLResponse)?.expectedContentLength,
               expected > Int64(maxBytes) {
                throw Problem.message("摄像头返回的画面体积超过 8 MB 安全上限，已拒绝加载。")
            }
            var buffer = Data()
            buffer.reserveCapacity(min(262_144, maxBytes))
            for try await byte in asyncBytes {
                try Task.checkCancellation()
                if buffer.count >= maxBytes {
                    throw Problem.message("摄像头返回的画面体积超过 8 MB 安全上限，已拒绝加载。")
                }
                buffer.append(byte)
            }
            return (buffer, status)
        } catch let problem as Problem {
            throw problem
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw CancellationError()
        } catch let nsErr as NSError where nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            throw CancellationError()
        } catch {
            throw Problem.message("无法连接摄像头网关或抓拍超时，请检查局域网连接与设备状态。")
        }
    }

    private static func applyAuthHeader(to request: inout URLRequest, key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.contains(":") && !trimmed.contains(" ") {
            let encoded = Data(trimmed.utf8).base64EncodedString()
            request.setValue("Basic " + encoded, forHTTPHeaderField: "Authorization")
        } else {
            request.setValue("Bearer " + trimmed, forHTTPHeaderField: "Authorization")
        }
    }
}
