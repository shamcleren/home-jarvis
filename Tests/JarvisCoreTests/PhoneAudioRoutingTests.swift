import Foundation
import Testing
@testable import JarvisLink

/// Pure in-memory tests covering the iPhone loudspeaker routing guard, tanh soft-clipping gain boost,
/// Living Nebula Orb 5-state & low-power cadence resolver, unified orb gesture state machine,
/// and source-contract checks on `Phone/`. Zero host audio, GUI, network, or UserDefaults side effects.
@Suite struct PhoneAudioRoutingTests {
    // MARK: - Reference Pure Models (Mirrored from Phone/VoiceEngine.swift & Phone/LivingNebulaOrbView.swift)

    private enum RoutePolicy {
        static let playbackGain: Float = 1.45

        private static let builtInPorts: Set<String> = [
            "Receiver",
            "Speaker"
        ]

        private static let explicitExternalPorts: Set<String> = [
            "BluetoothHFP",
            "BluetoothA2DPOutput",
            "BluetoothLE",
            "Headphones",
            "HeadsetMic",
            "AirPlay",
            "CarAudio",
            "USBAudio",
            "LineOut",
            "HDMIOutput"
        ]

        static func hasExternalOutput(_ ports: [String]) -> Bool {
            ports.contains { explicitExternalPorts.contains($0) || !builtInPorts.contains($0) }
        }

        static func shouldForceSpeaker(_ ports: [String]) -> Bool {
            !hasExternalOutput(ports)
        }

        static func needsSpeakerReassertion(_ ports: [String]) -> Bool {
            guard shouldForceSpeaker(ports) else { return false }
            if ports.isEmpty { return true }
            return ports.contains { $0 != "Speaker" }
        }

        static func boostedFloatSample(fromLittleEndianInt16 sample: Int16, gain: Float = playbackGain) -> Float {
            let normalized = Float(Int16(littleEndian: sample)) * (1.0 / 32768.0)
            return tanhf(normalized * gain)
        }
    }

    private enum WorkKind: Equatable {
        case thinking, looking, acting, drawing
    }

    private enum OrbVisualState: Equatable {
        case idle
        case listening(cancelling: Bool)
        case working(kind: WorkKind, label: String)
        case speaking
        case offlineOrWarning(label: String)
    }

    private struct CadencePolicy: Equatable {
        let paused: Bool
        let minimumInterval: TimeInterval

        static func resolve(state: OrbVisualState, isForeground: Bool, reduceMotion: Bool) -> CadencePolicy {
            guard isForeground, !reduceMotion else {
                return CadencePolicy(paused: true, minimumInterval: 1.0)
            }
            switch state {
            case .idle, .offlineOrWarning:
                return CadencePolicy(paused: false, minimumInterval: 1.0 / 20.0)
            case .working:
                return CadencePolicy(paused: false, minimumInterval: 1.0 / 45.0)
            case .listening, .speaking:
                return CadencePolicy(paused: false, minimumInterval: 1.0 / 60.0)
            }
        }
    }

    private struct OrbGestureMachine: Equatable {
        static let holdThreshold: TimeInterval = 0.22
        static let cancelDistance: Double = 65.0

        enum Phase: Equatable {
            case idle
            case pressing(startedAt: TimeInterval, startY: Double, wasBusy: Bool)
            case holding(startedAt: TimeInterval, startY: Double, cancelling: Bool)
        }

        enum Action: Equatable {
            case visualPressChanged(Bool)
            case cancelZoneChanged(Bool)
            case hapticTap
            case hapticHoldStart
            case hapticCancelToggle
            case beginVoiceCapture
            case endVoiceCapture(cancel: Bool)
            case tapInterrupt
            case tapWhenIdle
        }

        private(set) var phase: Phase = .idle

        mutating func touchDown(at now: TimeInterval, y: Double, isBusy: Bool) -> [Action] {
            guard phase == .idle else { return [] }
            phase = .pressing(startedAt: now, startY: y, wasBusy: isBusy)
            return [.visualPressChanged(true)]
        }

        mutating func holdTimerFired(at now: TimeInterval) -> [Action] {
            guard case let .pressing(startedAt, startY, _) = phase else { return [] }
            guard now - startedAt >= Self.holdThreshold - 0.005 else { return [] }
            phase = .holding(startedAt: startedAt, startY: startY, cancelling: false)
            return [.hapticHoldStart, .beginVoiceCapture]
        }

