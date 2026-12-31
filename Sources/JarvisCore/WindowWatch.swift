import AppKit
import ScreenCaptureKit
import Observation

/// Only one local window, and only during a task. No upload in the sampling loop.
@MainActor @Observable public final class WindowWatch {
    public private(set) var frames = 0
    public private(set) var changes = 0
    public private(set) var name: String?
    @ObservationIgnored private var task:Task<Void,Never>?
    @ObservationIgnored private var latest:Desktop.Frame?
    private var searching = false
    private var pid:pid_t?
    private var updated = ContinuousClock.now
    private var revision = UUID()
    public init() {}

    public func stop() {
        revision = UUID()
        task?.cancel()
        task = nil
        frames = 0
        changes = 0
        name = nil
        latest = nil
        pid = nil
    }

    public static func allowed(_ app:NSRunningApplication) -> Bool {
        app.processIdentifier != getpid() && !app.isTerminated && app.activationPolicy == .regular &&
        !["password","keychain","wallet","terminal","iterm","systempreferences"].contains(where:(app.bundleIdentifier ?? "").lowercased().contains)
    }

    public func follow(_ app:NSRunningApplication) {
        guard pid != app.processIdentifier else { return }
        stop()
        guard CGPreflightScreenCaptureAccess(), Self.allowed(app) else { return }
        frames = 0
        changes = 0
        pid = app.processIdentifier
        let token = revision
        task = Task { [weak self] in
            while !Task.isCancelled, !app.isTerminated {
                guard let self, self.revision == token else { return }
                if app.isActive {
                    let frame = try? await Desktop.capture(app,front:true)
                    guard token == self.revision, !Task.isCancelled else { return }
                    if let frame, app.isActive {
                        if let old = self.latest, old.window.windowID != frame.window.windowID ||
                            (Desktop.frameChange(old.image,frame.image) ?? 0) > 1.5 { self.changes += 1 }
                        self.latest = frame
                        self.updated = .now
                        self.frames += 1
                        self.name = app.localizedName
                    } else { self.latest = nil; self.name = nil }
                } else { self.latest = nil; self.name = nil }
                do { try await Task.sleep(for:.milliseconds(self.searching ? 110 : 215)) } catch { return }
            }
        }
    }

    public func recent(_ app:NSRunningApplication,maxAge:Duration = .milliseconds(325)) -> Desktop.Frame? {
        guard pid == app.processIdentifier, app.isActive, updated.duration(to:.now) < maxAge,
              let latest, Desktop.frontWindow(app) == latest.window.windowID else { return nil }
        return latest
    }

    /// Observe a transition then a stable frame. Bound the wait for animated results.
    public func waitForSearch(_ app:NSRunningApplication) async throws {
        searching = true
        defer { searching = false }
        let baseline = changes
        let before = frames
        var lastChange = changes
        var lastFrame = before
        let start = ContinuousClock.now
        while start.duration(to:.now) < .milliseconds(1550) {
            try await Task.sleep(for:.milliseconds(60))
            guard app.isActive else { throw Problem.message("目标已切换，已停止") }
            guard frames > lastFrame, recent(app) != nil else { continue }
            lastFrame = frames
            if frames >= before + 4, changes > baseline, changes == lastChange, start.duration(to:.now) >= .milliseconds(520) { return }
            lastChange = changes
        }
    }
}
