import Foundation

public enum CLILoginError: LocalizedError {
    case cliNotFound(String)
    case loginCancelled
    case processFailed(String)
    case credentialNotGenerated(SwitchTargetTool)

    public var errorDescription: String? {
        switch self {
        case let .cliNotFound(detail):
            return detail
        case .loginCancelled:
            return "已取消登录"
        case let .processFailed(message):
            return "登录失败：\(message)"
        case let .credentialNotGenerated(tool):
            return "未检测到 \(tool.title) 凭证文件"
        }
    }
}

public struct ResolvedCommand: Sendable {
    public var executableURL: URL
    public var arguments: [String]
    public var environment: [String: String]
    public var description: String
}

public final class CLILoginRunner: @unchecked Sendable {
    private let storage: SecureStorage
    private let fileManager: FileManager
    private let lock = NSLock()
    private var activeProcess: Process?
    private var loginInProgress = false

    public init(storage: SecureStorage, fileManager: FileManager = .default) {
        self.storage = storage
        self.fileManager = fileManager
    }

    public func cancelActiveLogin() {
        lock.withLock {
            if let process = activeProcess, process.isRunning {
                process.terminate()
            }
        }
    }

    public func runCFLogin(
        activateImmediately: Bool,
        onAuthURLDetected: (@Sendable (URL) -> Void)? = nil
    ) async throws -> String {
        try await runLogin(
            for: .cf, command: resolveCFLoginCommand(),
            activateImmediately: activateImmediately, onAuthURLDetected: onAuthURLDetected
        )
    }

    public func runCloudflaredLogin(
        activateImmediately: Bool,
        onAuthURLDetected: (@Sendable (URL) -> Void)? = nil
    ) async throws -> String {
        try await runLogin(
            for: .cloudflared, command: resolveCloudflaredLoginCommand(),
            activateImmediately: activateImmediately, onAuthURLDetected: onAuthURLDetected
        )
    }

    func runLogin(
        for tool: SwitchTargetTool,
        command: ResolvedCommand,
        activateImmediately: Bool,
        onAuthURLDetected: (@Sendable (URL) -> Void)? = nil
    ) async throws -> String {
        try lock.withLock {
            guard !loginInProgress else { throw CLILoginError.processFailed("已有登录任务") }
            loginInProgress = true
        }
        defer { lock.withLock { loginInProgress = false } }
        try Task.checkCancellation()

        // Move the original file or link intact so the CLI cannot write through it.
        let liveURL = storage.paths.liveCredentialURL(for: tool)
        let holdURL = liveURL.deletingLastPathComponent().appendingPathComponent(".cf-switcher-\(UUID())")
        let linked = storage.symlinkTargetURL(at: liveURL) != nil
        var isDirectory: ObjCBool = false
        let hadOriginal = linked || fileManager.fileExists(atPath: liveURL.path, isDirectory: &isDirectory)
        guard !isDirectory.boolValue else { throw CocoaError(.fileReadUnknown) }
        if hadOriginal {
            if activateImmediately && !linked {
                let content = try storage.readString(at: liveURL)
                try storage.createBackup(content: content, label: "pre-login-\(liveURL.lastPathComponent)")
            }
            try storage.replaceItem(at: holdURL, with: liveURL)
        }

        let content: String
        let resultURL: URL
        do {
            try await withTaskCancellationHandler {
                try await executeInteractiveProcess(command: command, onAuthURLDetected: onAuthURLDetected)
            } onCancel: {
                self.cancelActiveLogin()
            }
            try Task.checkCancellation()
            resultURL = storage.paths.liveCredentialURL(for: tool)
            guard fileManager.fileExists(atPath: resultURL.path),
                  storage.symlinkTargetURL(at: resultURL) == nil else {
                throw CLILoginError.credentialNotGenerated(tool)
            }
            content = try storage.readString(at: resultURL)
            try CredentialParser.validate(content, for: tool, at: resultURL)
        } catch {
            if hadOriginal {
                try storage.replaceItem(at: liveURL, with: holdURL)
            } else {
                try storage.unlinkIfPresent(liveURL)
            }
            throw error
        }

        if hadOriginal {
            if !activateImmediately || liveURL != resultURL {
                try storage.replaceItem(at: liveURL, with: holdURL)
            } else {
                try storage.unlinkIfPresent(holdURL)
            }
        }
        if !activateImmediately && (!hadOriginal || liveURL != resultURL) {
            try storage.unlinkIfPresent(resultURL)
        }
        return content
    }