        mutating func touchMoved(at now: TimeInterval, y: Double) -> [Action] {
            switch phase {
            case .idle:
                return []
            case let .pressing(startedAt, startY, _):
                if (y - startY) < -Self.cancelDistance {
                    phase = .idle
                    return [.visualPressChanged(false), .cancelZoneChanged(false)]
                }
                if now - startedAt >= Self.holdThreshold {
                    phase = .holding(startedAt: startedAt, startY: startY, cancelling: false)
                    return [.hapticHoldStart, .beginVoiceCapture]
                }
                return []
            case let .holding(startedAt, startY, cancelling):
                let nowCancelling = (y - startY) < -Self.cancelDistance
                guard nowCancelling != cancelling else { return [] }
                phase = .holding(startedAt: startedAt, startY: startY, cancelling: nowCancelling)
                return [.hapticCancelToggle, .cancelZoneChanged(nowCancelling)]
            }
        }

        mutating func touchUp(at now: TimeInterval, y: Double) -> [Action] {
            switch phase {
            case .idle:
                return []
            case let .pressing(_, startY, wasBusy):
                phase = .idle
                if (y - startY) < -Self.cancelDistance {
                    return [.visualPressChanged(false)]
                }
                if wasBusy {
                    return [.visualPressChanged(false), .hapticTap, .tapInterrupt]
                }
                return [.visualPressChanged(false), .hapticTap, .tapWhenIdle]
            case let .holding(_, startY, cancelling):
                phase = .idle
                let finalCancel = cancelling || ((y - startY) < -Self.cancelDistance)
                return [.visualPressChanged(false), .cancelZoneChanged(false), .endVoiceCapture(cancel: finalCancel)]
            }
        }

        mutating func touchCancelled() -> [Action] {
            switch phase {
            case .idle:
                return []
            case .pressing:
                phase = .idle
                return [.visualPressChanged(false), .cancelZoneChanged(false)]
            case .holding:
                phase = .idle
                return [.visualPressChanged(false), .cancelZoneChanged(false), .endVoiceCapture(cancel: true)]
            }
        }
    }

    // MARK: - 1. Audio Route Guard Policy

    @Test func speakerRouteGuardForcesSpeakerWhenInternalAndRespectsExternalDevices() {
        // Internal or empty routes must force speaker.
        #expect(RoutePolicy.shouldForceSpeaker([]))
        #expect(RoutePolicy.needsSpeakerReassertion([]))

        #expect(RoutePolicy.shouldForceSpeaker(["Receiver"]))
        #expect(RoutePolicy.needsSpeakerReassertion(["Receiver"]))

        // Already purely on built-in speaker: shouldForceSpeaker is true on initial setup,
        // while needsSpeakerReassertion is false so route-change notifications never loop.
        #expect(RoutePolicy.shouldForceSpeaker(["Speaker"]))
        #expect(!RoutePolicy.needsSpeakerReassertion(["Speaker"]))

        // External headphones / Bluetooth / AirPlay / CarPlay / USB must NOT be overridden.
        for port in [
            "BluetoothHFP",
            "BluetoothA2DPOutput",
            "BluetoothLE",
            "Headphones",
            "HeadsetMic",
            "AirPlay",
            "CarAudio",
            "USBAudio",
            "LineOut",
            "HDMIOutput"
        ] {
            #expect(RoutePolicy.hasExternalOutput([port]))
            #expect(!RoutePolicy.shouldForceSpeaker([port]))
            #expect(!RoutePolicy.needsSpeakerReassertion([port]))
            // Even when mixed with built-in speaker, external presence wins.
            #expect(!RoutePolicy.shouldForceSpeaker(["Speaker", port]))
        }
    }

    // MARK: - 2. Soft-Clipping Gain Boost Math

