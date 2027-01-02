import Foundation

/// Hardware voice satellite command messages (JSON over WebSocket/TLS or TCP bridge).
/// Designed so ESP32-S3 / Home Assistant Voice PE / Raspberry Pi satellites can plug directly into `RealtimeHub`.
public enum SatelliteCommand: Codable, Equatable, Sendable {
    case wake(room: String?, sampleRate: Int?)
    case commit
    case cancel
    case interrupt
    case text(String)
    case ping
}

public enum SatelliteOutbound: Equatable, Sendable {
    case audioPCM(Data, sampleRate: Int)
    case jsonEvent(Data)
}

/// Protocol adapter converting between a hardware satellite's 16kHz PCM + simple JSON control messages
/// and Jarvis's internal 24kHz `StreamFrame` stream.
public final class SatelliteSessionAdapter: @unchecked Sendable {
    public let room: String
    public private(set) var sampleRate: Int
    private var activeTurnID: UUID?
    private let lock = NSLock()

    public init(room: String = "客厅", sampleRate: Int = SatelliteAudio.satelliteSampleRate) {
        self.room = room
        self.sampleRate = sampleRate > 0 ? sampleRate : SatelliteAudio.satelliteSampleRate
    }

    public func currentTurnID() -> UUID? {
        lock.withLock { activeTurnID }
    }

    /// Converts an inbound satellite JSON command into a `StreamFrame` for `RealtimeHub`.
    public func adaptInboundCommand(_ data: Data) -> StreamFrame? {
        guard let cmd = try? JSONDecoder().decode(SatelliteCommand.self, from: data) else { return nil }
        switch cmd {
        case .wake(_, let rate):
            let id = UUID()
            lock.withLock {
                if let rate, rate >= 8000 && rate <= 48000 { self.sampleRate = rate }
                self.activeTurnID = id
            }
            return try? StreamFrame.control(.startTalk(turnID: id))
        case .commit:
            guard let id = lock.withLock({ activeTurnID }) else { return nil }
            return try? StreamFrame.control(.commitTalk(turnID: id))
        case .cancel:
            guard let id = lock.withLock({
                let cur = activeTurnID
                activeTurnID = nil
                return cur
            }) else { return nil }
            return try? StreamFrame.control(.cancelTalk(turnID: id))
        case .interrupt:
            lock.withLock { activeTurnID = nil }
            return try? StreamFrame.control(.interrupt)
        case .text(let body):
            let id = UUID()
            lock.withLock { activeTurnID = id }
            return try? StreamFrame.control(.textTurn(turnID: id, text: body))
        case .ping:
            return nil
        }
    }

    /// Converts inbound satellite mono Int16 PCM (default 16kHz) to 24kHz `audioUp` frame for `RealtimeHub`.
    public func adaptInboundAudio(_ pcm: Data) -> StreamFrame {
        let rate = lock.withLock { sampleRate }
        let pcm24k = SatelliteAudio.resamplePCM16(pcm, from: rate, to: SatelliteAudio.realtimeSampleRate)
        return StreamFrame(kind: .audioUp, payload: pcm24k)
    }

    /// Converts outbound `StreamFrame` (24kHz audioDown or StreamEvent) back to satellite format.
    public func adaptOutbound(_ frame: StreamFrame) -> SatelliteOutbound? {
        switch frame.kind {
        case .audioDown:
            let rate = lock.withLock { sampleRate }
            let down = SatelliteAudio.resamplePCM16(frame.payload, from: SatelliteAudio.realtimeSampleRate, to: rate)
            return .audioPCM(down, sampleRate: rate)
        case .event:
            if let ev = frame.decodeEvent() {
                if case .turnDone = ev {
                    lock.withLock { activeTurnID = nil }
                } else if case .interrupted = ev {
                    lock.withLock { activeTurnID = nil }
                }
            }
            return .jsonEvent(frame.payload)
        case .audioUp, .control, .mediaDown:
            return nil
        }
    }
}
