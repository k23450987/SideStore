import Foundation

/// One budget for the entire App Intent, including database startup and the running-app check.
struct ShortcutRefresh: Sendable {
    enum DeviceState { case starting, missingEndpoint, ready }
    enum TimedOut: Error { case expired }

    private let start = ProcessInfo.processInfo.systemUptime
    private let timeout: TimeInterval

    init(timeout: TimeInterval = 3) {
        self.timeout = timeout
    }

    var elapsed: TimeInterval { ProcessInfo.processInfo.systemUptime - start }

    private func checkBudget() throws {
        try Task.checkCancellation()
        guard elapsed < timeout else { throw TimedOut.expired }
    }

    func waitForDevice(
        check: @escaping @Sendable () async throws -> DeviceState,
        discoveryActive: @escaping @Sendable () async -> Bool = { false },
        refreshEndpoint: @escaping @Sendable () async -> Void
    ) async throws {
        try checkBudget()

        // A task group would also wait for a losing, non-cancellable TCP/UDID probe.
        // Only the caller continues to signing. A late probe can never start a refresh.
        let completion = AsyncThrowingStream<Void, Error> { continuation in
            let timer = Task {
                let remaining = max(0, timeout - elapsed)
                try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                continuation.finish(throwing: TimedOut.expired)
            }
            let worker = Task {
                var rescan: Task<Void, Never>?
                defer { rescan?.cancel() }
                var missingSince: TimeInterval?
                do {
                    while true {
                        try checkBudget()
                        let state = try await check()
                        try checkBudget()
                        switch state {
                        case .ready:
                            continuation.finish()
                            return
                        case .starting:
                            break
                        case .missingEndpoint:
                            // Give the existing network observer a chance to publish the peer first.
                            // If the initial scan used an unknown protocol, re-probe once after startup.
                            if rescan == nil {
                                if await discoveryActive() {
                                    missingSince = nil
                                } else if let since = missingSince, elapsed - since >= 0.3 {
                                    try checkBudget()
                                    rescan = Task {
                                        guard !Task.isCancelled else { return }
                                        await refreshEndpoint()
                                    }
                                } else if missingSince == nil {
                                    missingSince = elapsed
                                }
                            }
                        }
                        try await Task.sleep(nanoseconds: 50_000_000)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                worker.cancel()
                timer.cancel()
            }
        }
        for try await _ in completion {}
        try Task.checkCancellation()
    }
}

/// Both candidate probes and operation retries use this same in-flight Bonjour lookup.
@MainActor
final class RemotePairingPortDiscovery {
    private var active: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<UInt16?, Never>] = [:]
    private var lastCompletion: TimeInterval?
    var isResolving: Bool { active != nil }

    func invalidate() {
        active?.cancel()
        finish(nil)
        lastCompletion = nil
    }

    private func finish(_ port: UInt16?) {
        active = nil
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending { waiter.resume(returning: port) }
    }

    func resolve(throttled: Bool, lookup: @escaping @MainActor () async -> UInt16?) async -> UInt16? {
        guard !Task.isCancelled else { return nil }
        if active == nil, throttled, let lastCompletion,
           ProcessInfo.processInfo.systemUptime - lastCompletion < 5 {
            return nil
        }

        // minimuxer cancels the other candidates as soon as a peer wins. A cancelled
        // candidate must leave its task group without waiting for the shared browser.
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<UInt16?, Never>) in
                guard !Task.isCancelled else {
                    waiter.resume(returning: nil)
                    return
                }
                waiters[id] = waiter
                guard active == nil else { return }
                active = Task {
                    let result = await lookup()
                    guard !Task.isCancelled else { return } // Settings changed while resolving.
                    lastCompletion = ProcessInfo.processInfo.systemUptime
                    finish(result)
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.waiters.removeValue(forKey: id)?.resume(returning: nil)
            }
        }
    }
}
