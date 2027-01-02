import Foundation
import JarvisLink

/// Supported Home Assistant entity domains for Home Jarvis.
public enum HomeDeviceDomain: String, CaseIterable, Codable, Sendable {
    case light
    case `switch`
    case scene
    case iphone
    case climate
    case cover
    case fan
    case sensor
    case mediaPlayer = "media_player"
    case lock
    case alarmControlPanel = "alarm_control_panel"

    public var label: String {
        switch self {
        case .light: "灯"
        case .switch: "开关"
        case .scene, .iphone: "场景"
        case .climate: "空调"
        case .cover: "窗帘"
        case .fan: "风扇"
        case .sensor: "传感器"
        case .mediaPlayer: "媒体播放器"
        case .lock: "门锁"
        case .alarmControlPanel: "安防"
        }
    }

    public static func from(entity: String) -> Self? {
        if entity.hasPrefix("iphone.") { return .iphone }
        guard let prefix = entity.split(separator: ".", maxSplits: 1).first else { return nil }
        return Self(rawValue: String(prefix))
    }
}

/// Friendly names are the only targets visible to the planner. Service names,
/// network endpoints and entity IDs always come from local configuration.
public struct HomeBinding: Equatable, Sendable {
    public static let supportedClimateModes: [String] = ["cool", "heat", "dry", "fan_only", "auto"]

    public static func climateModeLabel(_ mode: String) -> String {
        switch mode.lowercased() {
        case "cool": "制冷"
        case "heat": "制热"
        case "dry": "除湿"
        case "fan_only": "送风"
        case "auto", "heat_cool": "自动"
        case "off": "关闭"
        default: mode
        }
    }

    public static func parseClimateMode(_ raw: String) -> String? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch clean {
        case "cool", "制冷", "冷气", "冷风", "制冷模式": return "cool"
        case "heat", "制热", "暖气", "暖风", "热风", "制热模式": return "heat"
        case "dry", "除湿", "抽湿", "去湿", "除湿模式": return "dry"
        case "fan_only", "fan", "送风", "通风", "吹风", "送风模式": return "fan_only"
        case "auto", "自动", "自动模式": return "auto"
        default: return nil
        }
    }

    public let name:String
    public let entity:String
    public var phoneName:String? { entity.hasPrefix("iphone.") ? String(entity.dropFirst(7)) : nil }
    public var domain: HomeDeviceDomain? { HomeDeviceDomain.from(entity: entity) }
    public var isScene:Bool { entity.hasPrefix("scene.") || phoneName != nil }
    public var isSwitch:Bool { entity.hasPrefix("switch.") }
    public var isLight:Bool { entity.hasPrefix("light.") }
    public var isClimate:Bool { entity.hasPrefix("climate.") }
    public var isCover:Bool { entity.hasPrefix("cover.") }
    public var isFan:Bool { entity.hasPrefix("fan.") }
    public var isSensor:Bool { entity.hasPrefix("sensor.") }
    public var isMediaPlayer:Bool { entity.hasPrefix("media_player.") }
    public var isLock:Bool { entity.hasPrefix("lock.") }
    public var isAlarm:Bool { entity.hasPrefix("alarm_control_panel.") }
    public var isReadOnlyDomain:Bool { isSensor }
    public var isSecuritySensitiveDomain:Bool { isLock || isAlarm }
    public var plannerLabel:String {
        let kind = domain?.label ?? "设备"
        return kind + "「" + name + "」"
    }
    private static let supported = #"^(light|scene|switch|climate|cover|fan|sensor|media_player|lock|alarm_control_panel)\.[a-z0-9_]{1,128}$"#
    public static func validID(_ id:String) -> Bool {
        !id.contains(where:\.isNewline) && id.range(of:supported,options:.regularExpression) != nil
    }
    public static func parse(_ lines:String) throws -> [Self] {
        var result = [Self]()
        for line in lines.split(whereSeparator:\.isNewline) {
            let pair = line.components(separatedBy:"=").map { $0.trimmingCharacters(in:.whitespaces) }
            guard result.count < 64, pair.count == 2, (1...32).contains(pair[0].count),
                  pair[0].allSatisfy({$0.isLetter || $0.isNumber || " -_.".contains($0)}),
                  !result.contains(where:{$0.name == pair[0]}),
                  validID(pair[1]) ||
                  (pair[1].hasPrefix("iphone.") && (8...70).contains(pair[1].count) &&
                    !pair[1].unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)) else {
                throw Problem.message("设备配置有误。每行使用唯一别名=light/switch/scene/climate/cover/fan/sensor/media_player/lock/alarm_control_panel.xxx 或 iphone.快捷指令名")
            }
            result.append(.init(name:pair[0],entity:pair[1]))
        }
        return result
    }
    public func describe(_ step:ToolCall) throws -> String {
        guard step.text == name else { throw Problem.message("未知的家居设备或动作") }
        // Hard read-only barrier for sensors before generic step validation.
        if isSensor {
            if step.action == .homeStatus && step.valid {
                return "查询" + name
            }
            throw Problem.message("「\(name)」是只读传感器，仅支持查询，不能执行控制操作")
        }
        // Explicit out-of-range temperature message before generic step.valid check.
        if step.action == .homeTemperature {
            guard isClimate else { throw Problem.message("「\(name)」不是空调设备，不能设定温度") }
            guard (16...30).contains(step.value) else {
                throw Problem.message("空调温度仅支持 16 到 30°C，\(step.value)°C 超出安全范围，已拒绝执行")
            }
            return "\(name)温度调到 \(step.value)°C"
        }
        guard step.valid else { throw Problem.message("未知的家居设备或动作") }
        switch step.action {
        case .homeScene where isScene: return "运行场景「" + name + "」"
        case .homeStatus where !isScene: return "查询" + name
        case .homeOn where isLock: return "解锁" + name
        case .homeOff where isLock: return "上锁" + name
        case .homeOn where isAlarm: return "布防" + name
        case .homeOff where isAlarm: return "撤防" + name
        case .homeOn where !isScene: return "打开" + name
        case .homeOff where !isScene: return "关闭" + name
        case .homeBrightness where isLight: return name + "亮度调到 \(step.value)%"
        case .homeBrightness where isSwitch:
            throw Problem.message(name + "只能开关，不能直接调光")
        case .homeClimateMode where isClimate:
            let mode = step.scope ?? ""
            guard Self.supportedClimateModes.contains(mode) else {
                throw Problem.message("不支持的空调模式，请说制冷、制热、除湿、送风或自动")
            }
            return "\(name)切到\(Self.climateModeLabel(mode))模式"
        case .homePosition where isCover:
            return "\(name)位置调到 \(step.value)%"
        case .homeStop where isCover:
            return "停止" + name
        case .homeFanSpeed where isFan:
            return "\(name)风速调到 \(step.value)%"
        case .homeMediaPlayPause where isMediaPlayer:
            return (step.scope == "pause" ? "暂停" : "播放") + name
        case .homeMediaVolume where isMediaPlayer:
            return "\(name)音量调到 \(step.value)%"
        default:
            throw Problem.message("「\(name)」不支持该动作，请检查设备类型")
        }
    }
}

/// Structured outcome of a post-execution Home Assistant state readback verification.
public struct HomeVerificationResult: Equatable, Sendable {
    public let verified: Bool
    public let actualState: String?
    public let actualBrightness: Int?
    public let spokenReply: String
    public let detail: String

    public init(
        verified: Bool,
        actualState: String? = nil,
        actualBrightness: Int? = nil,
        spokenReply: String,
        detail: String
    ) {
        self.verified = verified
        self.actualState = actualState
        self.actualBrightness = actualBrightness
        self.spokenReply = spokenReply
        self.detail = detail
    }
}

/// Structured outcome of a Home Assistant `media_player.play_media` announcement.
public struct SpeakerAnnouncementResult: Equatable, Sendable {
    public let verified: Bool
    public let usedAnnounceFlag: Bool
    public let spokenReply: String
    public let detail: String
    /// True when audio delivery was verified by `LANAudioBroadcaster` while HA's blocking `play_media`
    /// call (e.g. Apple TV / HomePod `pyatv`) continues settling gracefully in the background.
    public let backgroundInFlight: Bool

    public init(
        verified: Bool,
        usedAnnounceFlag: Bool,
        spokenReply: String,
        detail: String,
        backgroundInFlight: Bool = false
    ) {
        self.verified = verified
        self.usedAnnounceFlag = usedAnnounceFlag
        self.spokenReply = HomeHub.sanitizeSpeakerAnnounceText(spokenReply)
        self.detail = HomeHub.sanitizeSpeakerAnnounceText(detail)
        self.backgroundInFlight = backgroundInFlight
    }
}

