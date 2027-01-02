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

    public static let directory: URL = resolve(
        environment: ProcessInfo.processInfo.environment,
        processName: ProcessInfo.processInfo.processName,
        bundlePath: Bundle.main.bundlePath
    )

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

    static func isTestProcess(environment: [String: String], processName: String, bundlePath: String) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil {
            return true
        }
        let name = processName.lowercased()
        if name == "xctest" || name.hasPrefix("swiftpm-testing-helper") || name.hasSuffix("packagetests") {
            return true
        }
        return bundlePath.hasSuffix(".xctest")
    }
}
