import Foundation

/// Zero-dependency Int16 Little-Endian mono PCM audio utilities for hardware voice satellites
/// (e.g. ESP32-S3, Home Assistant Voice PE, Raspberry Pi ReSpeaker) bridging 16kHz <-> 24kHz Realtime.
public enum SatelliteAudio {
    public static let satelliteSampleRate = 16_000
    public static let realtimeSampleRate = 24_000

    /// Resamples mono 16-bit signed Little-Endian PCM between arbitrary sample rates using linear interpolation.
    public static func resamplePCM16(_ data: Data, from inputRate: Int, to outputRate: Int) -> Data {
        guard inputRate > 0, outputRate > 0 else { return Data() }
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return Data() }
        if inputRate == outputRate {
            return data.prefix(sampleCount * 2)
        }

        let input: [Int16] = data.withUnsafeBytes { raw in
            var arr = [Int16](repeating: 0, count: sampleCount)
            for i in 0..<sampleCount {
                let lo = UInt16(raw[i * 2])
                let hi = UInt16(raw[i * 2 + 1])
                arr[i] = Int16(bitPattern: lo | (hi << 8))
            }
            return arr
        }

        let outCount = max(1, Int((Double(sampleCount) * Double(outputRate) / Double(inputRate)).rounded()))
        var out = Data(capacity: outCount * 2)
        let ratio = Double(inputRate) / Double(outputRate)

        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = Int(pos)
            let frac = pos - Double(idx)
            let s0 = Double(input[min(idx, sampleCount - 1)])
            let s1 = Double(input[min(idx + 1, sampleCount - 1)])
            let interp = s0 + (s1 - s0) * frac
            let clamped = Int16(max(Double(Int16.min), min(Double(Int16.max), interp.rounded())))
            let bits = UInt16(bitPattern: clamped)
            out.append(UInt8(bits & 0xFF))
            out.append(UInt8(bits >> 8))
        }
        return out
    }

    /// Convenience helper: hardware satellite 16kHz -> OpenAI Realtime 24kHz.
    public static func upsample16kTo24k(_ pcm16k: Data) -> Data {
        resamplePCM16(pcm16k, from: satelliteSampleRate, to: realtimeSampleRate)
    }

    /// Convenience helper: OpenAI Realtime 24kHz -> hardware satellite 16kHz.
    public static func downsample24kTo16k(_ pcm24k: Data) -> Data {
        resamplePCM16(pcm24k, from: realtimeSampleRate, to: satelliteSampleRate)
    }

    /// Computes normalized RMS energy in [0.0, 1.0] for silence / activity detection.
    public static func rmsEnergy(_ pcm16: Data) -> Double {
        let count = pcm16.count / 2
        guard count > 0 else { return 0 }
        var sumSq: Double = 0
        pcm16.withUnsafeBytes { raw in
            for i in 0..<count {
                let lo = UInt16(raw[i * 2])
                let hi = UInt16(raw[i * 2 + 1])
                let sample = Double(Int16(bitPattern: lo | (hi << 8))) / 32768.0
                sumSq += sample * sample
            }
        }
        return (sumSq / Double(count)).squareRoot()
    }
}
