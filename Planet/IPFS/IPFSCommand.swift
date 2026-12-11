import Foundation

struct IPFSCommandResult: Sendable {
    let ret: Int
    let out: Data
    let err: Data
    let timedOut: Bool
}

private final class LockedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        let copy = data
        lock.unlock()
        return copy
    }
}

private final class PipeEOFTracker: @unchecked Sendable {
    private let condition = NSCondition()
    private var remainingPipes = 2

    func markEOF() {
        condition.lock()
        if remainingPipes > 0 {
            remainingPipes -= 1
            if remainingPipes == 0 {
                condition.broadcast()
            }
        }
        condition.unlock()
    }

    func waitForAll(timeout: TimeInterval) {
        let clamped = timeout.isFinite ? min(max(timeout, 0), 5.0) : 0.1
        let deadline = Date(timeIntervalSinceNow: clamped)
        condition.lock()
        while remainingPipes > 0 {
            if !condition.wait(until: deadline) {
                break
            }
        }
        condition.unlock()
    }
}

private final class AsyncProcessRunner: @unchecked Sendable {
    private let process: Process
    private let outputPipe: Pipe
    private let errorPipe: Pipe
    private let outputBuffer: LockedDataBuffer
    private let errorBuffer: LockedDataBuffer
    private let eofTracker: PipeEOFTracker
    private let lock = NSLock()

    private var continuation: CheckedContinuation<IPFSCommandResult, Never>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var pendingResult: IPFSCommandResult?
    private var didTimeOut = false
    private var didFinish = false

    init(
        process: Process,
        outputPipe: Pipe,
        errorPipe: Pipe,
        outputBuffer: LockedDataBuffer,
        errorBuffer: LockedDataBuffer,
        eofTracker: PipeEOFTracker
    ) {
        self.process = process
        self.outputPipe = outputPipe
        self.errorPipe = errorPipe
        self.outputBuffer = outputBuffer
        self.errorBuffer = errorBuffer
        self.eofTracker = eofTracker
    }

    private static func clampedTimeout(
        _ timeout: TimeInterval,
        minimum: TimeInterval,
        fallback: TimeInterval
    ) -> TimeInterval {
        guard timeout.isFinite else { return fallback }
        return min(max(timeout, minimum), 86_400)
    }

    func attach(continuation: CheckedContinuation<IPFSCommandResult, Never>, timeout: TimeInterval) {
        let clamped = Self.clampedTimeout(timeout, minimum: 0.1, fallback: 3.0)
        lock.lock()
        if let pendingResult {
            self.pendingResult = nil
            lock.unlock()
            continuation.resume(returning: pendingResult)
            return
        }
        self.continuation = continuation
        let workItem: DispatchWorkItem?
        if didFinish {
            workItem = nil
        } else {
            let item = DispatchWorkItem { [weak self] in
                self?.terminateForTimeout()
            }
            self.timeoutWorkItem = item
            workItem = item
        }
        lock.unlock()

        if let workItem {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + clamped,
                execute: workItem
            )
        }
    }

    func handleProcessTermination(status: Int) {
        finish(status: status)
    }

    func terminateForTimeout() {
        lock.lock()
        if didFinish || didTimeOut {
            lock.unlock()
            return
        }
        didTimeOut = true
        let workItem = timeoutWorkItem
        timeoutWorkItem = nil
        lock.unlock()

        workItem?.cancel()

        if process.isRunning {
            process.terminate()
            if !waitForExit(timeout: 0.5) && process.isRunning {
                let pid = process.processIdentifier
                if pid > 0 && process.isRunning {
                    _ = Darwin.kill(pid, SIGKILL)
                    _ = waitForExit(timeout: 0.5)
                }
            }
        }

        finish(status: -1)
    }

    private func waitForExit(timeout: TimeInterval) -> Bool {
        let clamped = Self.clampedTimeout(timeout, minimum: 0.0, fallback: 0.5)
        let timeoutNanoseconds = UInt64(clamped * 1_000_000_000)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanoseconds
        while process.isRunning && DispatchTime.now().uptimeNanoseconds < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        return !process.isRunning
    }

    private func finish(status: Int) {
        lock.lock()
        if didFinish {
            lock.unlock()
            return
        }
        didFinish = true
        let timedOut = didTimeOut
        let workItem = timeoutWorkItem
        timeoutWorkItem = nil
        lock.unlock()

        workItem?.cancel()
        if !timedOut {
            eofTracker.waitForAll(timeout: 0.1)
        }
        outputPipe.fileHandleForReading.readabilityHandler = nil
        errorPipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil

        let result = IPFSCommandResult(
            ret: status,
            out: outputBuffer.snapshot(),
            err: errorBuffer.snapshot(),
            timedOut: timedOut
        )

        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let lateWorkItem = self.timeoutWorkItem
        self.timeoutWorkItem = nil
        if continuation == nil {
            self.pendingResult = result
        }
        lock.unlock()

        lateWorkItem?.cancel()
        continuation?.resume(returning: result)
    }
}

