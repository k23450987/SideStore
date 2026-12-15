// Runs on the Actions host with the same Swift sources as the app. No iOS, VPN or Apple ID required.
import Foundation

private enum Failure: Error { case invalidVPN }

private actor Device {
    var checks = 0
    var scans = 0
    let readyOn: Int

    init(readyOn: Int) { self.readyOn = readyOn }

    func check() -> ShortcutRefresh.DeviceState {
        checks += 1
        return checks >= readyOn ? .ready : .missingEndpoint
    }

    func scan() { scans += 1 }

    func verify(checks expectedChecks: Int, scans expectedScans: Int) {
        precondition(checks == expectedChecks && scans == expectedScans)
    }
}

@main
struct ShortcutReadinessTests {
    static func main() async throws {
        // The address can appear after the first check without any change of port.
        for readyOn in [1, 2, 12] {
            let device = Device(readyOn: readyOn)
            let batch = ShortcutRefresh()
            try await batch.waitForDevice(check: { await device.check() }, refreshEndpoint: { await device.scan() })
            await device.verify(checks: readyOn, scans: readyOn == 12 ? 1 : 0)
        }

        // A running Bonjour lookup takes precedence over the fallback rescan.
        let discovering = Device(readyOn: 10)
        try await ShortcutRefresh().waitForDevice(
            check: { await discovering.check() },
            discoveryActive: { true },
            refreshEndpoint: { fatalError("Duplicate endpoint scan") }
        )
        await discovering.verify(checks: 10, scans: 0)

        // The database may finish after the deadline. A ready result is shared by the whole batch.
        let early = ShortcutRefresh(timeout: 0.3)
        let ready = Device(readyOn: 1)
        let preflight = Task {
            try await early.waitForDevice(check: { await ready.check() }, refreshEndpoint: {})
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        try await preflight.value
        await ready.verify(checks: 1, scans: 0)

        // An explicit configuration error must not be replaced with a timeout.
        do {
            try await ShortcutRefresh().waitForDevice(
                check: { throw Failure.invalidVPN },
                refreshEndpoint: { fatalError("Unexpected scan") }
            )
            fatalError("Expected a VPN error")
        } catch Failure.invalidVPN {}

        let expired = ShortcutRefresh(timeout: 0)
        do {
            try await expired.waitForDevice(check: { fatalError("Budget restarted") }, refreshEndpoint: {})
            fatalError("Expected an expired budget")
        } catch ShortcutRefresh.TimedOut.expired {}

        let slow = ShortcutRefresh(timeout: 0.1)
        do {
            try await slow.waitForDevice(check: { .starting }, refreshEndpoint: { fatalError("Not started") })
            fatalError("Expected a bounded wait")
        } catch ShortcutRefresh.TimedOut.expired {}

        // A non-cooperative network call must not hold the caller past the deadline.
        let blocked = ShortcutRefresh(timeout: 0.1)
        do {
            try await blocked.waitForDevice(check: {
                _ = await Task.detached { try? await Task.sleep(nanoseconds: 2_000_000_000) }.value
                return .ready
            }, refreshEndpoint: {})
            fatalError("Late success escaped")
        } catch ShortcutRefresh.TimedOut.expired {
            precondition(blocked.elapsed < 1.5)
        }

        let cancelled = Task {
            try await ShortcutRefresh().waitForDevice(check: { .starting }, refreshEndpoint: {})
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        cancelled.cancel()
        do {
            try await cancelled.value
            fatalError("Cancellation reported success")
        } catch is CancellationError {}

        await testDiscovery()
        print("Shortcut readiness tests passed")
    }

    @MainActor
    private static func testDiscovery() async {
        let discovery = RemotePairingPortDiscovery()
        var searches = 0
        let lookup: @MainActor () async -> UInt16? = {
            searches += 1
            try? await Task.sleep(nanoseconds: 100_000_000)
            return 63043
        }
        let tasks = (0..<12).map { i in
            Task { @MainActor in
                await discovery.resolve(throttled: i.isMultiple(of: 2), lookup: lookup)
            }
        }
        for task in tasks {
            let port = await task.value
            precondition(port == 63043)
        }
        precondition(searches == 1)
        let suppressed = await discovery.resolve(throttled: true, lookup: lookup)
        precondition(suppressed == nil && searches == 1)
        let next = await discovery.resolve(throttled: false, lookup: { 63044 })
        precondition(next == 63044)

        // Cancelling the first candidate must release it before the browser completes.
        let losing = Task { @MainActor in
            await discovery.resolve(throttled: false, lookup: lookup)
        }
        while !discovery.isResolving { await Task.yield() }
        let remaining = Task { @MainActor in
            await discovery.resolve(throttled: true, lookup: lookup)
        }
        losing.cancel()
        let lostPort = await losing.value
        precondition(lostPort == nil && discovery.isResolving)
        let remainingPort = await remaining.value
        precondition(remainingPort == 63043 && searches == 2)

        // A late result after the user changes settings cannot replace the new port.
        let obsolete = Task { @MainActor in
            await discovery.resolve(throttled: false, lookup: lookup)
        }
        while !discovery.isResolving { await Task.yield() }
        discovery.invalidate()
        let manual = await discovery.resolve(throttled: false, lookup: { 62000 })
        let stale = await obsolete.value
        precondition(stale == nil && manual == 62000)
    }
}