public struct HomeHub: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data,Int)
    let root:URL
    public var host: String { root.host ?? "" }
    public var port: Int { root.port ?? (root.scheme == "https" ? 443 : 80) }
    private let key:String
    private let transport:Transport
    private let verificationDelaysMs:[Int]
    private let announcementQueue: SpeakerAnnouncementQueue
    private let announcementMinGapMs: Int
    private static let session = URLSession(configuration:.ephemeral,delegate:NoCloudRedirect(),delegateQueue:nil)
    private static func networkError(_ error:Error) -> Problem {
        if (error as? URLError)?.code == .notConnectedToInternet {
            return .message("无法连接。请在 Mac「系统设置 → 隐私与安全性 → 本地网络」允许家庭助手，并检查是否连接家庭网络。")
        }
        return .message("Home Assistant 连接失败，未确认结果，请核对服务器地址和设备")
    }

    /// A public manifest permits checking LAN access before entering credentials.
    public static func probe(_ address:String, transport:Transport? = nil) async throws {
        let url = try endpoint(address).appendingPathComponent("manifest.json")
        let request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:5)
        let data:Data, code:Int
        do {
            if let transport { (data,code) = try await transport(request) }
            else {
                let (bytes,response) = try await session.data(for:request)
                data = bytes
                code = (response as? HTTPURLResponse)?.statusCode ?? 0
            }
        } catch { throw networkError(error) }
        guard code == 200, let doc = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              doc["name"] as? String == "Home Assistant" else {
            throw Problem.message("没有检测到 Home Assistant，请核对地址和端口")
        }
    }

    public static func endpoint(_ string:String) throws -> URL {
        guard let url = URL(string:string.trimmingCharacters(in:.whitespacesAndNewlines)),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, ["","/"].contains(url.path),
              url.scheme == "https" || (url.scheme == "http" && (["localhost","127.0.0.1","[::1]"].contains(host) || Pairing.isLAN(host) || host.hasSuffix(".local")))
              else { throw Problem.message("请输入 Home Assistant 的 HTTPS 或家庭局域网地址") }
        return url
    }
    public init(
        address:String,
        key:String,
        verificationDelaysMs:[Int] = [150,400,750],
        announcementMinGapMs:Int = 350,
        transport:Transport? = nil
    ) throws {
        root = try Self.endpoint(address)
        guard !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else { throw Problem.message("请配置 Home Assistant 访问令牌") }
        self.key = key
        self.verificationDelaysMs = verificationDelaysMs.isEmpty ? [0] : verificationDelaysMs
        self.announcementQueue = SpeakerAnnouncementQueue()
        self.announcementMinGapMs = max(0, announcementMinGapMs)
        self.transport = transport ?? { request in
            let (bytes,response) = try await Self.session.data(for:request)
            return (bytes,(response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }
    private func request(_ path:String,body:[String:Any]? = nil, timeoutInterval: TimeInterval = 5) async throws -> Data {
        let (data, code) = try await requestRaw(path, body: body, timeoutInterval: timeoutInterval)
        guard code == 200 else { throw Problem.message("Home Assistant 返回 HTTP \(code)，请核对地址、权限和设备") }
        return data
    }

    private func requestRaw(_ path: String, body: [String: Any]? = nil, timeoutInterval: TimeInterval = 5) async throws -> (Data, Int) {
        var request = URLRequest(url:root.appendingPathComponent("api/" + path),timeoutInterval: timeoutInterval)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer " + key, forHTTPHeaderField:"Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject:body)
        }
        try Task.checkCancellation()
        do { return try await transport(request) }
        catch { throw Self.networkError(error) }
    }

    /// Best-effort raw `/api/states` read used by `HomeCatalog` to enrich `media_player.*` friendly names.
    func fetchStatesRaw() async throws -> Data {
        try await request("states")
    }

    /// Reads the raw state string of an explicitly validated HA entity (e.g. camera privacy/power switch).
    public func readEntityStateRaw(_ entityID: String) async throws -> String {
        let clean = entityID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CameraGatewayEndpoint.isValidPrivacySwitchEntityID(clean)
            || CameraGatewayEndpoint.isValidHACameraEntityID(clean)
            || HomeBinding.validID(clean) else {
            throw Problem.message("无效的 Home Assistant 实体标识")
        }
        let data = try await request("states/" + clean)
        guard let status = try? JSONDecoder().decode(State.self, from: data), status.entity_id == clean else {
            throw Problem.message("无法核对 Home Assistant 实体状态")
        }
        return status.state
    }

    /// Fetches a single camera snapshot frame via Home Assistant's built-in `/api/camera_proxy/<entity_id>`.
    public func fetchCameraProxyJPEG(
        _ entityID: String,
        timeoutSeconds: TimeInterval = CameraGatewayClient.snapshotTimeoutSeconds,
        maxBytes: Int = CameraGatewayClient.maxRawSnapshotBytes
    ) async throws -> Data {
        let clean = entityID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CameraGatewayEndpoint.isValidHACameraEntityID(clean) else {
            throw Problem.message("无效的 Home Assistant 摄像头实体标识")
        }
        let (data, code) = try await requestRaw("camera_proxy/" + clean, body: nil, timeoutInterval: timeoutSeconds)
        guard code == 200 else {
            throw Problem.message("Home Assistant 摄像头抓拍失败（HTTP \(code)），请核对摄像头实体与权限。")
        }
        guard !data.isEmpty, data.count <= maxBytes else {
            throw Problem.message("Home Assistant 返回的摄像头画面为空或超过 8 MB 安全上限。")
        }
        return data
    }

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        func get() -> Bool { lock.withLock { value } }
    }

    private enum AnnounceRaceEvent: Sendable {
        case haFinished(Result<SpeakerAnnouncementResult, Error>)
        case deliveryVerified
    }

    private static let ephemeralClipURLRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?i)(?:https?://[^\s\)\]\}\u3000，。；、》」”'"]+|/clip/[A-Za-z0-9._\-]+\.wav)"#
        )
    }()

    /// Strips any temporary `http://.../clip/...wav` URLs or clip paths from user-facing or model-facing
    /// speaker announcement text so models never echo ephemeral local audio links to the user.
    public static func sanitizeSpeakerAnnounceText(_ raw: String) -> String {
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let cleaned: String
        if let regex = ephemeralClipURLRegex {
            cleaned = regex.stringByReplacingMatches(in: raw, options: [], range: range, withTemplate: "")
        } else {
            cleaned = raw
        }
        return cleaned
            .replacingOccurrences(of: "（）", with: "")
            .replacingOccurrences(of: "()", with: "")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Serializes HomePod / HA `media_player.play_media` calls per entity (including `backgroundInFlight` settle time)
    /// with a minimum inter-announcement gap so concurrent requests never collide and trigger HomePod HTTP 500.
    private actor SpeakerAnnouncementQueue {
        private var busyEntities = Set<String>()
        private var waiters = [(entities: Set<String>, continuation: CheckedContinuation<Void, Never>)]()
        private var lastFinishedAt = [String: ContinuousClock.Instant]()

        func acquire(entities: Set<String>, minGapMs: Int) async throws {
            while !busyEntities.isDisjoint(with: entities) {
                try Task.checkCancellation()
                await withCheckedContinuation { continuation in
                    waiters.append((entities, continuation))
                }
            }
            if Task.isCancelled {
                wakeEligibleWaiters()
                throw CancellationError()
            }
            busyEntities.formUnion(entities)

            if minGapMs > 0 {
                let minGap = Duration.milliseconds(minGapMs)
                var requiredWait: Duration = .zero
                let now = ContinuousClock.now
                for entity in entities {
                    if let last = lastFinishedAt[entity] {
                        let elapsed = last.duration(to: now)
                        if elapsed < minGap {
                            let rem = minGap - elapsed
                            if rem > requiredWait { requiredWait = rem }
                        }
                    }
                }
                if requiredWait > .zero {
                    do {
                        try await Task.sleep(for: requiredWait)
                    } catch {
                        release(entities: entities, recordTimestamp: false)
                        throw error
                    }
                }
            }
        }

        func release(entities: Set<String>, recordTimestamp: Bool = true) {
            busyEntities.subtract(entities)
            if recordTimestamp {
                let now = ContinuousClock.now
                for entity in entities {
                    lastFinishedAt[entity] = now
                }
            }
            wakeEligibleWaiters()
        }

        private func wakeEligibleWaiters() {
            var idx = 0
            while idx < waiters.count {
                if busyEntities.isDisjoint(with: waiters[idx].entities) {
                    let waiter = waiters.remove(at: idx)
                    waiter.continuation.resume()
                    return
                }
                idx += 1
            }
        }
    }

    /// Pushes an internal LAN WAV announcement URL to one or more `media_player.*` entities via
    /// `POST /api/services/media_player/play_media`, strictly gated by an `ExecutionPolicy`-issued
    /// `SpeakerResolvedAnnouncement` token.
    ///
    /// - Serializes per-speaker playback via `SpeakerAnnouncementQueue` (holding the slot until HA's HTTP call
    ///   actually settles, even after early `deliveryVerified` return) + minimum inter-request gap to prevent HomePod HTTP 500.
    /// - Uses a 30 s per-request timeout so blocking integrations (such as HomePod / `pyatv`) are never prematurely aborted.
    /// - Retries once without `"announce": true` (with brief backoff on HTTP 500) ONLY when HA explicitly returns HTTP 400 / 422 / 500
    ///   AND audio has not been delivered. NEVER retries on network timeout (`URLError.timedOut`), preventing double-play and stall loops.
    /// - When `deliveryWaiter` confirms the speaker has completely pulled the WAV and no HA 4xx/5xx arrives within
    ///   `postDeliveryGraceMs` (default 300 ms), returns `verified == true` immediately while letting HA finish in the background.
    public func announce(
        _ approved: SpeakerResolvedAnnouncement,
        mediaURL: URL,
        timeoutSeconds: TimeInterval = 30.0,
        deliveryWaiter: (@Sendable () async -> Bool)? = nil,
        postDeliveryGraceMs: Int = 300,
        minInterRequestGapMs: Int? = nil,
        retryBackoffMs: Int = 350,
        onBackgroundSettled: (@Sendable () -> Void)? = nil
    ) async throws -> SpeakerAnnouncementResult {
        guard !approved.targets.isEmpty,
              approved.targets.allSatisfy(\.isMediaPlayer) else {
            throw Problem.message("播报目标必须是已绑定的 Home Assistant 音箱实体。")
        }
        guard let scheme = mediaURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = mediaURL.host,
              DataPolicy.isLANHost(host) || scheme == "https" else {
            throw Problem.message("无效的局域网播报音频地址。")
        }

        let entityIDs = approved.targets.map(\.entity)
        let entitySet = Set(entityIDs)
        let effectiveGapMs = max(0, minInterRequestGapMs ?? announcementMinGapMs)
        let effectiveBackoffMs = max(0, retryBackoffMs)
        let queue = announcementQueue

        try await queue.acquire(entities: entitySet, minGapMs: effectiveGapMs)

        let label = approved.targetNamesSummary
        let deliveredFlag = AtomicFlag()
        let hubCopy = self

        @Sendable func runHTTPRequest() async throws -> SpeakerAnnouncementResult {
            let entityValue: Any = entityIDs.count == 1 ? entityIDs[0] : entityIDs
            let primaryBody: [String: Any] = [
                "entity_id": entityValue,
                "media_content_id": mediaURL.absoluteString,
                "media_content_type": "music",
                "announce": true
            ]

            // Never retry on timeout / transport error; `requestRaw` throws directly.
            let (_, firstCode) = try await hubCopy.requestRaw(
                "services/media_player/play_media",
                body: primaryBody,
                timeoutInterval: timeoutSeconds
            )
            if (200..<300).contains(firstCode) {
                return SpeakerAnnouncementResult(
                    verified: true,
                    usedAnnounceFlag: true,
                    spokenReply: "已在\(label)播报完成。",
                    detail: "已在\(label)播报完成"
                )
            }

            // Retry once without `announce` ONLY for explicit schema/integration rejection (HTTP 400 / 422 / 500)
            // and only if the speaker did NOT already pull the audio clip.
            if (firstCode == 400 || firstCode == 422 || firstCode == 500) && !deliveredFlag.get() {
                if firstCode == 500 && effectiveBackoffMs > 0 {
                    try? await Task.sleep(for: .milliseconds(effectiveBackoffMs))
                }
                let fallbackBody: [String: Any] = [
                    "entity_id": entityValue,
                    "media_content_id": mediaURL.absoluteString,
                    "media_content_type": "music"
                ]
                let (_, retryCode) = try await hubCopy.requestRaw(
                    "services/media_player/play_media",
                    body: fallbackBody,
                    timeoutInterval: timeoutSeconds
                )
                if (200..<300).contains(retryCode) {
                    return SpeakerAnnouncementResult(
                        verified: true,
                        usedAnnounceFlag: false,
                        spokenReply: "已在\(label)播报完成。",
                        detail: "已在\(label)播报完成"
                    )
                }
                throw Problem.message("音箱「\(label)」播报失败（HTTP \(retryCode)），请检查 Home Assistant 与音箱连接状态。")
            }

            throw Problem.message("音箱「\(label)」播报失败（HTTP \(firstCode)），请检查 Home Assistant 权限与音箱在线状态。")
        }

        guard let deliveryWaiter else {
            do {
                let res = try await runHTTPRequest()
                await queue.release(entities: entitySet, recordTimestamp: true)
                return res
            } catch {
                await queue.release(entities: entitySet, recordTimestamp: true)
                throw error
            }
        }

        let (stream, continuation) = AsyncStream<AnnounceRaceEvent>.makeStream()
        let haFinishedFlag = AtomicFlag()
        let returnedEarlyFlag = AtomicFlag()

        let haTask = Task<Void, Never> {
            let outcome: Result<SpeakerAnnouncementResult, Error>
            do {
                outcome = .success(try await runHTTPRequest())
            } catch {
                outcome = .failure(error)
            }
            // Hold the serial queue slot until HA's play_media call actually completes (even for backgroundInFlight),
            // preventing a second HomePod announcement from colliding with an active pyatv session and causing HTTP 500.
            await queue.release(entities: entitySet, recordTimestamp: true)
            haFinishedFlag.set()
            continuation.yield(.haFinished(outcome))
            if returnedEarlyFlag.get() {
                onBackgroundSettled?()
            }
        }

        let graceMs = max(0, postDeliveryGraceMs)
        let deliveryTask = Task<Void, Never> {
            let delivered = await deliveryWaiter()
            guard delivered, !Task.isCancelled else { return }
            deliveredFlag.set()
            if graceMs > 0 {
                try? await Task.sleep(for: .milliseconds(graceMs))
            }
            guard !Task.isCancelled, !haFinishedFlag.get() else { return }
            continuation.yield(.deliveryVerified)
        }

        for await event in stream {
            switch event {
            case .haFinished(let result):
                deliveryTask.cancel()
                continuation.finish()
                return try result.get()
            case .deliveryVerified:
                if haFinishedFlag.get() {
                    continue
                }
                returnedEarlyFlag.set()
                deliveryTask.cancel()
                continuation.finish()
                // Keep `haTask` running in the background so pyatv / HomePod finishes cleanly before releasing the serial slot.
                _ = haTask
                return SpeakerAnnouncementResult(
                    verified: true,
                    usedAnnounceFlag: true,
                    spokenReply: "已送达\(label)开始播报。",
                    detail: "已送达\(label)开始播报",
                    backgroundInFlight: true
                )
            }
        }

        deliveryTask.cancel()
        haTask.cancel()
        await queue.release(entities: entitySet, recordTimestamp: false)
        throw Problem.message("音箱「\(label)」播报已中断。")
    }

    private struct State:Decodable {
        let entity_id:String
        let state:String
        let attributes:Attributes?
        struct Attributes:Decodable {
            let brightness:Int?
            let entity_id:[String]?
            let current_temperature:Double?
            let temperature:Double?
            let hvac_action:String?
            let current_position:Int?
            let percentage:Int?
            let unit_of_measurement:String?
            let device_class:String?
            let volume_level:Double?
            let is_volume_muted:Bool?
            let media_title:String?
        }
        var brightness:Int? {
            guard let raw = attributes?.brightness, (0...255).contains(raw) else { return nil }
            return Int((Double(raw)*100/255).rounded())
        }
        var volumePercent:Int? {
            guard let raw = attributes?.volume_level, raw >= 0, raw <= 1.05 else { return nil }
            return Int((raw * 100.0).rounded())
        }
    }
    private func state(_ device:HomeBinding) async throws -> State {
        let data = try await request("states/" + device.entity)
        guard let status = try? JSONDecoder().decode(State.self,from:data),status.entity_id == device.entity
        else { throw Problem.message("无法核对「" + device.name + "」的状态") }
        if status.state == "unavailable" {
            throw Problem.message("「" + device.name + "」在 Home Assistant 中不可用，请检查供电和米家在线状态。")
        }
        if !device.isScene && status.state == "unknown" {
            throw Problem.message("「" + device.name + "」还没有上报开关状态，请稍后再试。")
        }
        return status
    }
    // A switch group normally reports "on" if even one member is on.
    // Verify each circuit before claiming that the whole group changed.
    private func groupCounts(_ device:HomeBinding, _ current:State) async throws -> (on:Int,total:Int)? {
        guard device.isSwitch, let members = current.attributes?.entity_id else { return nil }
        guard (1...24).contains(members.count), Set(members).count == members.count,
              members.allSatisfy({ $0.hasPrefix("switch.") && $0 != device.entity && HomeBinding.validID($0) })
        else { throw Problem.message("无法核对开关组成员") }
        var on = 0
        for member in members {
            let item = try await state(HomeBinding(name:device.name,entity:member))
            guard item.attributes?.entity_id == nil, ["on","off"].contains(item.state)
            else { throw Problem.message("开关组内有无法核对的线路") }
            if item.state == "on" { on += 1 }
        }
        return (on,members.count)
    }
    /// Resolve groups locally so a group and its members cannot both be written.
    public func validateBatch(_ devices:[HomeBinding]) async throws {
        if devices.count == 1, let first = devices.first {
            if !first.isScene { _ = try await check(first) }
            return
        }
        var seen = Set<String>()
        for device in devices {
            guard !device.isScene else { throw Problem.message("请单独运行场景") }
            guard !device.isSensor else { throw Problem.message("「\(device.name)」是只读传感器，不能执行控制操作") }
            let current = try await state(device)
            if device.isLight || device.isSwitch || device.isFan {
                guard ["on","off"].contains(current.state) else { throw Problem.message(device.name + "状态未知") }
            }
            if let members = current.attributes?.entity_id {
                guard device.isSwitch else { throw Problem.message("请单独控制灯组") }
                _ = try await groupCounts(device,current)
                guard seen.isDisjoint(with:members) else { throw Problem.message("目标线路重复，请勿同时指定整组及单路") }
                seen.formUnion(members)
            }
            guard seen.insert(device.entity).inserted else { throw Problem.message("目标线路重复，请核对设备") }
        }
    }

    /// Only expose supported entities to the local picker. A scene that has
    /// never been activated can have an unknown last-activation timestamp.
    public func candidates() async throws -> [HomeBinding] {
        struct Entry:Decodable {
            let entity_id:String
            struct Info:Decodable { let friendly_name:String?; let device_class:String? }
            let attributes:Info?
        }
        let data = try await request("states")
        guard let states = try? JSONDecoder().decode([Entry].self,from:data) else {
            throw Problem.message("没能读到家里的设备列表，请稍后再试。")
        }
        let usefulSensorClasses: Set<String> = [
            "temperature", "humidity", "pm25", "carbon_dioxide", "aqi",
            "volatile_organic_compounds", "illuminance", "battery", "power"
        ]
        return states.compactMap { entry -> HomeBinding? in
            let id = entry.entity_id
            guard HomeBinding.validID(id) else { return nil }
            // Security red-line domains (`lock.*`, `alarm_control_panel.*`) must be bound explicitly by the owner,
            // never auto-suggested in quick-add candidate pickers.
            if id.hasPrefix("lock.") || id.hasPrefix("alarm_control_panel.") { return nil }
            let label = entry.attributes?.friendly_name ?? ""
            if id.hasPrefix("switch.") {
                let device = label.components(separatedBy:"  ").first ?? ""
                guard device.hasSuffix("灯") || device.range(of:#"开关[0-9]*$"#,options:.regularExpression) != nil else { return nil }
            }
            if id.hasPrefix("sensor.") {
                let dc = (entry.attributes?.device_class ?? "").lowercased()
                let lowerID = id.lowercased()
                let isEnv = usefulSensorClasses.contains(dc)
                    || ["temperature", "humidity", "pm25", "pm2_5", "co2", "aqi", "battery"].contains(where: lowerID.contains)
                    || ["温度", "湿度", "空气", "电量", "PM2.5", "CO2"].contains(where: label.contains)
                guard isEnv else { return nil }
            }
            let safe = label.filter { $0.isLetter || $0.isNumber || " -_.".contains($0) }
                .trimmingCharacters(in:.whitespaces)
            return HomeBinding(name:String((safe.isEmpty ? String(id.split(separator:".")[1]) : safe).prefix(32)),entity:id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    public func check(_ device:HomeBinding) async throws -> String {
        guard device.phoneName == nil else { throw Problem.message("手机场景请在 iPhone 快捷指令中检查") }
        let current = try await state(device)
        return try await formatState(device, status: current, stateByID: nil)
    }
    func executeConfirmed(_ step:ToolCall, device:HomeBinding) async throws -> String {
        let outcome = try await executeAndVerify(step, device: device)
        guard outcome.verified else {
            throw Problem.message(outcome.detail)
        }
        return outcome.detail
    }

    /// The only public household write entry point. Accepts an approval token produced by `ExecutionPolicy`,
    /// so callers outside `JarvisCore` cannot write to Home Assistant without passing the unified policy.
    public func executeAndVerify(_ approved:HomeResolvedStep) async throws -> HomeVerificationResult {
        try await executeAndVerify(approved.call, device: approved.device, displayName: approved.displayName)
    }

    /// Executes a whitelisted home write and performs a lightweight read-back verification against Home Assistant.
    /// Returns honest natural-language feedback reflecting the observed entity state (never falsely claims success).
    /// Internal on purpose: external modules must go through `executeAndVerify(_: HomeResolvedStep)`.
    func executeAndVerify(_ step:ToolCall, device:HomeBinding, displayName:String? = nil) async throws -> HomeVerificationResult {
        guard !device.isSensor else {
            throw Problem.message("「\(device.name)」是只读传感器，仅支持查询，不能执行控制操作")
        }
        let description = try device.describe(step)
        guard device.phoneName == nil, step.action != .homeStatus else { throw Problem.message("操作未获支持") }
        let label = displayName ?? device.name

        var body: [String: Any] = ["entity_id": device.entity]
        let domain: String
        let service: String
        switch device.domain {
        case .scene:
            domain = "scene"
            service = "turn_on"
        case .light:
            domain = "light"
            if step.action == .homeBrightness {
                body["brightness_pct"] = step.value
                service = "turn_on"
            } else {
                service = step.action == .homeOff ? "turn_off" : "turn_on"
            }
        case .switch:
            domain = "switch"
            service = step.action == .homeOff ? "turn_off" : "turn_on"
        case .climate:
            domain = "climate"
            switch step.action {
            case .homeOn: service = "turn_on"
            case .homeOff: service = "turn_off"
            case .homeTemperature:
                service = "set_temperature"
                body["temperature"] = step.value
            case .homeClimateMode:
                service = "set_hvac_mode"
                body["hvac_mode"] = step.scope ?? "auto"
            default: throw Problem.message("空调不支持该动作")
            }
        case .cover:
            domain = "cover"
            switch step.action {
            case .homeOn: service = "open_cover"
            case .homeOff: service = "close_cover"
            case .homeStop: service = "stop_cover"
            case .homePosition:
                service = "set_cover_position"
                body["position"] = step.value
            default: throw Problem.message("窗帘不支持该动作")
            }
        case .fan:
            domain = "fan"
            switch step.action {
            case .homeOn: service = "turn_on"
            case .homeOff: service = "turn_off"
            case .homeFanSpeed:
                service = "set_percentage"
                body["percentage"] = step.value
            default: throw Problem.message("风扇不支持该动作")
            }
        case .mediaPlayer:
            domain = "media_player"
            switch step.action {
            case .homeOn: service = "turn_on"
            case .homeOff: service = "turn_off"
            case .homeMediaPlayPause:
                switch step.scope {
                case "play": service = "media_play"
                case "pause": service = "media_pause"
                default: service = "media_play_pause"
                }
            case .homeMediaVolume:
                service = "volume_set"
                body["volume_level"] = Double(step.value) / 100.0
            default: throw Problem.message("媒体播放器不支持该动作")
            }
        case .lock:
            domain = "lock"
            service = step.action == .homeOn ? "unlock" : "lock"
        case .alarmControlPanel:
            domain = "alarm_control_panel"
            service = step.action == .homeOn ? "alarm_arm_away" : "alarm_disarm"
        default:
            throw Problem.message("操作未获支持")
        }

        _ = try await request("services/" + domain + "/" + service, body: body)
        if device.isScene {
            return HomeVerificationResult(
                verified: true,
                spokenReply: "已经切到「\(label)」了。",
                detail: "Home Assistant 已接受「" + device.name + "」，场景中各设备状态未核实"
            )
        }
        var lastState: State?
        var lastGroup: (on:Int, total:Int)?
        for delay in verificationDelaysMs {
            try Task.checkCancellation()
            if delay > 0 {
                try await Task.sleep(for:.milliseconds(delay))
            }
            let actual = try await state(device)
            lastState = actual
            if let group = try await groupCounts(device, actual) {
                lastGroup = group
                if group.on != (step.action == .homeOff ? 0 : group.total) { continue }
            }
            if Self.matchesExpectedState(device: device, step: step, actual: actual) {
                return HomeVerificationResult(
                    verified: true,
                    actualState: actual.state,
                    actualBrightness: actual.brightness,
                    spokenReply: Self.verifiedSpokenReply(device: device, step: step, label: label),
                    detail: "已核实 · " + description
                )
            }
        }
        let mismatchReply = Self.mismatchSpokenReply(device: device, step: step, label: label, lastState: lastState, lastGroup: lastGroup)
        return HomeVerificationResult(
            verified: false,
            actualState: lastState?.state,
            actualBrightness: lastState?.brightness,
            spokenReply: mismatchReply,
            detail: "已请求「" + description + "」，状态未达到目标，未重复发送"
        )
    }

    private static func matchesExpectedState(device: HomeBinding, step: ToolCall, actual: State) -> Bool {
        switch device.domain {
        case .light, .switch:
            let expectedState = step.action == .homeOff ? "off" : "on"
            return actual.state == expectedState
                && (step.action != .homeBrightness || abs((actual.brightness ?? -10) - step.value) <= 2)
        case .climate:
            switch step.action {
            case .homeOn: return actual.state != "off"
            case .homeOff: return actual.state == "off"
            case .homeTemperature:
                guard let temp = actual.attributes?.temperature else { return false }
                return abs(temp - Double(step.value)) <= 0.5
            case .homeClimateMode:
                return actual.state.lowercased() == (step.scope ?? "").lowercased()
            default: return false
            }
        case .cover:
            switch step.action {
            case .homeOn:
                return ["open", "opening"].contains(actual.state) || (actual.attributes?.current_position ?? 0) > 0
            case .homeOff:
                return ["closed", "closing"].contains(actual.state) || actual.attributes?.current_position == 0
            case .homeStop:
                return actual.state != "unavailable"
            case .homePosition:
                if let pos = actual.attributes?.current_position {
                    return abs(pos - step.value) <= 3
                }
                return (step.value == 0 && actual.state == "closed") || (step.value == 100 && actual.state == "open")
            default: return false
            }
        case .fan:
            switch step.action {
            case .homeOn: return actual.state == "on"
            case .homeOff: return actual.state == "off"
            case .homeFanSpeed:
                if step.value == 0 {
                    return actual.state == "off" || actual.attributes?.percentage == 0
                }
                return actual.state == "on" && abs((actual.attributes?.percentage ?? -100) - step.value) <= 5
            default: return false
            }
        case .mediaPlayer:
            switch step.action {
            case .homeOn: return actual.state != "off"
            case .homeOff: return actual.state == "off" || actual.state == "standby"
            case .homeMediaPlayPause:
                switch step.scope {
                case "play": return actual.state == "playing"
                case "pause": return ["paused", "idle"].contains(actual.state)
                default: return actual.state != "unavailable"
                }
            case .homeMediaVolume:
                guard let pct = actual.volumePercent else { return false }
                return abs(pct - step.value) <= 3
            default: return false
            }
        case .lock:
            return step.action == .homeOn ? actual.state == "unlocked" : actual.state == "locked"
        case .alarmControlPanel:
            return step.action == .homeOn ? actual.state.hasPrefix("armed") : actual.state == "disarmed"
        default:
            return false
        }
    }

    private static func verifiedSpokenReply(device: HomeBinding, step: ToolCall, label: String) -> String {
        switch step.action {
        case .homeOn:
            if device.isLock { return "\(label)已经解锁了。" }
            if device.isAlarm { return "\(label)已经布防了。" }
            return "\(label)已经打开了。"
        case .homeOff:
            if device.isLock { return "\(label)已经上锁了。" }
            if device.isAlarm { return "\(label)已经撤防了。" }
            return "\(label)已经关上了。"
        case .homeBrightness: return "\(label)亮度已经调到 \(step.value)% 了。"
        case .homeTemperature: return "\(label)温度已经调到 \(step.value)°C 了。"
        case .homeClimateMode: return "\(label)已经切到\(HomeBinding.climateModeLabel(step.scope ?? ""))模式了。"
        case .homePosition: return "\(label)已经调到 \(step.value)% 了。"
        case .homeStop: return "\(label)已经停下来了。"
        case .homeFanSpeed: return "\(label)风速已经调到 \(step.value)% 了。"
        case .homeMediaPlayPause: return step.scope == "pause" ? "\(label)已经暂停了。" : "\(label)已经开始播放了。"
        case .homeMediaVolume: return "\(label)音量已经调到 \(step.value)% 了。"
        default: return "\(label)已经调整好了。"
        }
    }

    private static func mismatchSpokenReply(
        device: HomeBinding,
        step: ToolCall,
        label: String,
        lastState: State?,
        lastGroup: (on: Int, total: Int)?
    ) -> String {
        if let group = lastGroup {
            return "我发了指令，但\(label)目前只有 \(group.on)/\(group.total) 路开启，请检查一下开关。"
        }
        switch step.action {
        case .homeOn:
            if lastState?.state == "off" {
                let noun = device.isLight || device.isSwitch ? "开灯" : "打开"
                return "我发了\(noun)指令，但\(label)现在还是关着的，请检查一下设备供电或在线状态。"
            }
            return "我发了打开指令，但\(label)状态还没变化，请检查一下设备。"
        case .homeOff:
            if lastState?.state == "on" {
                return "我发了关闭指令，但\(label)现在还是开着的，请检查一下设备状态。"
            }
            return "我发了关闭指令，但\(label)状态还没变化，请检查一下设备。"
        case .homeBrightness:
            if lastState?.state == "off" {
                return "我发了调光指令，但\(label)现在还是关着的，可能开关断电了。"
            } else if let actualB = lastState?.brightness {
                return "我发了调光指令，但\(label)当前亮度是 \(actualB)%，还没调到 \(step.value)%。"
            }
            return "我发了调光指令，但\(label)亮度还没变化，请检查一下设备。"
        case .homeTemperature:
            if let t = lastState?.attributes?.temperature {
                return "我发了调温指令，但\(label)当前设定温度还是 \(Self.formatNumeric(t))°C，还没到 \(step.value)°C。"
            }
            return "我发了调温指令，但\(label)设定温度还没变化，请检查一下空调状态。"
        case .homeClimateMode:
            return "我发了切换模式指令，但\(label)当前状态仍是「\(HomeBinding.climateModeLabel(lastState?.state ?? "未知"))」，请检查一下空调。"
        case .homePosition:
            if let pos = lastState?.attributes?.current_position {
                return "我发了窗帘位置指令，但\(label)当前位置是 \(pos)%，还没到 \(step.value)%。"
            }
            return "我发了窗帘位置指令，但\(label)状态还没变化，请检查一下窗帘。"
        case .homeFanSpeed:
            if let pct = lastState?.attributes?.percentage {
                return "我发了风速指令，但\(label)当前风速是 \(pct)%，还没到 \(step.value)%。"
            }
            return "我发了风速指令，但\(label)风速还没变化，请检查一下设备。"
        case .homeMediaVolume:
            if let pct = lastState?.volumePercent {
                return "我发了调音量指令，但\(label)当前音量是 \(pct)%，还没到 \(step.value)%。"
            }
            return "我发了调音量指令，但\(label)音量还没变化，请检查一下设备。"
        default:
            return "我发了指令，但\(label)状态还没有变化，请检查一下设备。"
        }
    }

    private static func formatNumeric(_ value: Double) -> String {
        if value.rounded() == value { return String(Int(value)) }
        return String(format: "%.1f", value)
    }
}

extension HomeHub {
    // Use the same pinned HA endpoint and credential as REST. Never forward credentials on redirect.
    func registry() async throws -> (devices:Data,entities:Data,areas:Data) {
        guard var url = URLComponents(url:root,resolvingAgainstBaseURL:false) else { throw Problem.message("家庭地址无效") }
        url.scheme = root.scheme == "https" ? "wss" : "ws"
        url.path = "/api/websocket"
        guard let ws = url.url else { throw Problem.message("家庭地址无效") }
        let socket = Self.session.webSocketTask(with:URLRequest(url:ws,timeoutInterval:8))
        socket.maximumMessageSize = 16 * 1024 * 1024
        socket.resume()
        defer { socket.cancel(with:.normalClosure,reason:nil) }
        let deadline = Task {
            try await Task.sleep(for:.seconds(12))
            socket.cancel()
        }
        defer { deadline.cancel() }
        func receive() async throws -> Data {
            switch try await socket.receive() {
            case .string(let text): return Data(text.utf8)
            case .data(let data): return data
            @unknown default: throw Problem.message("设备清单响应异常")
            }
        }
        struct Auth:Decodable { let type:String }
        guard try JSONDecoder().decode(Auth.self,from:await receive()).type == "auth_required" else { throw Problem.message("家庭服务未就绪") }
        let auth = try JSONEncoder().encode(["type":"auth","access_token":key])
        try await socket.send(.string(String(decoding:auth,as:UTF8.self)))
        guard try JSONDecoder().decode(Auth.self,from:await receive()).type == "auth_ok" else { throw Problem.message("家庭服务认证失败") }
        struct Message:Encodable { let id:Int; let type:String }
        struct Reply:Decodable { let id:Int; let success:Bool }
        func fetch(_ id:Int,_ type:String) async throws -> Data {
            let msg = try JSONEncoder().encode(Message(id:id,type:type))
            try await socket.send(.string(String(decoding:msg,as:UTF8.self)))
            let data = try await receive()
            let reply = try JSONDecoder().decode(Reply.self,from:data)
            guard reply.id == id, reply.success else { throw Problem.message("无法读取 " + type) }
            return data
        }
        return try await (fetch(1,"config/device_registry/list"),fetch(2,"config/entity_registry/list"),fetch(3,"config/area_registry/list"))
    }
}

extension HomeHub {
    /// Maximum number of devices queried in a single batch read.
    public static let maxBatchQueryTargets = 32

    private func formatState(_ device: HomeBinding, status: State, stateByID: [String: State]?) async throws -> String {
        if status.state == "unavailable" {
            throw Problem.message("「" + device.name + "」在 Home Assistant 中不可用，请检查供电和米家在线状态。")
        }
        if !device.isScene && status.state == "unknown" {
            throw Problem.message("「" + device.name + "」还没有上报开关状态，请稍后再试。")
        }
        if device.isScene { return "已找到场景「" + device.name + "」" }
        if device.isSwitch, let members = status.attributes?.entity_id {
            guard (1...32).contains(members.count), Set(members).count == members.count,
                  members.allSatisfy({ $0.hasPrefix("switch.") && $0 != device.entity && HomeBinding.validID($0) })
            else { throw Problem.message("无法核对开关组成员") }
            var on = 0
            for member in members {
                let item: State
                if let cached = stateByID?[member] {
                    if cached.state == "unavailable" {
                        throw Problem.message("「" + device.name + "」在 Home Assistant 中不可用，请检查供电和米家在线状态。")
                    }
                    item = cached
                } else {
                    item = try await state(HomeBinding(name: device.name, entity: member))
                }
                guard item.attributes?.entity_id == nil, ["on", "off"].contains(item.state)
                else { throw Problem.message("开关组内有无法核对的线路") }
                if item.state == "on" { on += 1 }
            }
            return "\(device.name)共 \(members.count) 路，\(on) 路开，\(members.count - on) 路关"
        }
        if device.isClimate {
            if status.state == "off" {
                let currentPart = status.attributes?.current_temperature.map { "，当前 \(Self.formatNumeric($0))°C" } ?? ""
                return "\(device.name)已关\(currentPart)"
            }
            var parts = ["\(device.name)\(HomeBinding.climateModeLabel(status.state))中"]
            if let cur = status.attributes?.current_temperature {
                parts.append("当前 \(Self.formatNumeric(cur))°C")
            }
            if let target = status.attributes?.temperature {
                parts.append("设定 \(Self.formatNumeric(target))°C")
            }
            return parts.joined(separator: "，")
        }
        if device.isCover {
            let stateWord: String = switch status.state {
            case "open": "已打开"
            case "opening": "正在打开"
            case "closed": "已关闭"
            case "closing": "正在关闭"
            default: status.state
            }
            if let pos = status.attributes?.current_position {
                return "\(device.name)\(stateWord)，位置 \(pos)%"
            }
            return "\(device.name)\(stateWord)"
        }
        if device.isFan {
            guard ["on", "off"].contains(status.state) else { throw Problem.message("风扇状态未知") }
            if status.state == "off" { return "\(device.name)已关" }
            if let pct = status.attributes?.percentage {
                return "\(device.name)已开，风速 \(pct)%"
            }
            return "\(device.name)已开"
        }
        if device.isSensor {
            let unit = (status.attributes?.unit_of_measurement ?? "").trimmingCharacters(in: .whitespaces)
            let formattedValue: String
            if let numeric = Double(status.state) {
                formattedValue = Self.formatNumeric(numeric)
            } else {
                formattedValue = status.state
            }
            if unit.isEmpty {
                return "\(device.name) \(formattedValue)"
            }
            if unit == "%" || unit == "°C" || unit == "℃" || unit == "°F" {
                return "\(device.name) \(formattedValue)\(unit)"
            }
            return "\(device.name) \(formattedValue) \(unit)"
        }
        if device.isMediaPlayer {
            let stateWord: String = switch status.state {
            case "playing": "正在播放"
            case "paused": "已暂停"
            case "idle": "空闲"
            case "standby": "待机"
            case "off": "已关"
            case "on": "已开"
            default: status.state
            }
            var parts = ["\(device.name)\(stateWord)"]
            if let rawTitle = status.attributes?.media_title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawTitle.isEmpty {
                let lowerTitle = rawTitle.lowercased()
                let isEphemeralAudioURL = lowerTitle.contains("http://")
                    || lowerTitle.contains("https://")
                    || lowerTitle.contains("/clip/")
                if !isEphemeralAudioURL {
                    parts.append("正在播「\(rawTitle)」")
                }
            }
            if let vol = status.volumePercent, status.state != "off" {
                parts.append("音量 \(vol)%")
            }
            return parts.joined(separator: "，")
        }
        if device.isLock {
            switch status.state {
            case "locked": return "\(device.name)已上锁"
            case "unlocked": return "\(device.name)未上锁"
            case "locking": return "\(device.name)正在上锁"
            case "unlocking": return "\(device.name)正在解锁"
            default: return "\(device.name)状态：\(status.state)"
            }
        }
        if device.isAlarm {
            if status.state == "disarmed" { return "\(device.name)已撤防" }
            if status.state.hasPrefix("armed") { return "\(device.name)已布防" }
            return "\(device.name)状态：\(status.state)"
        }
        guard ["on", "off"].contains(status.state) else { throw Problem.message("开关状态未知") }
        return device.name + (status.state == "on" ? "已开" + (status.brightness.map { "，亮度 \($0)%" } ?? "") : "已关")
    }

    /// Reads statuses for up to 32 devices while preserving original ordering.
    /// For 2+ devices, uses a single `GET /api/states` call (~40 ms) instead of N sequential/parallel per-entity requests.
    public func readStatuses(_ devices: [HomeBinding]) async throws -> [String] {
        guard !devices.isEmpty else { return [] }
        guard devices.count <= Self.maxBatchQueryTargets else {
            throw Problem.message("一次最多查询 \(Self.maxBatchQueryTargets) 个目标")
        }
        if devices.count == 1, let only = devices.first {
            return [try await check(only)]
        }

        for device in devices {
            guard device.phoneName == nil else {
                throw Problem.message("手机场景请在 iPhone 快捷指令中检查")
            }
        }

        // Single bulk GET /api/states (~40ms) for 2..32 targets.
        if let data = try? await request("states"),
           let states = try? JSONDecoder().decode([State].self, from: data) {
            let stateByID = Dictionary(uniqueKeysWithValues: states.map { ($0.entity_id, $0) })
            var results = [String]()
            results.reserveCapacity(devices.count)
            for device in devices {
                guard let status = stateByID[device.entity] else {
                    throw Problem.message("无法核对「" + device.name + "」的状态")
                }
                results.append(try await formatState(device, status: status, stateByID: stateByID))
            }
            return results
        }

        // Graceful fallback for narrow per-entity mock transports on small batches (<= 6).
        guard devices.count <= 6 else {
            throw Problem.message("Home Assistant 批量状态读取失败，请核对服务器地址和权限")
        }
        return try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for (index, item) in devices.enumerated() {
                group.addTask { (index, try await self.check(item)) }
            }
            var result = Array(repeating: "", count: devices.count)
            for try await (index, value) in group { result[index] = value }
            return result
        }
    }

    /// Lightweight read-only snapshot of currently turned-on lights/switches for household briefings.
    /// Uses a single `GET /api/states` call and never mutates any entity state.
    public func activeDeviceSnapshot(for devices: [HomeBinding]) async -> (total: Int, active: [HomeDeviceSnapshotItem]) {
        let queryable = devices.filter { !$0.isScene && $0.phoneName == nil }
        guard !queryable.isEmpty else { return (0, []) }
        guard let data = try? await request("states"),
              let states = try? JSONDecoder().decode([State].self, from: data) else {
            return (queryable.count, [])
        }
        let stateByID = Dictionary(uniqueKeysWithValues: states.map { ($0.entity_id, $0) })
        var active = [HomeDeviceSnapshotItem]()
        for device in queryable {
            guard let item = stateByID[device.entity], item.state == "on" else { continue }
            active.append(HomeDeviceSnapshotItem(
                name: device.name,
                isOn: true,
                brightness: item.brightness
            ))
        }
        return (queryable.count, active)
    }

    /// Formats a compact, single-line real-time household lighting snapshot for LLM user-turn context injection.
    public static func formatLiveSnapshotLine(total: Int, active: [HomeDeviceSnapshotItem]) -> String? {
        guard total > 0 else { return nil }
        if active.isEmpty {
            return "实时状态：当前无亮着的灯，其余 \(total) 台已绑定设备均关"
        }
        let labels = active.map { item -> String in
            if let brightness = item.brightness {
                return "\(item.name)(\(brightness)%)"
            }
            return item.name
        }
        let joined = labels.joined(separator: "、")
        if active.count >= total {
            return "实时状态：当前全部 \(total) 台设备均亮着【\(joined)】"
        }
        return "实时状态：当前亮着【\(joined)】，其余已绑定灯均关"
    }

    /// Fetches a real-time one-line household snapshot with a strict timeout budget (default 250 ms).
    /// Failures or timeouts silently return `nil` so conversation latency is never degraded.
    public func fetchLiveSnapshotLine(for devices: [HomeBinding], timeoutMs: Int = 250) async -> String? {
        let queryable = devices.filter { !$0.isScene && $0.phoneName == nil }
        guard !queryable.isEmpty else { return nil }
        let budget = max(10, timeoutMs)
        return await withTaskGroup(of: String?.self) { group in
            group.addTask {
                guard let data = try? await self.request("states"),
                      let states = try? JSONDecoder().decode([State].self, from: data) else {
                    return nil
                }
                let stateByID = Dictionary(uniqueKeysWithValues: states.map { ($0.entity_id, $0) })
                var observed = 0
                var active = [HomeDeviceSnapshotItem]()
                for device in queryable {
                    guard let item = stateByID[device.entity], ["on", "off"].contains(item.state) else { continue }
                    observed += 1
                    if item.state == "on" {
                        active.append(HomeDeviceSnapshotItem(
                            name: device.name,
                            isOn: true,
                            brightness: item.brightness
                        ))
                    }
                }
                guard observed > 0 else { return nil }
                return Self.formatLiveSnapshotLine(total: observed, active: active)
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(budget))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: - Generic Home Assistant Camera PTZ Execution & Readback Verification

    /// Fetches all Home Assistant `/api/states` snapshots (used for generic camera PTZ discovery).
    public func fetchAllEntityStates() async throws -> [HAEntityStateSnapshot] {
        let data = try await request("states")
        guard let decoded = try? JSONDecoder().decode([HAEntityStateSnapshot].self, from: data) else {
            throw Problem.message("无法读取 Home Assistant 实体状态快照")
        }
        return decoded
    }

    /// Reads a single validated Home Assistant entity snapshot including `attributes.options`.
    public func readEntityStateSnapshot(_ entityID: String) async throws -> HAEntityStateSnapshot {
        let clean = entityID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CameraGatewayEndpoint.isValidPrivacySwitchEntityID(clean)
            || CameraGatewayEndpoint.isValidHACameraEntityID(clean)
            || CameraGatewayEndpoint.isValidPTZEntityID(clean)
            || HomeBinding.validID(clean) else {
            throw Problem.message("无效的 Home Assistant 实体标识")
        }
        let data = try await request("states/" + clean)
        guard let snapshot = try? JSONDecoder().decode(HAEntityStateSnapshot.self, from: data),
              snapshot.entityID == clean else {
            throw Problem.message("无法核对 Home Assistant 实体状态")
        }
        return snapshot
    }

    /// Discovers generic HA PTZ capabilities for a bound camera (zero hardcoded device IDs).
    public func discoverPTZCapabilities(
        for binding: CameraBinding,
        states: [HAEntityStateSnapshot]? = nil
    ) async throws -> CameraPTZCapabilities {
        let snapshotStates: [HAEntityStateSnapshot]
        if let states {
            snapshotStates = states
        } else {
            snapshotStates = try await fetchAllEntityStates()
        }
        return CameraPTZDiscovery.discoverPTZCapabilities(for: binding, states: snapshotStates)
    }

    /// Executes an `ExecutionPolicy`-authorized camera PTZ action against Home Assistant with:
    /// - strict privacy switch enforcement (0 writes when camera is sleeping/masked/unavailable),
    /// - dynamic entity discovery from `/api/states` (zero hardcoded device IDs),
    /// - live `fav_area` preset existence verification before any `number/set_value`,
    /// - live `cruise_mode` option matching before `select/select_option` + `switch/turn_on`,
    /// - post-write state readback verification.
    public func executeCameraPTZ(
        _ approved: CameraResolvedPTZ,
        cachedStates: [HAEntityStateSnapshot]? = nil
    ) async throws -> CameraPTZResult {
        let binding = approved.binding
        let alias = binding.alias

        // 1. Fetch fresh `/api/states` snapshot (or use injected snapshot) for privacy check + PTZ discovery.
        let states: [HAEntityStateSnapshot]
        if let cachedStates {
            states = cachedStates
        } else {
            states = try await fetchAllEntityStates()
        }
        let stateByID = Dictionary(uniqueKeysWithValues: states.map { ($0.entityID.lowercased(), $0) })

        // 2. Respect privacy/power switch strictly: NEVER move/cruise/calibrate a masked or sleeping camera!
        var privacyState: CameraPrivacyState = .open
        if let privID = binding.privacySwitchEntityID {
            let rawPriv: String?
            if let snap = stateByID[privID.lowercased()] {
                rawPriv = snap.state
            } else {
                rawPriv = try? await readEntityStateRaw(privID)
            }
            privacyState = rawPriv.map { binding.privacyState(forHAState: $0) } ?? .unavailable

            if approved.action.isWrite {
                switch privacyState {
                case .open:
                    break
                case .masked:
                    let msg = "「\(alias)」当前处于休眠或物理隐私关闭状态，为保护隐私未转动云台；如需操作请先手动开启摄像头。"
                    return CameraPTZResult(
                        verified: false,
                        denied: true,
                        action: approved.action,
                        cameraAlias: alias,
                        spokenReply: msg,
                        detail: "隐私开关关闭，已拦截云台写入"
                    )
                case .unavailable:
                    let msg = "无法核对「\(alias)」的隐私/电源状态，为安全起见未转动云台。"
                    return CameraPTZResult(
                        verified: false,
                        denied: true,
                        action: approved.action,
                        cameraAlias: alias,
                        spokenReply: msg,
                        detail: "隐私状态不可用，已拦截云台写入"
                    )
                }
            }
        }

        // 3. Generic PTZ capability discovery.
        let caps = CameraPTZDiscovery.discoverPTZCapabilities(for: binding, states: states)
        guard caps.hasAnyCapability else {
            let msg = "「\(alias)」暂未在 Home Assistant 中发现可用的云台控制实体。"
            return CameraPTZResult(
                verified: false,
                denied: false,
                action: approved.action,
                cameraAlias: alias,
                spokenReply: msg,
                detail: msg,
                capabilities: caps
            )
        }

        let favAreaRaw = caps.favAreaEntityID.flatMap { stateByID[$0.lowercased()]?.state } ?? ""
        let presets = CameraPTZDiscovery.parsePresets(from: favAreaRaw)
        let activePresetID: Int? = {
            guard let id = caps.activeFavAreaEntityID,
                  let raw = stateByID[id.lowercased()]?.state,
                  let val = Double(raw), val.isFinite else { return nil }
            let intVal = Int(val.rounded())
            return (0...64).contains(intVal) ? intVal : nil
        }()
        let cruiseEnabled: Bool? = caps.cruiseSwitchEntityID.flatMap { id -> Bool? in
            guard let st = stateByID[id.lowercased()]?.state.lowercased() else { return nil }
            if st == "on" { return true }
            if st == "off" { return false }
            return nil
        }
        let cruiseModeSnap = caps.cruiseModeEntityID.flatMap { stateByID[$0.lowercased()] }
        let cruiseMode: String? = {
            guard let st = cruiseModeSnap?.state,
                  !st.isEmpty,
                  st.lowercased() != "unknown",
                  st.lowercased() != "unavailable" else { return nil }
            return st
        }()
        let availableCruiseModes = cruiseModeSnap?.options ?? []

        func callService(_ domain: String, _ service: String, body: [String: Any]) async throws {
            _ = try await request("services/\(domain)/\(service)", body: body)
        }

        func verifyState(_ entityID: String, predicate: (HAEntityStateSnapshot) -> Bool) async -> HAEntityStateSnapshot? {
            var last: HAEntityStateSnapshot?
            for delayMs in verificationDelaysMs {
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
                if let snap = try? await readEntityStateSnapshot(entityID) {
                    last = snap
                    if predicate(snap) {
                        return snap
                    }
                }
            }
            return last
        }

        switch approved.action {
        case .status, .listPresets:
            var sentences = [String]()
            if approved.downgradedFromQuestion {
                sentences.append("「\(alias)」目前支持常看点位切换和全景/定点巡航，暂不支持自由任意角度的四向微调。")
            }
            if presets.isEmpty {
                sentences.append("「\(alias)」\(CameraPTZDiscovery.emptyPresetsGuidance)")
            } else {
                let presetList = presets.map(\.displayLabel).joined(separator: "、")
                var presetText = "「\(alias)」当前可用常看位置有：\(presetList)"
                if let activePresetID,
                   let current = presets.first(where: { $0.id == activePresetID }) {
                    presetText += "（当前在\(current.displayLabel)）"
                }
                sentences.append(presetText + "。")
            }
            if let cruiseEnabled {
                let modeLabel = cruiseMode.map { "（\($0)）" } ?? ""
                if cruiseEnabled {
                    sentences.append("巡航已开启\(modeLabel)。")
                } else if !availableCruiseModes.isEmpty {
                    sentences.append("巡航当前关闭，可选模式：\(availableCruiseModes.joined(separator: "、"))。")
                } else {
                    sentences.append("巡航当前关闭。")
                }
            }
            if privacyState == .masked {
                sentences.append("目前摄像头处于休眠或隐私关闭状态。")
            }
            let spoken = sentences.joined(separator: "")
            return CameraPTZResult(
                verified: true,
                denied: false,
                action: approved.action,
                cameraAlias: alias,
                spokenReply: spoken,
                detail: "已查询「\(alias)」云台状态与常看位置",
                presets: presets,
                activePresetID: activePresetID,
                cruiseEnabled: cruiseEnabled,
                cruiseMode: cruiseMode,
                availableCruiseModes: availableCruiseModes,
                capabilities: caps
            )

        case .gotoPreset:
            guard let activeEntityID = caps.activeFavAreaEntityID else {
                let msg = "「\(alias)」没有发现可切换常看位置的 Home Assistant 实体。"
                return CameraPTZResult(
                    verified: false,
                    denied: false,
                    action: .gotoPreset,
                    cameraAlias: alias,
                    spokenReply: msg,
                    detail: msg,
                    presets: presets,
                    activePresetID: activePresetID,
                    cruiseEnabled: cruiseEnabled,
                    cruiseMode: cruiseMode,
                    availableCruiseModes: availableCruiseModes,
                    capabilities: caps
                )
            }
            // Strict pre-check: MUST verify against live `fav_area` list — NEVER blindly write an unverified number!
            guard !presets.isEmpty else {
                let msg = "「\(alias)」\(CameraPTZDiscovery.emptyPresetsGuidance)"
                return CameraPTZResult(
                    verified: false,
                    denied: true,
                    action: .gotoPreset,
                    cameraAlias: alias,
                    spokenReply: msg,
                    detail: "未设置常看位置，已拒绝盲写点位编号",
                    presets: [],
                    activePresetID: activePresetID,
                    cruiseEnabled: cruiseEnabled,
                    cruiseMode: cruiseMode,
                    availableCruiseModes: availableCruiseModes,
                    capabilities: caps
                )
            }
            let query = (approved.preset ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let targetPreset = CameraPTZDiscovery.matchPreset(query, in: presets) else {
                let availableText = presets.map(\.displayLabel).joined(separator: "、")
                let msg = "「\(alias)」的常看位置里没有找到「\(query)」，目前可用的有：\(availableText)。"
                return CameraPTZResult(
                    verified: false,
                    denied: true,
                    action: .gotoPreset,
                    cameraAlias: alias,
                    spokenReply: msg,
                    detail: "常看位置「\(query)」不存在，已拒绝盲写",
                    presets: presets,
                    activePresetID: activePresetID,
                    cruiseEnabled: cruiseEnabled,
                    cruiseMode: cruiseMode,
                    availableCruiseModes: availableCruiseModes,
                    capabilities: caps
                )
            }

            try await callService("number", "set_value", body: [
                "entity_id": activeEntityID,
                "value": targetPreset.id
            ])
            let verifiedSnap = await verifyState(activeEntityID) { snap in
                guard let val = Double(snap.state), val.isFinite else { return false }
                return Int(val.rounded()) == targetPreset.id
            }
            let observedID: Int? = verifiedSnap.flatMap { snap in
                guard let val = Double(snap.state), val.isFinite else { return nil }
                return Int(val.rounded())
            }
            let ok = observedID == targetPreset.id
            let spoken = ok
                ? "已将「\(alias)」切换到常看位置「\(targetPreset.displayLabel)」。"
                : "已向「\(alias)」发送切换到「\(targetPreset.displayLabel)」的指令，但暂未确认回读位置已更新，请稍后核对。"
            return CameraPTZResult(
                verified: ok,
                denied: false,
                action: .gotoPreset,
                cameraAlias: alias,
                spokenReply: spoken,
                detail: ok ? "已切换至\(targetPreset.displayLabel)（已核验）" : "已下发切换至\(targetPreset.displayLabel)（未确认回读）",
                presets: presets,
                activePresetID: observedID ?? activePresetID,
                cruiseEnabled: cruiseEnabled,
                cruiseMode: cruiseMode,
                availableCruiseModes: availableCruiseModes,
                capabilities: caps
            )

        case .startCruise:
            guard let switchID = caps.cruiseSwitchEntityID else {
                let msg = "「\(alias)」没有发现可用的云台巡航开关实体。"
                return CameraPTZResult(
                    verified: false,
                    denied: false,
                    action: .startCruise,
                    cameraAlias: alias,
                    spokenReply: msg,
                    detail: msg,
                    presets: presets,
                    activePresetID: activePresetID,
                    cruiseEnabled: cruiseEnabled,
                    cruiseMode: cruiseMode,
                    availableCruiseModes: availableCruiseModes,
                    capabilities: caps
                )
            }

            var selectedMode: String?
            if let rawMode = approved.mode?.trimmingCharacters(in: .whitespacesAndNewlines), !rawMode.isEmpty {
                guard let modeID = caps.cruiseModeEntityID else {
                    let msg = "「\(alias)」不支持切换巡航模式，未开启巡航。"
                    return CameraPTZResult(
                        verified: false,
                        denied: true,
                        action: .startCruise,
                        cameraAlias: alias,
                        spokenReply: msg,
                        detail: msg,
                        presets: presets,
                        activePresetID: activePresetID,
                        cruiseEnabled: cruiseEnabled,
                        cruiseMode: cruiseMode,
                        availableCruiseModes: availableCruiseModes,
                        capabilities: caps
                    )
                }
                guard let matchedOption = CameraPTZDiscovery.matchCruiseMode(rawMode, in: availableCruiseModes) else {
                    let optDesc = availableCruiseModes.isEmpty
                        ? "当前未读取到可选巡航模式"
                        : "目前可选模式有：\(availableCruiseModes.joined(separator: "、"))"
                    let msg = "「\(alias)」不支持「\(rawMode)」巡航模式，\(optDesc)。"
                    return CameraPTZResult(
                        verified: false,
                        denied: true,
                        action: .startCruise,
                        cameraAlias: alias,
                        spokenReply: msg,
                        detail: "巡航模式「\(rawMode)」不在实体选项中，未写入",
                        presets: presets,
                        activePresetID: activePresetID,
                        cruiseEnabled: cruiseEnabled,
                        cruiseMode: cruiseMode,
                        availableCruiseModes: availableCruiseModes,
                        capabilities: caps
                    )
                }
                selectedMode = matchedOption
                try await callService("select", "select_option", body: [
                    "entity_id": modeID,
                    "option": matchedOption
                ])
            }

            try await callService("switch", "turn_on", body: ["entity_id": switchID])
            let verifiedSwitch = await verifyState(switchID) { $0.state.lowercased() == "on" }
            let switchOK = verifiedSwitch?.state.lowercased() == "on"

            var modeOK = true
            var observedMode = cruiseMode
            if let selectedMode, let modeID = caps.cruiseModeEntityID {
                let verifiedMode = await verifyState(modeID) { $0.state == selectedMode }
                observedMode = verifiedMode?.state ?? selectedMode
                modeOK = verifiedMode?.state == selectedMode
            }

            let allOK = switchOK && modeOK
            let modeTag = (selectedMode ?? observedMode).map { "（\($0)）" } ?? ""
            let spoken = allOK
                ? "已为「\(alias)」开启云台巡航\(modeTag)。"
                : "已向「\(alias)」发送开启巡航指令，但状态暂未确认完全更新，请稍后检查。"
            return CameraPTZResult(
                verified: allOK,
                denied: false,
                action: .startCruise,
                cameraAlias: alias,
                spokenReply: spoken,
                detail: allOK ? "已开启巡航\(modeTag)（已核验）" : "已下发开启巡航（未完全核验）",
                presets: presets,
                activePresetID: activePresetID,
                cruiseEnabled: switchOK ? true : cruiseEnabled,
                cruiseMode: observedMode,
                availableCruiseModes: availableCruiseModes,
                capabilities: caps
            )

        case .stopCruise:
            guard let switchID = caps.cruiseSwitchEntityID else {
                let msg = "「\(alias)」没有发现可用的云台巡航开关实体。"
                return CameraPTZResult(
                    verified: false,
                    denied: false,
                    action: .stopCruise,
                    cameraAlias: alias,
                    spokenReply: msg,
                    detail: msg,
                    presets: presets,
                    activePresetID: activePresetID,
                    cruiseEnabled: cruiseEnabled,
                    cruiseMode: cruiseMode,
                    availableCruiseModes: availableCruiseModes,
                    capabilities: caps
                )
            }
            try await callService("switch", "turn_off", body: ["entity_id": switchID])
            let verifiedSwitch = await verifyState(switchID) { $0.state.lowercased() == "off" }
            let ok = verifiedSwitch?.state.lowercased() == "off"
            let spoken = ok
                ? "已停止「\(alias)」的云台巡航。"
                : "已向「\(alias)」发送停止巡航指令，但暂未确认巡航开关已关闭。"
            return CameraPTZResult(
                verified: ok,
                denied: false,
                action: .stopCruise,
                cameraAlias: alias,
                spokenReply: spoken,
                detail: ok ? "已停止巡航（已核验）" : "已下发停止巡航（未确认回读）",
                presets: presets,
                activePresetID: activePresetID,
                cruiseEnabled: ok ? false : cruiseEnabled,
                cruiseMode: cruiseMode,
                availableCruiseModes: availableCruiseModes,
                capabilities: caps
            )

        case .calibrate:
            guard let buttonID = caps.calibrateButtonEntityID else {
                let msg = "「\(alias)」没有发现可用的云台校准按钮实体。"
                return CameraPTZResult(
                    verified: false,
                    denied: false,
                    action: .calibrate,
                    cameraAlias: alias,
                    spokenReply: msg,
                    detail: msg,
                    presets: presets,
                    activePresetID: activePresetID,
                    cruiseEnabled: cruiseEnabled,
                    cruiseMode: cruiseMode,
                    availableCruiseModes: availableCruiseModes,
                    capabilities: caps
                )
            }
            try await callService("button", "press", body: ["entity_id": buttonID])
            let spoken = "已触发「\(alias)」云台校准，摄像头将自动转动复位。"
            return CameraPTZResult(
                verified: true,
                denied: false,
                action: .calibrate,
                cameraAlias: alias,
                spokenReply: spoken,
                detail: "已触发云台校准",
                presets: presets,
                activePresetID: activePresetID,
                cruiseEnabled: cruiseEnabled,
                cruiseMode: cruiseMode,
                availableCruiseModes: availableCruiseModes,
                capabilities: caps
            )
        }
    }
}