struct IPFSCommand {
    // executables are under <project_root>/Planet/IPFS/go-ipfs-executables
    // version: 0.16.0, last updated 2022-10-04
    // version: 0.28.0, last updated 2024-05-20
    // version: 0.15.0, last updated 2024-06-15
    // NOTE: executables must have executable permission in source code
    // NOTE: skip migration process from IPFS 0.15.0 to 0.28.0.
    static let IPFSExecutablePath: URL = {
        switch ProcessInfo.processInfo.machineHardwareName {
        case "arm64":
            return Bundle.main.url(forResource: "ipfs-arm64-0.15", withExtension: "bin")!
        case "x86_64":
            return Bundle.main.url(forResource: "ipfs-amd64-0.15", withExtension: "bin")!
        default:
            fatalError("Planet is not supported on your operating system.")
        }
    }()

    static let IPFSRepositoryPath: URL = {
        // ~/Library/Containers/xyz.planetable.Planet/Data/Library/Application\ Support/ipfs/
        let url = URLUtils.applicationSupportPath.appendingPathComponent("ipfs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let IPFSRepoVersion: Int = {
        return 15
    }()

    let arguments: [String]

    private var commandDescription: String {
        "ipfs " + arguments.joined(separator: " ")
    }

    @discardableResult func run() throws -> (ret: Int, out: Data, err: Data) {
        let process = Process()
        process.executableURL = IPFSCommand.IPFSExecutablePath
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        env["IPFS_PATH"] = IPFSCommand.IPFSRepositoryPath.path
        process.environment = env

        let outputPipe = Pipe()
        var outputData = Data()
        outputPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            guard data.count > 0 else {
                handler.closeFile()
                return
            }
            outputData.append(data)
        }
        process.standardOutput = outputPipe

        let errorPipe = Pipe()
        var errorData = Data()
        errorPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            guard data.count > 0 else {
                handler.closeFile()
                return
            }
            errorData.append(data)
        }
        process.standardError = errorPipe

        IPFSLogger.log("[COMMAND] \(commandDescription)")
        try process.run()

        process.terminationHandler = { process in
            // Clean up code here
        }
        process.waitUntilExit()

        outputPipe.fileHandleForReading.readabilityHandler = nil
        errorPipe.fileHandleForReading.readabilityHandler = nil
        logCompletion(
            commandDescription: commandDescription,
            status: Int(process.terminationStatus),
            stdout: outputData,
            stderr: errorData
        )

