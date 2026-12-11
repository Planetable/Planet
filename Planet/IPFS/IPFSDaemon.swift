import Foundation
import SwiftyJSON
import UserNotifications
import os

struct IPFSDaemonHealthStatus: Sendable {
    let processRunning: Bool
    let gatewayReachable: Bool

    var isOnline: Bool {
        processRunning && gatewayReachable
    }
}

private final class TrackedDaemonProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?

    func set(_ process: Process?) {
        lock.lock()
        self.process = process
        lock.unlock()
    }

    func get() -> Process? {
        lock.lock()
        let current = process
        lock.unlock()
        return current
    }

    func clearIfMatching(_ target: Process) {
        lock.lock()
        if process === target {
            process = nil
        }
        lock.unlock()
    }

    func clearIfNotRunning() {
        lock.lock()
        if let current = process, !current.isRunning {
            process = nil
        }
        lock.unlock()
    }
}

actor IPFSDaemon {
    static let shared = IPFSDaemon()

    private static let shutdownCommandTimeout: TimeInterval = 3.0
    private static let daemonGracefulExitTimeout: TimeInterval = 2.0
    private static let daemonTerminateGraceTimeout: TimeInterval = 1.0
    private static let daemonKillWaitTimeout: TimeInterval = 0.5

    private var settingUp: Bool = false
    private var launching: Bool = false
    private var isTerminating: Bool = false
    private var launchGeneration: UInt64 = 0
    private var shutdownTask: Task<Void, Never>?
    private var daemonProcess: Process?
    private let trackedDaemonProcess = TrackedDaemonProcessBox()
    private var swarmPort: UInt16!
    private var apiPort: UInt16!
    private var gatewayPort: UInt16!

    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "IPFSDaemon")

    init() {
        Self.logger.info("IPFS Daemon Init")
    }

    func setupIPFS(andLaunch launch: Bool = false) async {
        guard !settingUp else { return }
        settingUp = true
        defer {
            settingUp = false
        }

        Self.logger.info("Setting up IPFS")

        let repoContents: [URL]
        do {
            repoContents = try FileManager.default.contentsOfDirectory(
                at: IPFSCommand.IPFSRepositoryPath,
                includingPropertiesForKeys: nil
            )
        } catch {
            Self.logger.error("Failed to read IPFS repo directory: \(error)")
            await MainActor.run {
                IPFSState.shared.reasonIPFSNotRunning = L10n("Failed to access IPFS repository at %@.\n\nError: %@", IPFSCommand.IPFSRepositoryPath.path, error.localizedDescription)
            }
            return
        }
        if repoContents.isEmpty {
            Self.logger.info("Initializing IPFS config")
            if let result = try? IPFSCommand.IPFSInit().run(),
                result.ret == 0
            {
                Self.logger.info("IPFS Initialized")
            }
            else {
                Self.logger.info("Error Initializing IPFS")
                return
            }
        }

        Self.logger.info(
            "Verifying IPFS repo version\nAt path: \(IPFSCommand.IPFSRepositoryPath)\nVia exe: \(IPFSCommand.IPFSExecutablePath)"
        )

        /*  Skip IPFS migration process
        do {
            // Read current repo version on disk
            let repoVersion = try await IPFSMigrationCommand.currentRepoVersion()
            Self.logger.info("Current IPFS repo version on disk: \(repoVersion)")
            let expectedVersion = IPFSCommand.IPFSRepoVersion
            Self.logger.info("Expected IPFS repo version: \(expectedVersion)")
            let migrationRepoNames = IPFSMigrationCommand.migrationRepoNames(
                forRepoVersion: repoVersion
            )
            if repoVersion < expectedVersion && migrationRepoNames.count > 0 {
                Self.logger.info(
                    "Current IPFS repo version \(repoVersion) is lower than app runtime repo version \(expectedVersion), prepare migration..."
                )
                for name in migrationRepoNames {
                    Self.logger.info("Migrating \(name)")
                    let command = IPFSMigrationCommand(repoName: name)
                    let data = try await command.run()
                    Self.logger.info("Response from IPFS repo version migration \(name): \(data.logFormat())")
                }
            }
            else if repoVersion > expectedVersion {
                Self.logger.info(
                    "⚠️ Current IPFS repo version \(repoVersion) on disk is higher than app runtime repo version \(expectedVersion), IPFS will not start and will tell the user to update the app."
                )
                await MainActor.run {
                    IPFSState.shared.reasonIPFSNotRunning = "IPFS repo version \(repoVersion) on disk is higher than app runtime repo version \(expectedVersion), please update the app."
                }
                return
            }
            else {
                Self.logger.info("✅ IPFS repo version verified: \(repoVersion), no need to migrate.")
            }
        }
        catch {
            Self.logger.info("Error Verifying Repo Version: \(error)")
            await MainActor.run {
                IPFSState.shared.reasonIPFSNotRunning = "An error occurred while verifying IPFS repo version. Please try again or update the app.\n\nError: \(error)"
            }
            return
        }
         */

        Self.logger.info("Updating swarm port")
        if let port = IPFSDaemon.scoutPort(4001...4011),
            let result = try? IPFSCommand.updateSwarmPort(port: port).run(),
            result.ret == 0
        {
            swarmPort = port
            await MainActor.run {
                IPFSState.shared.updateSwarmPort(port)
            }
            Self.logger.info("Updated swarm port: \(port)")
        }
        else {
            Self.logger.info("Unable to find open swarm port for IPFS")
            return
        }

        Self.logger.info("Updating API port")
        if let port = IPFSDaemon.scoutPort(5981...5991),
            let result = try? IPFSCommand.updateAPIPort(port: port).run(),
            result.ret == 0
        {
            apiPort = port
            await MainActor.run {
                IPFSState.shared.updateAPIPort(port)
            }
            Self.logger.info("Updated API port: \(port)")
        }
        else {
            Self.logger.info("Unable to find open API port for IPFS")
            return
        }

        Self.logger.info("Updating gateway port")
        if let port = IPFSDaemon.scoutPort(18181...18191),
            let result = try? IPFSCommand.updateGatewayPort(port: port).run(),
            result.ret == 0
        {
            gatewayPort = port
            await MainActor.run {
                IPFSState.shared.updateGatewayPort(port)
            }
            Self.logger.info("Updated gateway port: \(port)")
        }
        else {
            Self.logger.info("Unable to find open gateway port for IPFS")
            return
        }

        /*  Skip IPFS migration process
        // Set IPNS options
        Self.logger.info("Setting IPNS options")

        // Ipns.MaxCacheTTL (needed starting from 0.28.0)
        if let result = try? IPFSCommand.setIPNSMaxCacheTTL().run() {
            if result.ret == 0 {
                Self.logger.info("Set Ipns.MaxCacheTTL")
            }
            else {
                if let errorString = String(data: result.err, encoding: .utf8) {
                    Self.logger.info(
                        "Failed to set Ipns.MaxCacheTTL: \(errorString, privacy: .public)"
                    )
                }
                else {
                    Self.logger.info("Failed to set Ipns.MaxCacheTTL: (unknown error)")
                }
            }
        }
        else {
            Self.logger.info("Unable to set Ipns.MaxCacheTTL")
        }

        // Ipns.UsePubsub (needed starting from 0.28.0)
        if let result = try? IPFSCommand.setIPNSUsePubsub().run() {
            if result.ret == 0 {
                Self.logger.info("Set Ipns.UsePubsub")
            }
            else {
                if let errorString = String(data: result.err, encoding: .utf8) {
                    Self.logger.info(
                        "Failed to set Ipns.UsePubsub: \(errorString, privacy: .public)"
                    )
                }
                else {
                    Self.logger.info("Failed to set Ipns.UsePubsub: (unknown error)")
                }
            }
        }
        else {
            Self.logger.info("Unable to set Ipns.UsePubsub")
        }

        // Gateway.HTTPHeaders (needed starting from 0.28.0)
        if let result = try? IPFSCommand.setGatewayHeaders().run() {
            if result.ret == 0 {
                Self.logger.info("Set Gateway.HTTPHeaders")
            }
            else {
                if let errorString = String(data: result.err, encoding: .utf8) {
                    Self.logger.info(
                        "Failed to set Gateway.HTTPHeaders: \(errorString, privacy: .public)"
                    )
                }
                else {
                    Self.logger.info("Failed to set Gateway.HTTPHeaders: (unknown error)")
                }
            }
        }
        else {
            Self.logger.info("Unable to set Gateway.HTTPHeaders")
        }
         */

        // Peering is off for now (Technotes/Peering.md): the nodes the old list
        // named no longer answer. Builds before 2026-11 wrote that list into the
        // repo, so clear it instead of leaving Kubo to dial dead addresses.
        Self.logger.info("Clearing peers")
        if let result = try? IPFSCommand.setPeers(peersJSON: "[]").run(),
            result.ret == 0
        {
            Self.logger.info("Cleared peers")
        }
        else {
            Self.logger.info("Unable to clear peers for IPFS")
        }

        Self.logger.info("Set DNS resolvers")
        if let result = try? IPFSCommand.setResolvers(
            resolversJSON: String(data: IPFSDaemon.resolvers.rawData(), encoding: .utf8)!
        ).run(),
            result.ret == 0
        {
            Self.logger.info("Set DNS resolvers")
        }
        else {
            Self.logger.info("Unable to set DNS resolvers")
        }

        let swarmConnSetting: KuboSwarmConnections = .low
        let swarmConnMgr = JSON(
            [
                "GracePeriod": "20s",
                "HighWater": swarmConnSetting.range.upperBound,
                "LowWater": swarmConnSetting.range.lowerBound,
                "Type": "basic",
            ] as [String: Any]
        )
        Self.logger.info("Updating parameters for Swarm Connection Manager")
        if let result = try? IPFSCommand.setSwarmConnMgr(
            String(data: swarmConnMgr.rawData(), encoding: .utf8)!
        ).run(),
            result.ret == 0
        {
            Self.logger.info("Updated parameters for Swarm Connection Manager")
        }
        else {
            Self.logger.info("Unable to set parameters for Swarm Connection Manager")
            return
        }

        let accessControlAllowOrigin = JSON(
            ["https://webui.ipfs.io"]
        )
        Self.logger.info("Updating parameters for Access Control Allow Origin")
        if let result = try? IPFSCommand.setAccessControlAllowOrigin(
            String(data: accessControlAllowOrigin.rawData(), encoding: .utf8)!
        ).run(),
            result.ret == 0
        {
            Self.logger.info("Updated parameters for Access Control Allow Origin")
        }
        else {
            Self.logger.info("Unable to set parameters for Access Control Allow Origin")
            return
        }

        let accessControlAllowMethods = JSON(
            ["PUT", "POST"]
        )
        Self.logger.info("Updating parameters for Access Control Allow Methods")
        if let result = try? IPFSCommand.setAccessControlAllowMethods(
            String(data: accessControlAllowMethods.rawData(), encoding: .utf8)!
        ).run(),
            result.ret == 0
        {
            Self.logger.info("Updated parameters for Access Control Allow Methods")
        }
        else {
            Self.logger.info("Unable to set parameters for Access Control Allow Methods")
        }

        Self.logger.info("IPFS Setup Completed")

        if launch {
            try? await self.launch()
        }
    }

    func healthStatus(apiPort: UInt16, gatewayPort: UInt16) -> IPFSDaemonHealthStatus {
        if let daemonProcess, !daemonProcess.isRunning {
            clearDaemonProcess(daemonProcess)
        }

        let hasTrackedProcess = daemonProcess?.isRunning == true
        let hasDaemonControlPort = Self.hasDaemonControlPort(apiPort: apiPort)
        let gatewayReachable = Self.isLoopbackPortReachable(port: gatewayPort)

        return IPFSDaemonHealthStatus(
            processRunning: hasTrackedProcess || hasDaemonControlPort,
            gatewayReachable: gatewayReachable
        )
    }

    func launch() async throws {
        Self.logger.info("Launching daemon")
        if isTerminating {
            Self.logger.info("Application is terminating, skipping daemon launch")
            return
        }
        if let existingShutdown = shutdownTask {
            await existingShutdown.value
        }
        if isTerminating {
            Self.logger.info("Application is terminating, skipping daemon launch")
            return
        }
        if let daemonProcess, daemonProcess.isRunning {
            Self.logger.info("Daemon is already running")
            Task.detached(priority: .utility) {
                await IPFSState.shared.updateStatus()
            }
            return
        }
        if launching {
            Self.logger.info("Daemon launch is already in progress")
            return
        }
        if swarmPort == nil || apiPort == nil || gatewayPort == nil {
            Self.logger.info("IPFS is not ready, abort launching process, trying to setup again.")
            Task.detached(priority: .utility) {
                await self.setupIPFS(andLaunch: true)
            }
            throw PlanetError.IPFSError
        }
        launching = true
        defer {
            launching = false
        }
        launchGeneration &+= 1
        let generation = launchGeneration
        if Self.hasAPIFile() {
            _ = await runShutdownCommand(timeout: Self.shutdownCommandTimeout)
        }
        if isTerminating || launchGeneration != generation {
            Self.logger.info("Daemon launch superseded by shutdown or termination, aborting")
            return
        }
        do {
            Task { @MainActor in
                IPFSState.shared.updateOperatingStatus(true)
            }
            var didHandleReadySignal = false
            let launchedProcess = try IPFSCommand.launchDaemon().run(
                outHandler: { data in
                    let log = data.logFormat()
                    Self.logger.debug("[IPFS stdout]\n\(log, privacy: .public)")
                    IPFSLogger.log("[daemon stdout] \(log)")
                    if !didHandleReadySignal, log.contains("Daemon is ready") {
                        didHandleReadySignal = true
                        Self.logger.info("Daemon launched")
                        Task.detached(priority: .utility) {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            IPFSState.shared.updateAppSettings()
                            try? await IPFSState.shared.calculateRepoSize()
                            await IPFSState.shared.updateStatus()
                            await MainActor.run {
                                IPFSState.shared.updateOperatingStatus(false)
                            }
                        }
                    }
                },
                errHandler: { data in
                    let log = data.logFormat()
                    Self.logger.debug("[IPFS error]\n\(log, privacy: .public)")
                    IPFSLogger.log("[ERROR] [daemon stderr] \(log)")
                },
                completionHandler: { ret in
                    Task.detached(priority: .utility) {
                        await self.handleDaemonTermination(terminationStatus: ret)
                    }
                }
            )
            setDaemonProcess(launchedProcess)
        }
        catch {
            Self.logger.error(
                """
                Failed to launch daemon: error when running IPFS process, \
                cause: \(String(describing: error))
                """
            )
            Self.logger.info("Failed to launch daemon: \(String(describing: error))")
            Task { @MainActor in
                IPFSState.shared.updateOnlineStatus(false)
                IPFSState.shared.updateOperatingStatus(false)
            }
            throw PlanetError.IPFSError
        }
    }

    func shutdown(forAppTermination: Bool = false) async throws {
        launchGeneration &+= 1
        if forAppTermination {
            isTerminating = true
        }
        if let existingTask = shutdownTask {
            await existingTask.value
            return
        }
        let task = Task {
            await self.performShutdown()
        }
        shutdownTask = task
        await task.value
        if shutdownTask == task {
            shutdownTask = nil
        }
    }

    nonisolated func forceTerminateTrackedDaemonForAppQuit() {
        guard let process = trackedDaemonProcess.get(), process.isRunning else {
            return
        }
        let pid = process.processIdentifier
        guard pid > 0 else {
            trackedDaemonProcess.clearIfMatching(process)
            return
        }
        Self.logger.error("Force-killing IPFS daemon (pid \(pid)) after quit timeout")
        IPFSLogger.log("[ERROR] Force-killing IPFS daemon (pid \(pid)) after quit timeout")
        if process.isRunning {
            _ = Darwin.kill(pid, SIGKILL)
        }
        trackedDaemonProcess.clearIfMatching(process)
    }

    private func performShutdown() async {
        Self.logger.info("Shutting down daemon")
        IPFSLogger.log("[DAEMON] Shutting down daemon")
        await MainActor.run {
            IPFSState.shared.updateOperatingStatus(true)
        }

        if let daemonProcess, !daemonProcess.isRunning {
            clearDaemonProcess(daemonProcess)
        }

        let trackedProcess = self.daemonProcess
        let shouldAttemptShutdownCommand =
            trackedProcess?.isRunning == true || Self.hasAPIFile()

        var shutdownCommandSucceeded = false
        if shouldAttemptShutdownCommand {
            shutdownCommandSucceeded = await runShutdownCommand(
                timeout: Self.shutdownCommandTimeout
            )
        } else {
            Self.logger.info("No running IPFS daemon detected; skipping shutdown command")
            IPFSLogger.log("[DAEMON] No running IPFS daemon detected; skipping shutdown command")
        }

        if let process = trackedProcess {
            if shutdownCommandSucceeded && process.isRunning {
                let exitedGracefully = await Self.waitForProcessExit(
                    process,
                    timeout: Self.daemonGracefulExitTimeout
                )
                if exitedGracefully {
                    Self.logger.info("Daemon exited cleanly after shutdown command")
                    IPFSLogger.log("[DAEMON] Daemon exited cleanly after shutdown command")
                }
            }

            if process.isRunning {
                let pid = process.processIdentifier
                Self.logger.warning(
                    "IPFS daemon (pid \(pid)) is still running after shutdown command; sending SIGTERM"
                )
                IPFSLogger.log(
                    "[ERROR] IPFS daemon (pid \(pid)) still running after shutdown command; sending SIGTERM"
                )
                process.terminate()

                let exitedAfterTerm = await Self.waitForProcessExit(
                    process,
                    timeout: Self.daemonTerminateGraceTimeout
                )
                if !exitedAfterTerm && process.isRunning {
                    Self.logger.error(
                        "IPFS daemon (pid \(pid)) did not exit after SIGTERM; sending SIGKILL"
                    )
                    IPFSLogger.log(
                        "[ERROR] IPFS daemon (pid \(pid)) did not exit after SIGTERM; sending SIGKILL"
                    )
                    let killPid = process.processIdentifier
                    if killPid > 0 && process.isRunning {
                        _ = Darwin.kill(killPid, SIGKILL)
                        _ = await Self.waitForProcessExit(
                            process,
                            timeout: Self.daemonKillWaitTimeout
                        )
                    }
                }
            }

            if !process.isRunning {
                clearDaemonProcess(process)
            }
        }

        let stillRunning = self.daemonProcess?.isRunning == true
        if !stillRunning {
            await MainActor.run {
                IPFSState.shared.updateOnlineStatus(false)
                IPFSState.shared.updateOperatingStatus(false)
            }
            Self.logger.info("Daemon shut down")
            IPFSLogger.log("[DAEMON] Daemon shut down")
        } else {
            await MainActor.run {
                IPFSState.shared.updateOperatingStatus(false)
            }
            Self.logger.error("IPFS daemon process is still running after forced shutdown attempts")
            IPFSLogger.log(
                "[ERROR] IPFS daemon process is still running after forced shutdown attempts"
            )
        }
    }

    @discardableResult
    private func runShutdownCommand(timeout: TimeInterval) async -> Bool {
        do {
            let result = try await IPFSCommand.shutdownDaemon().run(timeout: timeout)
            if result.timedOut {
                Self.logger.error("Timed out waiting for ipfs shutdown after \(timeout)s")
                return false
            }
            if result.ret == 0 {
                return true
            }
            Self.logger.error(
                """
                Failed to shutdown daemon: process returned \(result.ret)
                [stdout]
                \(result.out.logFormat())
                [stderr]
                \(result.err.logFormat())
                """
            )
            return false
        }
        catch {
            Self.logger.error(
                """
                Failed to shutdown daemon: error when running IPFS process, \
                cause: \(String(describing: error))
                """
            )
            return false
        }
    }

    private func setDaemonProcess(_ process: Process) {
        daemonProcess = process
        trackedDaemonProcess.set(process)
    }

    private func clearDaemonProcess(_ process: Process) {
        if daemonProcess === process {
            daemonProcess = nil
        }
        trackedDaemonProcess.clearIfMatching(process)
    }

    private static func waitForProcessExit(_ process: Process, timeout: TimeInterval) async -> Bool {
        if !process.isRunning {
            return true
        }
        let clampedTimeout = timeout.isFinite ? min(max(timeout, 0), 86_400) : 1.0
        let timeoutNanoseconds = UInt64(clampedTimeout * 1_000_000_000)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanoseconds
        while process.isRunning && DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if Task.isCancelled {
                break
            }
        }
        return !process.isRunning
    }

    private func handleDaemonTermination(terminationStatus: Int) async {
        Self.logger.info("Daemon process terminated with status \(terminationStatus)")
        if let daemonProcess, daemonProcess.isRunning {
            return
        }
        daemonProcess = nil
        trackedDaemonProcess.clearIfNotRunning()

        if shutdownTask != nil {
            return
        }
        await MainActor.run {
            IPFSState.shared.updateOnlineStatus(false)
            IPFSState.shared.updateOperatingStatus(false)
        }
    }

    func generateKey(name: String) throws -> String {
        Self.logger.info("Generating IPFS keypair for \(name)")
        do {
            let (ret, out, err) = try IPFSCommand.generateKey(name: name).run()
            if ret == 0 {
                if let ipns = String(data: out, encoding: .utf8)?.trim() {
                    Self.logger.info("Generated IPFS keypair: id \(ipns)")
                    return ipns
                }
                Self.logger.error(
                    "Failed to parse generated IPFS keypair: \(String(describing: out))"
                )
            }
            else {
                Self.logger.error(
                    """
                    Failed to generate IPFS keypair: process returned \(ret)
                    [stdout]
                    \(out.logFormat())
                    [stderr]
                    \(err.logFormat())
                    """
                )
            }
        }
        catch {
            Self.logger.error(
                """
                Failed to generate IPFS keypair: error when running IPFS process, \
                cause: \(String(describing: error))
                """
            )
        }
        throw PlanetError.IPFSError
    }

    func removeKey(name: String) throws {
        Self.logger.info("Removing IPFS keypair for \(name)")
        do {
            let (ret, out, err) = try IPFSCommand.deleteKey(name: name).run()
            if ret == 0 {
                if let keyName = String(data: out, encoding: .utf8)?.trim() {
                    Self.logger.info("Removed IPFS keypair: id \(keyName)")
                }
                else {
                    Self.logger.error(
                        "Failed to parse removed IPFS keypair: \(String(describing: out))"
                    )
                }
            }
            else {
                Self.logger.error(
                    """
                    Failed to remove IPFS keypair: process returned \(ret)
                    [stdout]
                    \(out.logFormat())
                    [stderr]
                    \(err.logFormat())
                    """
                )
            }
        }
        catch {
            Self.logger.error(
                """
                Failed to remove IPFS keypair: error when running IPFS process, \
                cause: \(String(describing: error))
                """
            )
        }
    }

    func checkKeyExists(name: String) throws -> Bool {
        Self.logger.info("Check IPFS keypair exists: \(name)")
        let (ret, out, _) = try IPFSCommand.listKeys().run()
        if ret == 0 {
            if let output = String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespaces)
            {
                let keyList = output.components(separatedBy: .newlines)
                return keyList.contains(name)
            }
            else {
                Self.logger.error("Failed to parse list IPFS keypairs: \(String(describing: out))")
            }
        }
        return false
    }

    func listKeys() throws -> [String] {
        Self.logger.info("List IPFS keypairs")
        let (ret, out, _) = try IPFSCommand.listKeys().run()
        if ret == 0 {
            if let output = String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespaces)
            {
                return output.components(separatedBy: .newlines).filter({ $0 != "" && $0 != "self" }
                )
            }
            else {
                Self.logger.error("Failed to parse list IPFS keypairs: \(String(describing: out))")
            }
        }
        return []
    }

    func addDirectory(url: URL) throws -> String {
        Self.logger.info("Adding directory \(url.path) to IPFS")
        do {
            let (ret, out, err) = try IPFSCommand.addDirectory(directory: url).run()
            if ret == 0 {
                if let cid = String(data: out, encoding: .utf8)?.trim() {
                    Self.logger.info("Added directory \(url.path) to IPFS, CID \(cid)")
                    return cid
                }
                Self.logger.error("Failed to parse directory CID: \(String(describing: out))")
            }
            else {
                Self.logger.error(
                    """
                    Failed to add directory to IPFS: process returned \(ret)
                    [stdout]
                    \(out.logFormat())
                    [stderr]
                    \(err.logFormat())
                    """
                )
            }
        }
        catch {
            Self.logger.error(
                """
                Failed to add directory to IPFS: error when running IPFS process, \
                cause: \(String(describing: error))
                """
            )
        }
        throw PlanetError.IPFSError
    }

    nonisolated func getFileCID(url: URL) throws -> String {
        Self.logger.info("Checking file \(url.path) CID")
        do {
            let (ret, out, err) = try IPFSCommand.getFileCID(file: url).run()
            if ret == 0 {
                if let cid = String(data: out, encoding: .utf8)?.trim() {
                    Self.logger.info("File \(url.path) CID \(cid)")
                    return cid
                }
                Self.logger.error("Failed to check file CID: \(String(describing: out))")
            }
            else {
                Self.logger.error(
                    """
                    Failed to add check file CID: process returned \(ret)
                    [stdout]
                    \(out.logFormat())
                    [stderr]
                    \(err.logFormat())
                    """
                )
            }
        }
        catch {
            Self.logger.error(
                """
                Failed to check file CID: error when running IPFS process, \
                cause: \(String(describing: error))
                """
            )
        }
        throw PlanetError.IPFSError
    }

    nonisolated func getFileCIDv0(url: URL) throws -> String {
        Self.logger.info("Checking file \(url.path) CIDv0")
        do {
            let (ret, out, err) = try IPFSCommand.getFileCIDv0(file: url).run()
            if ret == 0 {
                if let cid = String(data: out, encoding: .utf8)?.trim() {
                    Self.logger.info("File \(url.path) CIDv0 \(cid)")
                    return cid
                }
                Self.logger.error("Failed to check file CIDv0: \(String(describing: out))")
            }
            else {
                Self.logger.error(
                    """
                    Failed to add check file CIDv0: process returned \(ret)
                    [stdout]
                    \(out.logFormat())
                    [stderr]
                    \(err.logFormat())
                    """
                )
            }
        }
        catch {
            Self.logger.error(
                """
                Failed to check file CIDv0: error when running IPFS process, \
                cause: \(String(describing: error))
                """
            )
        }
        throw PlanetError.IPFSError
    }

    func getStatsBW() async throws -> IPFSBandwidth {
        Self.logger.info("Getting IPFS bandwidth stats")
        do {
            let result = try await api(path: "stats/bw")
            do {
                return try JSONDecoder.shared.decode(IPFSBandwidth.self, from: result)
            }
            catch {
                Self.logger.error(
                    """
                    Failed to get IPFS bandwidth stats: got error from API call, \
                    result: \(result.logFormat()) \
                    error: \(String(describing: error))
                    """
                )
                throw PlanetError.IPFSAPIError
            }
        }
        catch {
            Self.logger.error(
                """
                Failed to get IPFS bandwidth stats: error when accessing IPFS API, \
                cause: \(String(describing: error))
                """
            )
        }
        throw PlanetError.IPFSAPIError
    }

    func getID() async throws -> IPFSID {
        Self.logger.info("Getting IPFS node ID")
        do {
            let result = try await api(path: "id")
            do {
                return try JSONDecoder.shared.decode(IPFSID.self, from: result)
            }
            catch {
                Self.logger.error(
                    """
                    Failed to decode IPFS node ID: got error from API call, \
                    result: \(result.logFormat()) \
                    error: \(String(describing: error))
                    """
                )
                throw PlanetError.IPFSAPIError
            }
        }
        catch {
            Self.logger.error(
                """
                Failed to get IPFS node ID: error when accessing IPFS API, \
                cause: \(String(describing: error))
                """
            )
        }
        throw PlanetError.IPFSAPIError
    }

    func resolveIPNSorDNSLink(name: String) async throws -> String {
        Self.logger.info("Resolving IPNS or DNSLink \(name)")
        do {
            let resolved: IPFSResolved
            let result = try await api(path: "name/resolve", args: ["arg": name])
            do {
                resolved = try JSONDecoder.shared.decode(IPFSResolved.self, from: result)
            }
            catch {
                Self.logger.error(
                    """
                    Failed to resolve IPNS or DNSLink \(name): got error from API call, \
                    error: \(result.logFormat())
                    """
                )
                throw PlanetError.IPFSAPIError
            }
            let cidWithPrefix = resolved.path
            if cidWithPrefix.starts(with: "/ipfs/") {
                return String(cidWithPrefix.dropFirst("/ipfs/".count))
            }
            Self.logger.error(
                """
                Failed to resolve IPNS or DNSLink \(name): unknown result from API call, \
                got \(result.logFormat())
                """
            )
        }
        catch {
            Self.logger.error(
                """
                Failed to resolve IPNS or DNSLink \(name): error when accessing IPFS API, \
                cause: \(String(describing: error))
                """
            )
        }
        throw PlanetError.IPFSAPIError
    }

    func pin(cid: String) async throws {
        Self.logger.info("Pinning \(cid)")
        try await IPFSDaemon.shared.api(path: "pin/add", args: ["arg": cid], timeout: 120)
    }

    func unpin(cid: String) async throws {
        Self.logger.info("Unpinning \(cid)")
        try await IPFSDaemon.shared.api(path: "pin/rm", args: ["arg": cid], timeout: 120)
    }

    func gc() async throws {
        Self.logger.info("Running garbage collection")

        // Get pinned recursive CIDs from IPFS
        let pinnedResult = try await IPFSDaemon.shared.api(
            path: "pin/ls",
            args: ["type": "recursive"]
        )

        let pinned: IPFSPinned
        do {
            pinned = try JSONDecoder.shared.decode(IPFSPinned.self, from: pinnedResult)
        }
        catch {
            Self.logger.error("GC: Failed to decode pinned objects: \(error)")
            throw PlanetError.IPFSAPIError
        }

        let pinnedCIDs = Set(pinned.keys.keys)
        Self.logger.info("GC: Found \(pinnedCIDs.count) pinned recursive CIDs")

        // Get known CIDs from PlanetStore
        var knownCIDs = Set<String>()

        // Add CIDs from MyPlanetModel
        for planet in await PlanetStore.shared.myPlanets {
            if let lastCID = planet.lastPublishedCID, !lastCID.isEmpty {
                knownCIDs.insert(lastCID)

                // Check if this planet's CID is pinned
                if !pinnedCIDs.contains(lastCID) {
                    Self.logger.warning(
                        "GC: MyPlanet '\(planet.name)' CID \(lastCID) is not pinned"
                    )
                }
                else {
                    Self.logger.info("GC: MyPlanet '\(planet.name)' CID \(lastCID) is pinned")
                }
            }
        }

        // Add CIDs from FollowingPlanetModel
        for planet in await PlanetStore.shared.followingPlanets {
            if let lastCID = planet.cid, !lastCID.isEmpty {
                knownCIDs.insert(lastCID)
            }
        }

        Self.logger.info("GC: Found \(knownCIDs.count) known CIDs from PlanetStore")

        // Find unknown CIDs (pinned but not in store)
        let unknownCIDs = pinnedCIDs.subtracting(knownCIDs)
        Self.logger.info("GC: Found \(unknownCIDs.count) unknown CIDs")

        // Check unknown CIDs for planet.json and compare with FollowingPlanetModel IDs
        if !unknownCIDs.isEmpty {
            let gateway = IPFSState.shared.getGateway()
            let followingPlanetIDs = Set(await PlanetStore.shared.followingPlanets.map { $0.id })
            let myPlanetIDs = Set(await PlanetStore.shared.myPlanets.map { $0.id })

            Self.logger.debug(
                "GC: Checking unknown CIDs against FollowingPlanets: \(followingPlanetIDs.count) IDs"
            )
            for planet in await PlanetStore.shared.followingPlanets {
                Self.logger.debug("GC: FollowingPlanet ID: \(planet.id), CID: \(planet.cid ?? "nil")")
            }

            var unmatchedPlanetIDs: [String] = []
            var unmatchedCIDs: [String] = []

            for unknownCID in unknownCIDs {
                let planetURL = URL(string: "\(gateway)/ipfs/\(unknownCID)/planet.json")!

                Self.logger.debug("GC: Checking planet.json for unknown CID \(unknownCID) at \(planetURL)")

                do {
                    let (planetData, planetResponse) = try await URLSession.shared.data(
                        from: planetURL
                    )

                    if let httpResponse = planetResponse as? HTTPURLResponse, httpResponse.ok {
                        let planetID = try JSONDecoder.shared.decode(
                            PlanetID.self,
                            from: planetData
                        )
                        Self.logger.debug(
                            "GC: Fetched planet.json for unknown CID \(unknownCID) - Planet ID: \(planetID.id)"
                        )

                        if followingPlanetIDs.contains(planetID.id) {
                            Self.logger.debug(
                                "GC: Found matching FollowingPlanet for unknown CID \(unknownCID) - Planet ID: \(planetID.id)"
                            )
                        }
                        else if myPlanetIDs.contains(planetID.id) {
                            Self.logger.debug(
                                "GC: Found matching MyPlanet for unknown CID \(unknownCID) - Planet ID: \(planetID.id)"
                            )
                        }
                        else {
                            Self.logger.debug(
                                "GC: No matching planet found for unknown CID \(unknownCID) - Planet ID: \(planetID.id)"
                            )
                            unmatchedPlanetIDs.append(planetID.id.uuidString)
                            unmatchedCIDs.append(unknownCID)
                        }
                    }
                }
                catch {
                    // Ignore errors - CID might not contain a valid planet.json
                    Self.logger.error(
                        "GC: Failed to fetch planet.json for unknown CID \(unknownCID): \(error)"
                    )
                }
            }

            let matchedPlanetCount = followingPlanetIDs.count + myPlanetIDs.count
            let matchedCIDCount = unknownCIDs.count - unmatchedCIDs.count
            Self.logger.debug("GC: Matched \(matchedCIDCount) CIDs out of \(unknownCIDs.count) unknown CIDs")
            Self.logger.debug("GC: Total planets in store: \(matchedPlanetCount) (Following: \(followingPlanetIDs.count), My: \(myPlanetIDs.count))")
            Self.logger.debug("GC: Unmatched planet IDs: \(unmatchedPlanetIDs)")
            Self.logger.debug("GC: Unmatched CIDs: \(unmatchedCIDs)")

            // Unpin unmatched CIDs
            if !unmatchedCIDs.isEmpty {
                Self.logger.info("GC: Unpinning \(unmatchedCIDs.count) unmatched CIDs")
                for cid in unmatchedCIDs {
                    do {
                        try await IPFSDaemon.shared.api(path: "pin/rm", args: ["arg": cid], timeout: 30)
                        Self.logger.info("GC: Successfully unpinned unmatched CID \(cid)")
                    } catch {
                        Self.logger.error("GC: Failed to unpin CID \(cid): \(error)")
                    }
                }
            }
        }

        // Perform actual garbage collection
        let result = try await IPFSDaemon.shared.api(path: "repo/gc", timeout: 120)
        // Parse JSON result array
        let count =
            String(data: result, encoding: .utf8)?
            .components(separatedBy: .newlines)
            .filter { $0.contains("Key") }
            .count ?? 0

        if count > 0 {
            // Create and schedule notification
            let content = UNMutableNotificationContent()
            content.title = L10n("IPFS Garbage Collection Complete")
            content.body = L10n("Removed %d unused objects", count)
            content.sound = .default
            content.interruptionLevel = .timeSensitive

            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )

            try? await UNUserNotificationCenter.current().add(request)
            Self.logger.info("Garbage collection removed \(count) objects")
        }
        else {
            Self.logger.info("Garbage collection did not remove any objects")
        }
    }

    func getFile(ipns: String, path: String = "") async throws -> Data {
        Self.logger.info("Getting file from IPNS \(ipns)\(path)")
        guard let _ = gatewayPort else {
            throw PlanetError.IPFSError
        }
        let gateway = IPFSState.shared.getGateway()
        let url = URL(string: "\(gateway)/ipns/\(ipns)\(path)")!
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url))
        guard let httpResponse = response as? HTTPURLResponse else {
            Self.logger.error("Failed to get file from IPFS \(ipns)\(path): non-HTTP response")
            throw PlanetError.IPFSAPIError
        }
        if !httpResponse.ok {
            Self.logger.error(
                """
                Failed to get file from IPFS \(ipns)\(path): HTTP status \(httpResponse.statusCode)
                [HTTP response body]
                \(data.logFormat())
                """
            )
            throw PlanetError.IPFSAPIError
        }
        return data
    }

    @discardableResult func api(
        path: String,
        args: [String: String] = [:],
        timeout: TimeInterval = 30
    ) async throws -> Data {
        guard let apiPort else {
            throw PlanetError.IPFSError
        }
        var url: URL = URL(string: "http://127.0.0.1:\(apiPort)/api/v0/\(path)")!
        if !args.isEmpty {
            url = url.appendingQueryParameters(args)
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = "POST"
        let (data, response) = try await URLSession.shared.data(for: request)
        guard
            let httpResponse = response as? HTTPURLResponse,
            httpResponse.ok
        else {
            if let errorDetails = String(data: data, encoding: .utf8) {
                Self.logger.error("Failed to access IPFS API \(path): \(errorDetails)")
                IPFSLogger.log("[ERROR] API \(path) failed: \(errorDetails)")
            }
            Self.logger.error("IPFS API Error: \(response)")
            IPFSLogger.log("[ERROR] API \(path) failed: \(response)")
            throw PlanetError.IPFSAPIError
        }
        // debugPrint the response
        if let responseString = String(data: data, encoding: .utf8) {
            if path == "swarm/peers" {
                let decoder = JSONDecoder()
                var peers = 0
                if let swarmPeers = try? decoder.decode(IPFSPeers.self, from: data) {
                    peers = swarmPeers.peers?.count ?? 0
                    Self.logger.debug("IPFS API Response for \(path): \(peers) peers")
                }
            }
            else {
                Self.logger.debug("IPFS API Response for \(path) / \(args): \(responseString)")
            }
        }
        return data
    }
}

