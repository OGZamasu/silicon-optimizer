import Foundation
import SiliconRuntime
import Testing
@testable import SiliconUI

/// The lane as the Decisions pane draws it: the badge and the checkpoint's suffix.
private struct LaneSnapshot: Sendable, Equatable {
    var available: Bool
    var checkpointInstalled: Bool
}

/// Stands in for `GET /decisions` and the router behind it.
///
/// Like the real router, availability is cached: a finished install is not reported as
/// available until readiness has been forgotten. A refresh that ran before that would
/// read the stale answer, which is the race the completion ordering exists to prevent.
private actor FakeDecisions {
    enum Failure: LocalizedError {
        case pipFailed
        var errorDescription: String? { "pip could not reach the package index." }
    }

    private var installedOnDisk = false
    private var cachedAvailable = false
    private(set) var loads = 0

    func finishInstall() { installedOnDisk = true }
    func dropCachedReadiness() { cachedAvailable = installedOnDisk }

    /// Slow on purpose, as the real router can be behind other work: a refresh that was
    /// let through before this finished would read the stale answer.
    nonisolated func forgetReadiness() async {
        try? await Task.sleep(for: .milliseconds(100))
        await dropCachedReadiness()
    }

    func status() -> LaneSnapshot {
        loads += 1
        return LaneSnapshot(available: cachedAvailable, checkpointInstalled: installedOnDisk)
    }
}

@MainActor
private func eventually(
    _ condition: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

@MainActor
@Suite struct LayaInstallRefreshTests {
    /// The bug: Decisions stayed open through an install, the progress bar went away, and
    /// the lane still said "not downloaded" with "Install Laya…" until the owner navigated
    /// away and back. Here the feed stays mounted the whole time.
    @Test func aFinishedInstallUpdatesTheMountedPaneWithoutNavigating() async throws {
        let backend = FakeDecisions()
        let center = LayaInstallCenter(invalidateReadiness: { await backend.forgetReadiness() })
        let feed = DecisionsStatusFeed<LaneSnapshot>()
        let mounted = Task { await feed.follow(center) { await backend.status() } }
        defer { mounted.cancel() }

        #expect(await eventually { center.listenerCount == 1 && feed.status != nil })
        #expect(feed.status == LaneSnapshot(available: false, checkpointInstalled: false))
        let loadsBefore = await backend.loads

        center.began(.default)
        #expect(center.isRunning)
        await center.run { progress in
            progress(LayaInstallProgress(step: "Fetching weights", detail: "", fraction: 0.5))
            await backend.finishInstall()
        }

        #expect(!center.isRunning, "the progress bar is gone")
        #expect(center.error == nil)
        #expect(await eventually {
            feed.status == LaneSnapshot(available: true, checkpointInstalled: true)
        }, "badge and checkpoint suffix show the install, with no navigation")
        // One refresh, and it already saw the forgotten readiness: the event is not sent
        // until the router's cached answer has been dropped.
        #expect(await backend.loads == loadsBefore + 1)
    }

    @Test func aFailedInstallRefreshesAndKeepsTheFailureVisible() async throws {
        let backend = FakeDecisions()
        let center = LayaInstallCenter(invalidateReadiness: { await backend.forgetReadiness() })
        let feed = DecisionsStatusFeed<LaneSnapshot>()
        let mounted = Task { await feed.follow(center) { await backend.status() } }
        defer { mounted.cancel() }
        #expect(await eventually { center.listenerCount == 1 && feed.status != nil })
        let loadsBefore = await backend.loads

        center.began(.default)
        await center.run { _ in throw FakeDecisions.Failure.pipFailed }

        #expect(!center.isRunning)
        #expect(center.error == "pip could not reach the package index.")
        #expect(await eventually { await backend.loads == loadsBefore + 1 })
        #expect(feed.status == LaneSnapshot(available: false, checkpointInstalled: false),
                "still not installed, so Install stays offered")
    }

    @Test func leavingThePaneStopsFollowing() async throws {
        let backend = FakeDecisions()
        let center = LayaInstallCenter(invalidateReadiness: { await backend.forgetReadiness() })
        let feed = DecisionsStatusFeed<LaneSnapshot>()
        let mounted = Task { await feed.follow(center) { await backend.status() } }
        #expect(await eventually { center.listenerCount == 1 })
        mounted.cancel()
        #expect(await eventually { center.listenerCount == 0 })
    }

    /// Progress reaches the center through hopped tasks, so one can arrive after the
    /// install has finished. It must not put the progress bar back up.
    @Test func lateProgressDoesNotResurrectAFinishedInstall() {
        let center = LayaInstallCenter(invalidateReadiness: {})
        center.began(.default)
        center.finished(nil)
        center.progressed(LayaInstallProgress(step: "Fetching weights", detail: "", fraction: 0.9))
        #expect(!center.isRunning)
    }

    /// A lane toggle returns a fresh status while an older refresh is still in flight;
    /// the older one must not overwrite it when it lands.
    @Test func anOvertakenRefreshDoesNotOverwriteANewerStatus() async {
        let feed = DecisionsStatusFeed<LaneSnapshot>()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let slow = Task {
            await feed.refresh {
                for await _ in gate { break }
                return LaneSnapshot(available: false, checkpointInstalled: false)
            }
        }
        await Task.yield()
        let newer = LaneSnapshot(available: true, checkpointInstalled: true)
        feed.replace(with: newer)
        open.yield()
        await slow.value
        #expect(feed.status == newer)
    }
}