        return (Int(process.terminationStatus), outputData, errorData)
    }

    @discardableResult
    func run(
        outHandler: ((_ data: Data) -> Void)? = nil,
        errHandler: ((_ data: Data) -> Void)? = nil,
        completionHandler: ((_ ret: Int) -> Void)? = nil
    ) throws -> Process {
        let process = Process()
        process.executableURL = IPFSCommand.IPFSExecutablePath
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        env["IPFS_PATH"] = IPFSCommand.IPFSRepositoryPath.path
        process.environment = env

        let outputPipe = Pipe()
        outputPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            guard data.count > 0 else {
                try? handler.close()
                return
            }
            outHandler?(data)
        }
        process.standardOutput = outputPipe

        let errorPipe = Pipe()
        errorPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            guard data.count > 0 else {
                try? handler.close()
                return
            }
            errHandler?(data)
        }
        process.standardError = errorPipe

        IPFSLogger.log("[COMMAND] \(commandDescription)")
        try process.run()

        process.terminationHandler = { process in
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            IPFSLogger.log("[COMMAND] Finished (\(process.terminationStatus)): \(commandDescription)")
            completionHandler?(Int(process.terminationStatus))
        }

        return process
    }

    @discardableResult
    func run(timeout: TimeInterval) async throws -> IPFSCommandResult {
        let process = Process()
        process.executableURL = IPFSCommand.IPFSExecutablePath
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        env["IPFS_PATH"] = IPFSCommand.IPFSRepositoryPath.path
        process.environment = env

        let outputPipe = Pipe()
        let outputBuffer = LockedDataBuffer()
        let eofTracker = PipeEOFTracker()
        outputPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            guard !data.isEmpty else {
                handler.readabilityHandler = nil
                eofTracker.markEOF()
                return
            }
            outputBuffer.append(data)
        }
        process.standardOutput = outputPipe

        let errorPipe = Pipe()
        let errorBuffer = LockedDataBuffer()
        errorPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            guard !data.isEmpty else {
                handler.readabilityHandler = nil
                eofTracker.markEOF()
                return
            }
            errorBuffer.append(data)
        }
        process.standardError = errorPipe

        let runner = AsyncProcessRunner(
            process: process,
            outputPipe: outputPipe,
            errorPipe: errorPipe,
            outputBuffer: outputBuffer,
            errorBuffer: errorBuffer,
            eofTracker: eofTracker
        )
        process.terminationHandler = { terminatedProcess in
            runner.handleProcessTermination(status: Int(terminatedProcess.terminationStatus))
        }

        IPFSLogger.log("[COMMAND] \(commandDescription)")
        do {
            try process.run()
        } catch {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            throw error
        }

        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                runner.attach(continuation: continuation, timeout: timeout)
            }
        } onCancel: {
            DispatchQueue.global(qos: .userInitiated).async {
                runner.terminateForTimeout()
            }
        }

        if result.timedOut {
            logTimeout(
                commandDescription: commandDescription,
                timeout: timeout,
                stdout: result.out,
                stderr: result.err
            )
        } else {
            logCompletion(
                commandDescription: commandDescription,
                status: result.ret,
                stdout: result.out,
                stderr: result.err
            )
        }

        return result
    }

    private func logTimeout(
        commandDescription: String,
        timeout: TimeInterval,
        stdout: Data,
        stderr: Data
    ) {
        let stdoutText = stdout.logFormat().trim()
        let stderrText = stderr.logFormat().trim()

        IPFSLogger.log("[ERROR] Command timed out after \(timeout)s: \(commandDescription)")
        if !stdoutText.isEmpty {
            IPFSLogger.log("[ERROR] [stdout] \(stdoutText)")
        }
        if !stderrText.isEmpty {
            IPFSLogger.log("[ERROR] [stderr] \(stderrText)")
        }
    }

    private func logCompletion(commandDescription: String, status: Int, stdout: Data, stderr: Data) {
        let stdoutText = stdout.logFormat().trim()
        let stderrText = stderr.logFormat().trim()

        if status == 0 {
            IPFSLogger.log("[COMMAND] Finished (\(status)): \(commandDescription)")
            if !stdoutText.isEmpty {
                IPFSLogger.log("[stdout] \(stdoutText)")
            }
            if !stderrText.isEmpty {
                IPFSLogger.log("[stderr] \(stderrText)")
            }
            return
        }

        IPFSLogger.log("[ERROR] Command failed (\(status)): \(commandDescription)")
        if !stdoutText.isEmpty {
            IPFSLogger.log("[ERROR] [stdout] \(stdoutText)")
        }
        if !stderrText.isEmpty {
            IPFSLogger.log("[ERROR] [stderr] \(stderrText)")
        }
    }

    static func IPFSInit() -> IPFSCommand {
        IPFSCommand(arguments: ["init"])
    }

    static func IPFSVersion() -> IPFSCommand {
        IPFSCommand(arguments: ["version"])
    }

    static func updateAPIPort(port: UInt16) -> IPFSCommand {
        IPFSCommand(arguments: ["config", "Addresses.API", "/ip4/127.0.0.1/tcp/\(port)"])
    }

    static func updateGatewayPort(port: UInt16) -> IPFSCommand {
        IPFSCommand(arguments: ["config", "Addresses.Gateway", "/ip4/127.0.0.1/tcp/\(port)"])
    }

    static func updateSwarmPort(port: UInt16) -> IPFSCommand {
        IPFSCommand(arguments: [
            "config",
            "Addresses.Swarm",
            "[\"/ip4/0.0.0.0/tcp/\(port)\", \"/ip6/::/tcp/\(port)\", \"/ip4/0.0.0.0/udp/\(port)/quic\", \"/ip6/::/udp/\(port)/quic\"]",
            "--json",
        ])
    }

    static func setPeers(peersJSON: String) -> IPFSCommand {
        IPFSCommand(arguments: [
            "config",
            "Peering.Peers",
            peersJSON,
            "--json",
        ])
    }

    static func setResolvers(resolversJSON: String) -> IPFSCommand {
        IPFSCommand(arguments: [
            "config",
            "DNS.Resolvers",
            resolversJSON,
            "--json",
        ])
    }

    static func setSwarmConnMgr(_ jsonString: String) -> IPFSCommand {
        IPFSCommand(arguments: [
            "config",
            "Swarm.ConnMgr",
            jsonString,
            "--json",
        ])
    }

    static func setAccessControlAllowOrigin(_ jsonString: String) -> IPFSCommand {
        IPFSCommand(arguments: [
            "config",
            "API.HTTPHeaders.Access-Control-Allow-Origin",
            jsonString,
            "--json",
        ])
    }

    static func setAccessControlAllowMethods(_ jsonString: String) -> IPFSCommand {
        IPFSCommand(arguments: [
            "config",
            "API.HTTPHeaders.Access-Control-Allow-Methods",
            jsonString,
            "--json",
        ])
    }

    /// Set IPNS options for Kubo 0.28.0 or later
    static func setIPNSMaxCacheTTL() -> IPFSCommand {
        IPFSCommand(arguments: [
            "config",
            "Ipns.MaxCacheTTL",
            "\"30s\"",
            "--json",
        ])
    }

    static func setIPNSUsePubsub() -> IPFSCommand {
        IPFSCommand(arguments: [
            "config",
            "Ipns.UsePubsub",
            "true",
            "--json",
        ])
    }

    static func setGatewayHeaders() -> IPFSCommand {
        IPFSCommand(arguments: [
            "config",
            "--json",
            "Gateway.HTTPHeaders.Cache-Control",
            "null",
        ])
    }

    static func launchDaemon() -> IPFSCommand {
        IPFSCommand(arguments: [
            "daemon", "--migrate", "--enable-namesys-pubsub", "--enable-pubsub-experiment",
        ])
    }

    static func shutdownDaemon() -> IPFSCommand {
        IPFSCommand(arguments: ["shutdown"])
    }

    static func addDirectory(directory: URL) -> IPFSCommand {
        IPFSCommand(arguments: ["add", "-r", "-H", directory.path, "--cid-version=1", "--quieter"])
    }

    static func getFileCID(file: URL) -> IPFSCommand {
        IPFSCommand(arguments: ["add", file.path, "--quieter", "--cid-version=1", "--only-hash"])
    }

    static func getFileCIDv0(file: URL) -> IPFSCommand {
        IPFSCommand(arguments: ["add", file.path, "--quieter", "--cid-version=0", "--pin"])
    }

    static func exportKey(name: String, target: URL, format: String = "") -> IPFSCommand {
        var arguments: [String] = ["key", "export", name, "-o", target.path]
        if format != "" {
            arguments.append("--format=\(format)")
        }
        return IPFSCommand(arguments: arguments)
    }

    static func importKey(name: String, target: URL, format: String = "") -> IPFSCommand {
        var arguments: [String] = ["key", "import", name, target.path]
        if format != "" {
            arguments.append("--format=\(format)")
        }
        return IPFSCommand(arguments: arguments)
    }

    // NOTE: IPFS CLI calls internal HTTP API to communicate
    //       The following commands can be executed by calling HTTP API for easier async await
    static func generateKey(name: String) -> IPFSCommand {
        IPFSCommand(arguments: ["key", "gen", name])
    }

    static func deleteKey(name: String) -> IPFSCommand {
        IPFSCommand(arguments: ["key", "rm", name])
    }

    static func listKeys() -> IPFSCommand {
        IPFSCommand(arguments: ["key", "list"])
    }
}