extension IPFSDaemon {
    // DoH resolvers
    static let resolvers = JSON([
        "bit.": "https://dweb-dns.v2ex.pro/dns-query",
        "sol.": "https://dweb-dns.v2ex.pro/dns-query",
        "fc.": "https://dweb-dns.v2ex.pro/dns-query",
        "eth.": "https://dns.eth.limo/dns-query",
    ])

    static func urlForCID(_ cid: String) -> URL? {
        // CIDv0 (Qm…) doesn't work with subdomain-style gateways; always use dweb.link path style
        if cid.hasPrefix("Qm") {
            return URL(string: "https://dweb.link/ipfs/\(cid)/")
        }
        switch IPFSGateway.selectedGateway() {
        case .limo:
            // eth.limo does not support CID or IPNS subdomain resolution; fall back to eth.sucks
            return URL(string: "https://\(cid).eth.sucks/")
        case .sucks:
            return URL(string: "https://\(cid).eth.sucks/")
        case .croptop:
            return URL(string: "https://\(cid).crop.top/")
        case .dweblink:
            return URL(string: "https://dweb.link/ipfs/\(cid)/")
        }
    }

    // No CIDv0 special case needed here — IPNS names are always key-based, never CIDv0
    static func urlForIPNS(_ ipns: String) -> URL? {
        switch IPFSGateway.selectedGateway() {
        case .limo:
            // eth.limo does not support CID or IPNS subdomain resolution; fall back to eth.sucks
            return URL(string: "https://\(ipns).eth.sucks/")
        case .sucks:
            return URL(string: "https://\(ipns).eth.sucks/")
        case .croptop:
            return URL(string: "https://\(ipns).crop.top/")
        case .dweblink:
            return URL(string: "https://\(ipns).ipns.dweb.link/")
        }
    }

