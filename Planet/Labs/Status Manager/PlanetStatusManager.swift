//
//  PlanetStatusManager.swift
//  Planet
//

import Foundation
import SwiftUI


private final class CancellableTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func set(_ task: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = cancelled
        if !shouldCancel {
            self.task = task
        }
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        task = nil
        lock.unlock()
        current?.cancel()
    }
}

class PlanetStatusManager: ObservableObject {
    static let shared = PlanetStatusManager()

    private static let terminationTimeoutNanoseconds: UInt64 = 8_000_000_000

    @Published private(set) var isClear: Bool = true
    private var isTerminating: Bool = false
    @MainActor private var didReplyToTermination: Bool = false

    @MainActor
    func updateStatus() {
        let ongoingPlanets = PlanetStore.shared.myPlanets.filter({ $0.isPublishing || $0.isRebuilding })
        let processesCount: Int
        if PlanetStore.app == .planet {
            let publishingFolders = PlanetPublishedServiceStore.shared.publishingFolders
            processesCount = ongoingPlanets.count + publishingFolders.count
        } else {
            processesCount = ongoingPlanets.count
        }
        isClear = processesCount == 0
    }

    // PlanetStatusManager controls current app termination status, if there're ongoing processes, notify user (with options) before termination.
    func reply() -> NSApplication.TerminateReply {
        if isTerminating {
            return .terminateLater
        }
        if isClear {
            terminate()
        } else {
            // Read @AppStorage(String.settingsWarnBeforeQuitIfPublishing) to determine whether to show alert or not
            if let warnBeforeQuitIfPublishing = UserDefaults.standard.object(forKey: String.settingsWarnBeforeQuitIfPublishing) as? Bool, warnBeforeQuitIfPublishing {
                wait()
            } else {
                terminate()
            }
        }
        return .terminateLater
    }

    private func wait() {
        DispatchQueue.main.async {
            NSApp.requestUserAttention(.criticalRequest)
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n("There're unfinished publish processes running, please wait for a few more seconds.")
        alert.addButton(withTitle: L10n("Wait"))
        alert.addButton(withTitle: L10n("Quit Anyway"))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            NSApplication.shared.reply(toApplicationShouldTerminate: false)
        }
        if response == .alertSecondButtonReturn {
            terminate()
        }
    }

    private func terminate() {
        guard !isTerminating else { return }
        isTerminating = true
        debugPrint("Main application is terminating...")

        if Thread.isMainThread {
            ScheduledTasksManager.shared.stopTasks()
        }

        let shouldStopAPI = UserDefaults.standard.bool(forKey: .settingsAPIEnabled)
        let cleanupTaskBox = CancellableTaskBox()

        let timeoutTask = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: Self.terminationTimeoutNanoseconds)
            guard !Task.isCancelled else { return }
            debugPrint("Application termination timed out; forcing IPFS daemon exit and completing quit.")
            cleanupTaskBox.cancel()
            IPFSDaemon.shared.forceTerminateTrackedDaemonForAppQuit()
            await MainActor.run {
                self.finishTermination(timedOut: true)
            }
        }

        let cleanupTask = Task.detached(priority: .userInitiated) {
            await MainActor.run {
                ScheduledTasksManager.shared.stopTasks()
                IPFSState.shared.prepareForTermination()
            }
            await withTaskGroup(of: Void.self) { group in
                if shouldStopAPI {
                    group.addTask {
                        try? await PlanetAPIController.shared.stop(skipStatus: true)
                    }
                }
                group.addTask {
                    try? await IPFSDaemon.shared.shutdown(forAppTermination: true)
                }
                await group.waitForAll()
            }
            timeoutTask.cancel()
            await MainActor.run {
                self.finishTermination(timedOut: false)
            }
        }
        cleanupTaskBox.set(cleanupTask)
    }

    @MainActor
    private func finishTermination(timedOut: Bool) {
        guard !didReplyToTermination else { return }
        didReplyToTermination = true
        if timedOut {
            debugPrint("Main application terminated after shutdown timeout")
        } else {
            debugPrint("Main application terminated")
        }
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
    }
}