/*
struct IPFSMigrationCommand {
    static let repoVersion = 12

    static let RepoMigrationExecutableURL: URL = {
        switch ProcessInfo.processInfo.machineHardwareName {
        case "arm64":
            return Bundle.main.url(forResource: "fs-repo-migrations-arm64", withExtension: nil)!
        case "x86_64":
            return Bundle.main.url(forResource: "fs-repo-migrations-amd64", withExtension: nil)!
        default:
            fatalError("Planet is not supported on your operating system.")
        }
    }()

    static func migrate() throws -> (ret: Int, out: Data, err: Data) {
        let process = Process()
        process.executableURL = RepoMigrationExecutableURL
        process.arguments = [
            "-y",                       // do not request interactive confirm ("migrate? [y/N]")
            "-to", String(repoVersion), // do not migrate to latest (in case IPFS packed is not the latest)
            "-revert-ok"                // migrate to an earlier version if user downgrades our app
        ]

        var env = ProcessInfo.processInfo.environment
        env["IPFS_PATH"] = IPFSCommand.IPFSRepositoryPath.path
        process.environment = env

        let outputPipe = Pipe()
        var outputData = Data()
        outputPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            guard data.count > 0 else {
                try? handler.close()
                return
            }
            outputData.append(data)
        }
        process.standardOutput = outputPipe

        let errorPipe = Pipe()
        var errorData = Data()
        errorPipe.fileHandleForReading.readabilityHandler = { handler in
            let data = handler.availableData
            guard data.count > 0 else {
                try? handler.close()
                return
            }
            errorData.append(data)
        }
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        outputPipe.fileHandleForReading.readabilityHandler = nil
        errorPipe.fileHandleForReading.readabilityHandler = nil

        return (Int(process.terminationStatus), outputData, errorData)
    }
}
*/