    @Test func softClippingGainBoostsSpeechSmoothlyWithoutHardClipping() {
        // Exact silence stays exact zero.
        #expect(RoutePolicy.boostedFloatSample(fromLittleEndianInt16: 0) == 0)

        // Typical speech levels receive a clean loudness lift (~+3 dB) with minimal harmonic distortion.
        let lowSample = Int16(3277) // ~0.10 full scale
        let lowIn = Float(lowSample) / 32768.0
        let lowOut = RoutePolicy.boostedFloatSample(fromLittleEndianInt16: lowSample.littleEndian)
        #expect(lowOut > lowIn * 1.40)
        #expect(lowOut < lowIn * 1.46)

        // Strict antisymmetry and strict monotonicity across the full Int16 range.
        var previous: Float = -2.0
        for value in stride(from: Int(Int16.min), through: Int(Int16.max), by: 257) {
            let s = Int16(value)
            let y = RoutePolicy.boostedFloatSample(fromLittleEndianInt16: s.littleEndian)
            #expect(y.isFinite)
            #expect(y > -1.0 && y < 1.0)
            #expect(y >= previous)
            previous = y
        }

        for mag in [Int16(500), 4000, 12000, 28000, Int16.max] {
            let pos = RoutePolicy.boostedFloatSample(fromLittleEndianInt16: mag.littleEndian)
            let neg = RoutePolicy.boostedFloatSample(fromLittleEndianInt16: (-mag).littleEndian)
            #expect(abs(pos + neg) < 0.0001)
        }

        // Full-scale peaks stay safely below 0 dBFS headroom (~0.896).
        let maxOut = RoutePolicy.boostedFloatSample(fromLittleEndianInt16: Int16.max.littleEndian)
        let minOut = RoutePolicy.boostedFloatSample(fromLittleEndianInt16: Int16.min.littleEndian)
        #expect(maxOut > 0.85 && maxOut < 0.95)
        #expect(minOut < -0.85 && minOut > -0.95)
    }

    // MARK: - 3. Unified Orb Gesture State Machine

