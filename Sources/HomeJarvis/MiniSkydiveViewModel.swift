// Adapted from MiG-NJU/MiniSkydive b7c2c19, Apache-2.0.
// HomeJarvis runs its task session in process. The paired phone supplies voice input.
import AppKit
import Combine
import JarvisLink
import MiniSkydiveKit

@MainActor final class MiniSkydiveViewModel: ObservableObject {
    let controller: Controller
    let overlay = OverlayController()
    private let speech = SpeechOutputEngine()
    private var bubbleDismissWork: DispatchWorkItem?
    private var observer: AnyCancellable?
    @Published var draftText = ""
    @Published var bubble: LiveBubble?
    @Published private(set) var isSpeaking = false
    @Published private(set) var ttsEnabled = UserDefaults.standard.bool(forKey:"jarvis.tts")
    @Published var routeRepliesToCaptions = UserDefaults.standard.bool(forKey:"jarvis.captions") {
        didSet {
            overlay.model.routeRepliesToCaptions = routeRepliesToCaptions
            UserDefaults.standard.set(routeRepliesToCaptions,forKey:"jarvis.captions")
        }
    }

    var liveEnabled: Bool { controller.pairing != nil }
    var micLevel: Double { controller.busy ? 0.32 : 0 }

    init(_ controller:Controller) {
        self.controller = controller
        overlay.model.routeRepliesToCaptions = routeRepliesToCaptions
        observer = overlay.model.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        speech.onSpeakingChanged = { [weak self] speaking in
            Task { @MainActor in self?.isSpeaking = speaking }
        }
        controller.onFeedback = { [weak self] in self?.receive($0) }
        controller.onClick = { [weak self] point in
            self?.overlay.showVirtualCursor(atDisplayPoint:point,verb:"click")
            self?.overlay.showClickRipple(atDisplayPoint:point)
        }
    }

    func shortcut(for action:GlobalHotkeyAction) -> GlobalShortcut { action.defaultShortcut }

    func submitDraft() {
        let text = draftText.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 240, controller.pending == nil else { return }
        draftText = ""
        Task { await controller.steer(text) }
    }

    func stopCurrentTask() {
        speech.stop()
        overlay.hideVirtualCursor()
        controller.interrupt()
    }

    func toggleTTS() {
        ttsEnabled.toggle()
        if !ttsEnabled { speech.stop() }
        UserDefaults.standard.set(ttsEnabled,forKey:"jarvis.tts")
    }

    func dismissBubble() {
        bubbleDismissWork?.cancel()
        bubble = nil
    }

    private func receive(_ event:Feedback) {
        let inFlight = event.inProgress == true
        if inFlight && speech.isSpeaking { speech.stop() }
        let request = controller.history.turns.last?.request
        let reply = event.answer ?? event.message
        let last = event.actions?.last
        let lines = [request.map { "我  " + $0 }, last == reply ? nil : last,
                     inFlight ? reply : "Jarvis  " + reply].compactMap { $0 }
        let useCaption = !inFlight && routeRepliesToCaptions && event.pending == nil
        if useCaption { overlay.showCaption(reply) }
        if !controller.handsFreeTurn && !controller.realtimePhoneTurn && !inFlight && ttsEnabled && event.pending == nil && event.warning != true {
            speech.speakNative(text:reply)
        }
        presentBubble(LiveBubble(text:lines.joined(separator:"\n"),isTranscript:inFlight,
                                 isFinal:!inFlight,usesScreenCaption:useCaption),
                      autoDismissAfter:inFlight ? nil : 12)
    }
    private func presentBubble(_ newBubble: LiveBubble, autoDismissAfter seconds: Double?) {
        bubbleDismissWork?.cancel()
        bubble = newBubble
        if let seconds {
            let work = DispatchWorkItem { [weak self] in
                if self?.bubble?.id == newBubble.id {
                    self?.bubble = nil
                }
            }
            bubbleDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }
}