    public func resolveCFLoginCommand() throws -> ResolvedCommand {
        var environment = buildEnrichedEnvironment()
        environment.removeValue(forKey: "CLOUDFLARE_API_TOKEN")
        return try resolveCommand(
            names: ["cf", "cloudflare"],
            arguments: ["auth", "login", "--force", "--no-device"],
            environment: environment,
            missing: "未找到 cf 命令，请执行 npm install -g cf"
        )
    }

    public func resolveCloudflaredLoginCommand() throws -> ResolvedCommand {
        try resolveCommand(
            names: ["cloudflared"],
            arguments: ["tunnel", "login"],
            environment: buildEnrichedEnvironment(),
            missing: "未找到 cloudflared 命令，请执行 brew install cloudflared"
        )
    }

    private func resolveCommand(
        names: [String],
        arguments: [String],
        environment: [String: String],
        missing: String
    ) throws -> ResolvedCommand {
        let directories = (environment["PATH"] ?? "").split(separator: ":")
        for name in names {
            for directory in directories where directory.hasPrefix("/") {
                let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(name)
                if fileManager.isExecutableFile(atPath: candidate.path) {
                    return ResolvedCommand(
                        executableURL: candidate,
                        arguments: arguments,
                        environment: environment,
                        description: ([candidate.path] + arguments).joined(separator: " ")
                    )
                }
            }
        }
        throw CLILoginError.cliNotFound(missing)
    }

    private func buildEnrichedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = storage.paths.homeDirectory.path
        var extraBins: [String] = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(home)/.volta/bin",
            "\(home)/.bun/bin",
            "\(home)/.local/bin",
            "\(home)/.local/share/pnpm",
            "\(home)/Library/pnpm",
            "\(home)/.local/share/mise/shims",
            "\(home)/.asdf/shims",
            "\(home)/.npm-global/bin"
        ]

        let nvmVersions = URL(fileURLWithPath: "\(home)/.nvm/versions/node")
        if let nodes = try? fileManager.contentsOfDirectory(at: nvmVersions, includingPropertiesForKeys: nil) {
            for nodeDir in nodes.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                extraBins.append(nodeDir.appendingPathComponent("bin").path)
            }
        }

        let fnmVersions = URL(fileURLWithPath: "\(home)/.local/share/fnm/node-versions")
        if let nodes = try? fileManager.contentsOfDirectory(at: fnmVersions, includingPropertiesForKeys: nil) {
            for nodeDir in nodes.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                extraBins.append(nodeDir.appendingPathComponent("installation/bin").path)
            }
        }

        let existing = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .components(separatedBy: ":")
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var combined: [String] = []
        for path in extraBins + existing where path.hasPrefix("/") && seen.insert(path).inserted {
            combined.append(path)
        }
        env["PATH"] = combined.joined(separator: ":")
        return env
    }

    private func executeInteractiveProcess(
        command: ResolvedCommand,
        onAuthURLDetected: (@Sendable (URL) -> Void)?
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = command.executableURL
            process.arguments = command.arguments
            process.environment = command.environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output

            final class OutputState: @unchecked Sendable {
                let lock = NSLock()
                var buffer = ""
                var reportedURL = false
            }
            let state = OutputState()
            output.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty, let onAuthURLDetected else { return }
                let detected = state.lock.withLock { () -> URL? in
                    guard !state.reportedURL else { return nil }
                    state.buffer += String(decoding: chunk, as: UTF8.self)
                    state.buffer = String(state.buffer.suffix(16384))
                    guard let url = Self.extractAuthURL(from: state.buffer) else { return nil }
                    state.reportedURL = true
                    state.buffer = ""
                    return url
                }
                if let detected { onAuthURLDetected(detected) }
            }
            process.terminationHandler = { proc in
                output.fileHandleForReading.readabilityHandler = nil
                self.lock.withLock { self.activeProcess = nil }
                if proc.terminationReason == .uncaughtSignal {
                    continuation.resume(throwing: CLILoginError.loginCancelled)
                } else if proc.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    let error = CLILoginError.processFailed("退出码 \(proc.terminationStatus)")
                    continuation.resume(throwing: error)
                }
            }
            do {
                try lock.withLock {
                    try Task.checkCancellation()
                    try process.run()
                    activeProcess = process
                }
            } catch {
                output.fileHandleForReading.readabilityHandler = nil
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }

    private static func extractAuthURL(from text: String) -> URL? {
        let pattern = #"https://dash\.cloudflare\.com/[^\s"'<>]+"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return URL(string: String(text[range]))
    }
}
