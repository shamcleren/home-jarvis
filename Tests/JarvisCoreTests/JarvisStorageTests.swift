import Foundation
import Testing
@testable import JarvisCore

@Suite struct JarvisStorageTests {
    @Test func testProcessesNeverResolveToRealApplicationSupport() {
        let real = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("HomeJarvis", isDirectory: true).standardizedFileURL.path
        // The running test process itself must be isolated (either via JARVIS_DATA_DIR or auto-detection).
        #expect(JarvisStorage.directory.standardizedFileURL.path != real)
        #expect(!AuditLogStore.defaultURL.path.hasPrefix(real))
        #expect(!MemoryStore.defaultURL.path.hasPrefix(real))
    }

    @Test func resolutionOrder() {
        let override = JarvisStorage.resolve(
            environment: [JarvisStorage.environmentKey: "/tmp/jarvis-data"],
            processName: "HomeJarvis",
            bundlePath: "/Applications/HomeJarvis.app"
        )
        #expect(override.path == "/tmp/jarvis-data")

        for name in ["xctest", "swiftpm-testing-helper", "HomeJarvisPackageTests"] {
            #expect(JarvisStorage.isTestProcess(environment: [:], processName: name, bundlePath: "/x"))
        }
        #expect(JarvisStorage.isTestProcess(environment: ["XCTestConfigurationFilePath": "/x"], processName: "HomeJarvis", bundlePath: "/x"))
        #expect(JarvisStorage.isTestProcess(environment: [:], processName: "foo", bundlePath: "/a/b.xctest"))

        let app = JarvisStorage.resolve(environment: [:], processName: "HomeJarvis", bundlePath: "/Applications/HomeJarvis.app")
        #expect(app.path.hasSuffix("Application Support/HomeJarvis"))
    }
}
