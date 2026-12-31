import AppKit
import JarvisCore
import Security

// Explicit setup modes only. Never pass credentials through argv, stdout or defaults.
@MainActor
enum CloudSetup {
    enum Failure: String, Error { case file, format, write, verify, cleanup, missing }
    private static let providers: [(String,CloudModel)] = [("GEMINI_API_KEY",.helium), ("OPENAI_API_KEY",.astra)]

    static func keychain(_ model: CloudModel) -> Data? {
        var query = BrainSettings.query(model)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func readFields(_ input: String) throws -> [String:String] {
        var fields = [String:String]()
        for raw in input.split(whereSeparator: { $0.isNewline }) {
            let line = raw.trimmingCharacters(in:.whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let separator = line.firstIndex(of:"=") else { throw Failure.format }
            let name = String(line[..<separator]).trimmingCharacters(in:.whitespaces)
            var value = String(line[line.index(after:separator)...]).trimmingCharacters(in:.whitespaces)
            if let quote = value.first, ["'", "\""].contains(quote), value.count >= 2, value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            guard providers.contains(where: { $0.0 == name }), fields[name] == nil,
                  (16...2048).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) })
            else { throw Failure.format }
            fields[name] = value
        }
        guard fields.count == providers.count else { throw Failure.format }
        return fields
    }

    private static func importOnce() throws {
        let path = NSHomeDirectory() + "/.config/home-jarvis/import-keys.env"
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.file }
        let source = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? source.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600, info.st_size <= 8192,
              let bytes = try source.read(upToCount:8193), bytes.count == info.st_size,
              let input = String(data:bytes, encoding:.utf8) else { throw Failure.file }
        let fields = try readFields(input)
        for (name, model) in providers {
            guard let value = fields[name] else { throw Failure.format }
            do { try BrainSettings.save(value, for:model) } catch { throw Failure.write }
        }
        for (name, model) in providers {
            guard let value = fields[name], keychain(model) == Data(value.utf8) else { throw Failure.verify }
        }
        var current = stat()
        guard lstat(path,&current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
              unlink(path) == 0 else { throw Failure.cleanup }
    }

    private static func report(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func metrics(frames:Int,changes:Int) {
        report("local-frames=\(frames) changes=\(changes) " + UsageMeter.shared.last)
        for model in CloudModel.allCases {
            report("usage " + model.label + " " + UsageMeter.shared.usage(model).summary)
        }
    }
    static func deviceStatus(_ controller: Controller) {
        report("app=\(Bundle.main.bundlePath) pid=\(getpid()) icon=\(NSApp.applicationIconImage != nil)")
        report("desktop=\(controller.desktopEnabled) vision=\(controller.cloudVision) automatic=\(controller.automatic) movie=\(controller.movieFullScreen)")
        report("screen=\(CGPreflightScreenCaptureAccess()) accessibility=\(AXIsProcessTrusted())")
        report("intent=\(controller.brain?.model.rawValue ?? "local") visual=\(controller.brain?.visualModel.rawValue ?? "local") realtime=\(controller.realtimeEnabled ? controller.realtimeModel.rawValue : "off")")
        Task {
            for _ in 0..<50 where controller.pairing == nil {
                try? await Task.sleep(for:.milliseconds(100))
            }
            report("listening=\(controller.pairing != nil) console=\(NSApp.windows.contains { $0.title == "家庭助手" && $0.isVisible }) qr=\(controller.showCode && controller.qr != nil) address=\(controller.pairing?.host ?? "none")")
        }
    }

    static var isDiagnostic: Bool {
        CommandLine.arguments.contains { ["--live-pair-check","--live-visual-check","--import-home-keys",
                                           "--compare-services","--verify-keychain","--connect-home"].contains($0) }
    }

    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        if args.contains("--connect-home") {
            Task {
                defer { NSApp.terminate(nil) }
                do {
                    guard isatty(STDIN_FILENO) == 0 else { throw Failure.format }
                    var data = Data()
                    while let part = try FileHandle.standardInput.read(upToCount:8192), !part.isEmpty {
                        guard data.count + part.count <= 16384 else { throw Failure.format }
                        data.append(part)
                    }
                    let input = try JSONDecoder().decode(HomeSettings.InitialConnection.self,from:data)
                    let count = try await HomeSettings.connect(input)
                    report("home verified=\(count)")
                } catch { report("home setup failed") }
            }
            return true
        }
        if args.contains("--live-pair-check") || args.contains("--live-visual-check") {
            Task {
                if args.contains("--live-pair-check") { await LiveCheck.pair(report) }
                else { await LiveCheck.visual(report) }
                NSApp.terminate(nil)
            }
            return true
        }
        if args.contains("--import-home-keys") {
            do {
                try importOnce()
                report("verified=2 removed=true")
            } catch { report("import-failed=" + ((error as? Failure)?.rawValue ?? "read")) }
            NSApp.terminate(nil)
            return true
        }
        if args.contains("--compare-services") || args.contains("--verify-keychain") {
            Task {
                for (_,model) in providers {
                    guard let data = keychain(model), let key = String(data:data,encoding:.utf8), !key.isEmpty else {
                        report(model.service + " unavailable")
                        continue
                    }
                    report(model.service + " verified")
                    if args.contains("--compare-services") {
                        await evaluate(CloudBrain(model:model,key:key))
                        report("usage " + model.label + " " + UsageMeter.shared.usage(model).summary)
                    }
                }
                report("finished")
                NSApp.terminate(nil)
            }
            return true
        }
        return false
    }

    private static func errorCategory(_ error: Error) -> String {
        guard case Problem.message(let message) = error else { return "unexpected" }
        if let range = message.range(of: #"HTTP [0-9]{3}"#,options:.regularExpression) {
            return String(message[range])
        }
        if message.contains("连接失败") { return "connection" }
        if message.contains("未返回") { return "invalid-response" }
        return "validation"
    }

    private static func evaluate(_ brain: CloudBrain) async {
        let samples: [(String,[ToolCall])] = [
            ("声音小一点，往回倒二十秒", [.init(.adjustSystemVolume,value:-10),.init(.seek,value:-20)]),
            ("先别暂停", []),
            ("请帮我切到下一首", [.init(.nextTrack)])
        ]
        for (index, sample) in samples.enumerated() {
            let start = ContinuousClock.now
            let prefix = brain.model.rawValue + " sample=\(index+1)"
            do {
                let plan = try await brain.plan(sample.0,context:[],state:"全局媒体键，播放状态未知",mediaOnly:false)
                    .checked(mediaOnly:false,desktop:false)
                let elapsed = start.duration(to:.now).components
                let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                let match = plan.steps == sample.1
                let tools = plan.steps.map { $0.action.rawValue + "(\($0.value))" }.joined(separator:",")
                report(prefix + " ms=\(ms) match=\(match) actions=[\(tools)]")
            } catch {
                report(prefix + " failed=" + errorCategory(error))
                break
            }
        }
        do {
            let result = try await BrainSettings.checkVision(brain)
            report(brain.visualModel.rawValue + " " + result)
        } catch { report(brain.visualModel.rawValue + " visual-failed=" + errorCategory(error)) }
    }
}
