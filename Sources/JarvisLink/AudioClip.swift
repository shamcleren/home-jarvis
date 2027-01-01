import AVFoundation

/// Serializes the final player operation with stop/reset, not PCM conversion
/// or engine startup. A queued buffer retains its original generation.
final class PlaybackGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    var current: UInt64 { withCurrent { $0 } }

    func withCurrent<T>(_ action: (UInt64) -> T) -> T {
        lock.withLock { action(generation) }
    }

    func ifCurrent(_ token: UInt64, _ action: () -> Void) {
        withCurrent { current in
            if current == token { action() }
        }
    }

    func interrupt(_ stop: () -> Void) {
        lock.withLock {
            generation &+= 1
            stop()
        }
    }
}

// The audio tap is the sole writer. The UI drains complete PCM chunks under the same lock.
public final class AudioClip: @unchecked Sendable {
    private let lock = NSLock()
    private let converter: AVAudioConverter
    private var data = Data()
    private var failed = false

    public init?(_ input: AVAudioFormat) {
        guard input.sampleRate > 0, input.channelCount > 0,
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.converter = converter
    }

    public func install(on input: AVAudioInputNode, format: AVAudioFormat) {
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [self] buffer, _ in
            self.append(buffer)
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed, let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 8192) else { return }
        var used = false
        let result = converter.convert(to: out, error: nil) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true
            status.pointee = .haveData
            return buffer
        }
        guard result != .error, let ptr = out.int16ChannelData?[0],
              data.count + Int(out.frameLength)*2 <= 384000 else { failed = true; return }
        data.append(Data(bytes: ptr, count: Int(out.frameLength)*2))
    }

    private var offset = 0
    public func drain() -> Data {
        lock.lock()
        defer { lock.unlock() }
        defer { offset = data.count }
        return data.subdata(in:offset..<data.count)
    }

    public func finish() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return failed || data.count < 8000 ? nil : data
    }
}