    private static func hasAPIFile() -> Bool {
        let apiFile = IPFSCommand.IPFSRepositoryPath.appendingPathComponent("api", isDirectory: false)
        return FileManager.default.fileExists(atPath: apiFile.path)
    }

    private static func hasDaemonControlPort(apiPort: UInt16) -> Bool {
        guard hasAPIFile() else {
            return false
        }
        return isLoopbackPortReachable(port: apiPort)
    }

    // Reference: https://stackoverflow.com/a/65162953
    static func isPortOpen(port: in_port_t) -> Bool {
        let socketFileDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        if socketFileDescriptor == -1 {
            return false
        }

        var addr = sockaddr_in()
        let sizeOfSocketAddr = MemoryLayout<sockaddr_in>.size
        addr.sin_len = __uint8_t(sizeOfSocketAddr)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Int(OSHostByteOrder()) == OSLittleEndian ? _OSSwapInt16(port) : port
        addr.sin_addr = in_addr(s_addr: inet_addr("0.0.0.0"))
        addr.sin_zero = (0, 0, 0, 0, 0, 0, 0, 0)
        var bind_addr = sockaddr()
        memcpy(&bind_addr, &addr, Int(sizeOfSocketAddr))

        if Darwin.bind(socketFileDescriptor, &bind_addr, socklen_t(sizeOfSocketAddr)) == -1 {
            return false
        }
        let isOpen = listen(socketFileDescriptor, SOMAXCONN) != -1
        Darwin.close(socketFileDescriptor)
        return isOpen
    }

    static func isLoopbackPortReachable(port: in_port_t) -> Bool {
        let socketFileDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        if socketFileDescriptor == -1 {
            return false
        }
        defer {
            Darwin.close(socketFileDescriptor)
        }

        var addr = sockaddr_in()
        let sizeOfSocketAddr = MemoryLayout<sockaddr_in>.size
        addr.sin_len = __uint8_t(sizeOfSocketAddr)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Int(OSHostByteOrder()) == OSLittleEndian ? _OSSwapInt16(port) : port
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr.sin_zero = (0, 0, 0, 0, 0, 0, 0, 0)

        return withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(socketFileDescriptor, sockaddrPointer, socklen_t(sizeOfSocketAddr))
                    == 0
            }
        }
    }

    static func scoutPort(_ range: ClosedRange<UInt16>) -> UInt16? {
        for port in range {
            if isPortOpen(port: port) {
                return port
            }
        }
        return nil
    }
}
