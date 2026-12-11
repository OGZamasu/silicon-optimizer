import Observation

/// The Decisions pane's copy of `GET /decisions`, kept current while the pane is on screen.
///
/// The pane used to hold the status in a plain `@State` that was read once on appearance,
/// while its progress bar watched `LayaInstallCenter` directly. An install that finished
/// with the pane open cleared the progress bar but left the lane "not downloaded" with its
/// Install button still showing, until the owner left the pane and came back. This owner
/// refreshes on every finished install instead, and `LayaInstallCenter.run` sends that
/// event only after the router has forgotten its readiness, so the refresh reads the
/// install's real result.
///
/// Generic over the status so a test can drive it with a value it can build in one line;
/// the pane uses `ControlAPI.DecisionsStatus`.
@MainActor
@Observable
final class DecisionsStatusFeed<Status: Sendable> {
    private(set) var status: Status?

    /// Bumped by every refresh and every direct `replace`, so a slow refresh that was
    /// overtaken cannot put an older answer back over a newer one.
    @ObservationIgnored private var generation = 0

    init(status: Status? = nil) {
        self.status = status
    }

    /// Takes an answer that arrived some other way — a lane change returns the new status.
    func replace(with status: Status) {
        generation += 1
        self.status = status
    }

    func refresh(_ load: @MainActor () async -> Status?) async {
        generation += 1
        let mine = generation
        let fresh = await load()
        guard mine == generation else { return }
        status = fresh
    }

    /// Loads now, then again after every install that finishes, until the calling task is
    /// cancelled (SwiftUI cancels a `.task` when its view goes away).
    ///
    /// Subscribes before the first load, so an install that finishes during that load is
    /// not missed.
    func follow(
        _ installs: LayaInstallCenter,
        _ load: @escaping @MainActor () async -> Status?
    ) async {
        let finishedInstalls = installs.completionEvents()
        await refresh(load)
        for await _ in finishedInstalls {
            await refresh(load)
        }
    }
}
