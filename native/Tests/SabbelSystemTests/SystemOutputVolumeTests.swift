import Foundation
import Testing
@testable import SabbelSystem

/// Touches this Mac's real output device, so it runs only with
/// `SABBEL_AUDIO_HW=1`. It sets the volume to the value it already has.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SABBEL_AUDIO_HW"] == "1"))
struct SystemOutputVolumeTests {
    @Test func readsAndSetsTheDefaultOutput() throws {
        let output = SystemOutputVolume()
        let (device, volume) = try #require(output.current())
        #expect(output.volume(of: device) == volume)
        #expect(output.set(volume, of: device))
        #expect(output.volume(of: device) == volume)
        #expect(output.volume(of: "no-such-device") == nil)
        #expect(!output.set(volume, of: "no-such-device"))
    }
}
