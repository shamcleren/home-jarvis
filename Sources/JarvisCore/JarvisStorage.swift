import Foundation

/// Single source of truth for where Home Jarvis persists local data
/// (memory, audit ledger, family timers/lists/scenes/members).
///
/// Resolution order:
/// 1. `JARVIS_DATA_DIR` environment variable (explicit override, used by `Scripts/check.sh`).
/// 2. Automated test processes (`swift test`, `xctest`, `swiftpm-testing-helper`) get an isolated per-process
///    temporary directory, so running the suite on the Mac mini acceptance host can never overwrite the real
///    household memory or rotate real entries out of the audit ledger.
/// 3. Otherwise `~/Library/Application Support/HomeJarvis`.
public enum JarvisStorage {
    public static let environmentKey = "JARVIS_DATA_DIR"
    public static let allowLiveGUITestsEnvironmentKey = "JARVIS_ALLOW_LIVE_GUI_TESTS"

    public static let directory: URL = resolve(
        environment: ProcessInfo.processInfo.environment,
        processName: ProcessInfo.processInfo.processName,
        bundlePath: Bundle.main.bundlePath
    )

    public static var isRunningUnitTests: Bool {
        isTestProcess(
            environment: ProcessInfo.processInfo.environment,
            processName: ProcessInfo.processInfo.processName,
            bundlePath: Bundle.main.bundlePath,
            arguments: CommandLine.arguments
        )
    }

    private static let testProcessSuiteName = "local.homejarvis.tests.shared.\(ProcessInfo.processInfo.processIdentifier)"

    /// Returns `UserDefaults.standard` in production, or a clean process-isolated suite in unit tests
    /// so automated test runs never read or pollute the host's real HomeJarvis preferences.
    @MainActor
    public static let defaultUserDefaults: UserDefaults = {
        guard isRunningUnitTests else { return .standard }
        let suite = UserDefaults(suiteName: testProcessSuiteName) ?? .standard
        suite.removePersistentDomain(forName: testProcessSuiteName)
        return suite
    }()

    /// Creates a fresh isolated `UserDefaults` suite for unit tests so individual `Controller` instances
    /// never read host preferences or pollute `UserDefaults.standard` or sibling tests.
    public static func makeIsolatedUserDefaults(tag: String = "isolated") -> (defaults: UserDefaults, suiteName: String) {
        let name = "local.homejarvis.tests.\(tag).\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name) ?? .standard
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    /// Returns `true` for normal production launches. In unit test processes, returns `false` unless
    /// `JARVIS_ALLOW_LIVE_GUI_TESTS=1` is explicitly set, preventing unmocked tests from launching real apps,
    /// presenting floating windows, speaking on host speakers, or injecting real input events.
    public static func allowsLiveGUISideEffects(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processName: String = ProcessInfo.processInfo.processName,
        bundlePath: String = Bundle.main.bundlePath,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        guard isTestProcess(
            environment: environment,
            processName: processName,
            bundlePath: bundlePath,
            arguments: arguments
        ) else {
            return true
        }
        let flag = environment[allowLiveGUITestsEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return flag == "1" || flag == "true" || flag == "yes"
    }

    /// Guardrail invoked immediately before real desktop/GUI/host-mutating operations (`NSWorkspace.openApplication`,
    /// `Desktop.open`/`activate`/`execute`/`capture`, `Media.perform`, mutating `SystemAudio`, etc.).
    public static func requireLiveGUISideEffects(_ operation: String) throws {
        guard allowsLiveGUISideEffects() else {
            throw Problem.message(
                "测试环境已拦截宿主机真实桌面/硬件操作（\(operation)），请注入 mock 或设置 \(allowLiveGUITestsEnvironmentKey)=1。"
            )
        }
    }

    static func resolve(environment: [String: String], processName: String, bundlePath: String) -> URL {
        if let override = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(filePath: override, directoryHint: .isDirectory)
        }
        if isTestProcess(environment: environment, processName: processName, bundlePath: bundlePath) {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("HomeJarvisTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".home-jarvis")
        return base.appendingPathComponent("HomeJarvis", isDirectory: true)
    }

    public static func isTestProcess(
        environment: [String: String],
        processName: String,
        bundlePath: String,
        arguments: [String] = []
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil {
            return true
        }
        let name = processName.lowercased()
        if name == "xctest" || name.hasPrefix("swiftpm-testing-helper") || name.hasSuffix("packagetests") {
            return true
        }
        if bundlePath.hasSuffix(".xctest") {
            return true
        }
        return arguments.contains { arg in
            let lower = arg.lowercased()
            return lower.contains("swiftpm-testing-helper") || lower.hasSuffix(".xctest")
        }
    }
}
