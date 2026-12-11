import AVKit
import Foundation
import Testing
@testable import SiliconUI

/// Issue #131: on macOS 27 the Video → Result player's inline controls drew the clip's
/// first frame and no transport. Floating controls on the same `AVPlayerView` show
/// play/pause, the timeline and full screen, so they are the default for every caller.
@MainActor
@Suite struct ClipPlayerControlsTests {
    @Test func theResultPlayerDefaultsToFloatingControls() {
        let player = ClipPlayer(url: URL(fileURLWithPath: "/tmp/clip.mp4"))
        #expect(player.controlsStyle == .floating)
    }
}