    @Test func orbGestureDistinguishesTapHoldSlideCancelWithoutEmptyVoiceUtterances() {
        // (a) Short tap (< 220ms) while idle triggers tapWhenIdle and NEVER starts voice capture.
        var machine = OrbGestureMachine()
        #expect(machine.touchDown(at: 10.0, y: 500, isBusy: false) == [.visualPressChanged(true)])
        let idleTapActions = machine.touchUp(at: 10.12, y: 500)
        #expect(idleTapActions == [.visualPressChanged(false), .hapticTap, .tapWhenIdle])
        #expect(!idleTapActions.contains(.beginVoiceCapture))
        #expect(machine.phase == .idle)

        // (b) Short tap (< 220ms) while assistant is speaking/working triggers immediate tapInterrupt.
        #expect(machine.touchDown(at: 20.0, y: 500, isBusy: true) == [.visualPressChanged(true)])
        let interruptActions = machine.touchUp(at: 20.09, y: 496)
        #expect(interruptActions == [.visualPressChanged(false), .hapticTap, .tapInterrupt])
        #expect(machine.phase == .idle)

        // (c) Hold >= 220ms starts capture immediately and commits on normal release.
        #expect(machine.touchDown(at: 30.0, y: 500, isBusy: false) == [.visualPressChanged(true)])
        #expect(machine.holdTimerFired(at: 30.22) == [.hapticHoldStart, .beginVoiceCapture])
        #expect(machine.touchUp(at: 31.8, y: 495) == [
            .visualPressChanged(false),
            .cancelZoneChanged(false),
            .endVoiceCapture(cancel: false)
        ])
        #expect(machine.phase == .idle)

        // (d) Slide up >= 65pt during hold enters cancel zone and cancels on release.
        #expect(machine.touchDown(at: 40.0, y: 500, isBusy: true) == [.visualPressChanged(true)])
        #expect(machine.holdTimerFired(at: 40.22) == [.hapticHoldStart, .beginVoiceCapture])
        #expect(machine.touchMoved(at: 40.5, y: 420) == [.hapticCancelToggle, .cancelZoneChanged(true)])
        #expect(machine.touchMoved(at: 40.7, y: 480) == [.hapticCancelToggle, .cancelZoneChanged(false)])
        #expect(machine.touchMoved(at: 40.9, y: 410) == [.hapticCancelToggle, .cancelZoneChanged(true)])
        #expect(machine.touchUp(at: 41.0, y: 410) == [
            .visualPressChanged(false),
            .cancelZoneChanged(false),
            .endVoiceCapture(cancel: true)
        ])

        // (e) Quick upward swipe before 220ms aborts cleanly without firing tap or capture.
        #expect(machine.touchDown(at: 50.0, y: 500, isBusy: false) == [.visualPressChanged(true)])
        #expect(machine.touchMoved(at: 50.08, y: 420) == [.visualPressChanged(false), .cancelZoneChanged(false)])
        #expect(machine.touchUp(at: 50.10, y: 420) == [])

        // (f) System touch cancellation during hold cancels capture cleanly and resets to idle.
        #expect(machine.touchDown(at: 60.0, y: 500, isBusy: false) == [.visualPressChanged(true)])
        #expect(machine.holdTimerFired(at: 60.22) == [.hapticHoldStart, .beginVoiceCapture])
        #expect(machine.touchCancelled() == [
            .visualPressChanged(false),
            .cancelZoneChanged(false),
            .endVoiceCapture(cancel: true)
        ])
        #expect(machine.phase == .idle)
    }

    // MARK: - 4. Living Nebula Cadence Policy

    @Test func nebulaAnimationPolicyPausesInBackgroundOrReduceMotionAndScalesCadence() {
        #expect(CadencePolicy.resolve(state: .working(kind: .acting, label: "正在操控 Mac…"), isForeground: false, reduceMotion: false).paused)
        #expect(CadencePolicy.resolve(state: .listening(cancelling: false), isForeground: true, reduceMotion: true).paused)

        let idle = CadencePolicy.resolve(state: .idle, isForeground: true, reduceMotion: false)
        let working = CadencePolicy.resolve(state: .working(kind: .drawing, label: "正在画图…"), isForeground: true, reduceMotion: false)
        let listening = CadencePolicy.resolve(state: .listening(cancelling: false), isForeground: true, reduceMotion: false)

        #expect(!idle.paused && idle.minimumInterval >= 0.049)
        #expect(!working.paused && working.minimumInterval < idle.minimumInterval)
        #expect(!listening.paused && listening.minimumInterval <= working.minimumInterval)
    }

    // MARK: - 5. Source-Contract Verification on Phone/ Targets

    @Test func phoneSourcesSatisfySpeakerRoutingAndUnifiedOrbContracts() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // JarvisCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root

        let voiceSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Phone/VoiceEngine.swift"),
            encoding: .utf8
        )
        let remoteSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Phone/Remote.swift"),
            encoding: .utf8
        )
        let orbSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Phone/LivingNebulaOrbView.swift"),
            encoding: .utf8
        )
        let pbxproj = try String(
            contentsOf: repoRoot.appendingPathComponent("Phone/JarvisRemote.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )

        // VoiceEngine loudspeaker routing & gain invariants.
        #expect(voiceSource.contains("mode: .videoChat"))
        #expect(!voiceSource.contains("mode: .voiceChat"))
        #expect(voiceSource.contains("overrideOutputAudioPort(.speaker)"))
        #expect(voiceSource.contains("playerNode.volume = 1.0"))
        #expect(voiceSource.contains("tanhf("))
        #expect(voiceSource.contains("static let playbackGain: Float = 1.45"))
        #expect(voiceSource.contains("reassertSpeakerRouteIfNeededOnAudioQueue()"))

        // Unified Living Nebula Orb invariants: no standalone holdButton / PressToTalkPad.
        #expect(orbSource.contains("struct LivingNebulaOrbView"))
        #expect(orbSource.contains("struct OrbTouchSurface"))
        #expect(orbSource.contains("struct OrbGestureStateMachine"))
        #expect(orbSource.contains("static let holdThresholdSeconds: TimeInterval = 0.22"))
        #expect(pbxproj.contains("LivingNebulaOrbView.swift"))

        #expect(remoteSource.contains("LivingNebulaOrbView("))
        #expect(remoteSource.contains("OrbTouchSurface("))
        #expect(!remoteSource.contains("private var holdButton"))
        #expect(!remoteSource.contains("PressToTalkPad"))

        // Preserved flagship capabilities: PencilKit sketch & rich media delivery.
        #expect(remoteSource.contains("SketchAnnotationSheet("))
        #expect(remoteSource.contains("RemoteThread(history: phone.history)"))
    }
}
