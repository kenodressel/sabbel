import Foundation
import Testing
@testable import SabbelCore

/// One output device whose volume the tests read and turn.
final class FakeOutputVolume: OutputVolume, @unchecked Sendable {
    private let lock = NSLock()
    private var _device: String?
    private var _volume: Float
    private var _sets: [Float] = []
    /// Rounds every set value, like Bluetooth absolute volume.
    let quantum: Float?

    init(device: String? = "speakers", volume: Float = 0.8, quantum: Float? = nil) {
        _device = device
        _volume = volume
        self.quantum = quantum
    }

    /// nil: no output device with a volume.
    var device: String? {
        get { lock.withLock { _device } }
        set { lock.withLock { _device = newValue } }
    }
    /// What the user (or Sabbel) last set.
    var level: Float {
        get { lock.withLock { _volume } }
        set { lock.withLock { _volume = newValue } }
    }
    var sets: [Float] { lock.withLock { _sets } }

    func current() -> (device: String, volume: Float)? {
        lock.withLock { _device.map { ($0, _volume) } }
    }

    func volume(of device: String) -> Float? {
        lock.withLock { _device == device ? _volume : nil }
    }

    func set(_ volume: Float, of device: String) -> Bool {
        lock.withLock {
            guard _device == device else { return false }
            let value = quantum.map { ($0 * (volume / $0).rounded()) } ?? volume
            _volume = value
            _sets.append(value)
            return true
        }
    }
}

/// Counts duck and restore calls.
final class FakeDucker: AudioDucker, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] { lock.withLock { _calls } }
    func duck() { lock.withLock { _calls.append("duck") } }
    func restore() { lock.withLock { _calls.append("restore") } }
}

private func marker() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("sabbel-duck-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("ducked-volume.json")
}

private func ducker(_ output: FakeOutputVolume, level: Double = 0.2, marker url: URL = marker(),
                    log: (@Sendable (String) -> Void)? = nil) -> VolumeDucker {
    VolumeDucker(output: output, level: level, marker: url, log: log, sleep: { _ in })
}

private func close(_ a: Float, _ b: Float) -> Bool { abs(a - b) < 0.0001 }

@Suite struct VolumeDuckerTests {
    @Test func ducksToTheLevelAndFadesBack() {
        let output = FakeOutputVolume(volume: 0.8)
        let url = marker()
        let d = ducker(output, marker: url)
        d.duck()
        d.flush()
        #expect(close(output.level, 0.16))
        #expect(output.sets.count == VolumeDucker.fadeSteps)
        #expect(FileManager.default.fileExists(atPath: url.path))

        d.restore()
        d.flush()
        #expect(close(output.level, 0.8))
        #expect(output.sets.count == 2 * VolumeDucker.fadeSteps)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func fadeIsMonotonic() {
        let output = FakeOutputVolume(volume: 1.0)
        let d = ducker(output)
        d.duck()
        d.flush()
        #expect(output.sets == output.sets.sorted(by: >))
    }

    @Test func leavesAVolumeTheUserChangedMeanwhile() {
        let output = FakeOutputVolume(volume: 0.8)
        let d = ducker(output)
        d.duck()
        d.flush()
        output.level = 0.5
        d.restore()
        d.flush()
        #expect(output.level == 0.5)
    }

    @Test func restoresDespiteDeviceRounding() {
        // Bluetooth rounds 0.16 to its own step; the read-back value is the reference.
        // The original is on the device's grid (12/16); its fifth, 0.15, is not.
        let output = FakeOutputVolume(volume: 0.75, quantum: 1 / 16)
        let d = ducker(output)
        d.duck()
        d.flush()
        #expect(close(output.level, 0.125))
        d.restore()
        d.flush()
        #expect(close(output.level, 0.75))
    }

    @Test func nothingWithoutAVolumeOrWhenAlreadyQuiet() {
        let none = FakeOutputVolume(device: nil)
        let a = ducker(none)
        a.duck()
        a.restore()
        a.flush()
        #expect(none.sets.isEmpty)

        let quiet = FakeOutputVolume(volume: 0.02)
        let b = ducker(quiet)
        b.duck()
        b.restore()
        b.flush()
        #expect(quiet.sets.isEmpty)

        let full = FakeOutputVolume(volume: 0.8)
        let c = ducker(full, level: 1)
        c.duck()
        c.flush()
        #expect(full.sets.isEmpty)
    }

    @Test func secondDuckIsIgnoredAndRestoreWithoutDuckDoesNothing() {
        let output = FakeOutputVolume(volume: 0.8)
        let d = ducker(output)
        d.restore()
        d.flush()
        #expect(output.sets.isEmpty)
        d.duck()
        d.duck()
        d.flush()
        #expect(output.sets.count == VolumeDucker.fadeSteps)
        d.restore()
        d.flush()
        #expect(close(output.level, 0.8))
    }

    @Test func deviceGoneMeanwhileIsLeftAlone() {
        let output = FakeOutputVolume(volume: 0.8)
        let url = marker()
        let d = ducker(output, marker: url)
        d.duck()
        d.flush()
        output.device = "headphones"
        d.restore()
        d.flush()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(output.sets.count == VolumeDucker.fadeSteps)
    }

    @Test func restoreImmediatelySetsOnce() {
        let output = FakeOutputVolume(volume: 0.8)
        let d = ducker(output)
        d.duck()
        d.restoreImmediately()
        #expect(close(output.level, 0.8))
        #expect(output.sets.count == VolumeDucker.fadeSteps + 1)
    }

    @Test func recoverRestoresAfterACrash() {
        let output = FakeOutputVolume(volume: 0.8)
        let url = marker()
        let crashed = ducker(output, marker: url)
        crashed.duck()
        crashed.flush()
        // A new launch: a fresh ducker finds the marker.
        let next = ducker(output, marker: url)
        next.recover()
        #expect(close(output.level, 0.8))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func recoverKeepsAVolumeChangedSinceTheCrash() {
        let output = FakeOutputVolume(volume: 0.8)
        let url = marker()
        let crashed = ducker(output, marker: url)
        crashed.duck()
        crashed.flush()
        output.level = 0.6
        ducker(output, marker: url).recover()
        #expect(output.level == 0.6)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func recoverWithoutMarkerOrWithGarbage() throws {
        let output = FakeOutputVolume(volume: 0.8)
        ducker(output).recover()
        let url = marker()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("nope".utf8).write(to: url)
        ducker(output, marker: url).recover()
        #expect(output.sets.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func noDuckWhenTheMarkerCannotBeWritten() throws {
        let output = FakeOutputVolume(volume: 0.8)
        // A file where the marker's directory should be.
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("sabbel-block-\(UUID().uuidString)")
        try Data().write(to: blocker)
        let d = ducker(output, marker: blocker.appendingPathComponent("ducked-volume.json"))
        d.duck()
        d.flush()
        #expect(output.sets.isEmpty)
    }
}

@MainActor
@Suite struct TakeDuckingTests {
    private func settings(duck: Bool) -> SabbelSettings {
        var s = SabbelSettings()
        s.duckVolume = duck
        return s
    }

    @Test func offByDefault() async {
        #expect(!SabbelSettings().duckVolume)
        let ducker = FakeDucker()
        let h = Harness(ducker: ducker)
        h.coordinator.handle(.start)
        try? await Task.sleep(for: .milliseconds(80))
        h.coordinator.handle(.stop)
        #expect(ducker.calls.isEmpty)
    }

    @Test func ducksAfterTheDelayAndRestoresOnRelease() async {
        let ducker = FakeDucker()
        let h = Harness(settings: settings(duck: true), ducker: ducker)
        h.coordinator.handle(.start)
        #expect(ducker.calls.isEmpty)
        #expect(await eventually { ducker.calls == ["duck"] })
        h.coordinator.handle(.stop)
        #expect(ducker.calls == ["duck", "restore"])
    }

    @Test func aShortPressNeverDucks() async {
        let ducker = FakeDucker()
        let h = Harness(settings: settings(duck: true), ducker: ducker, duckDelay: .milliseconds(200))
        h.coordinator.handle(.start)
        h.coordinator.handle(.cancel(.combo))
        try? await Task.sleep(for: .milliseconds(300))
        #expect(ducker.calls.isEmpty)
    }

    @Test func cancelRestores() async {
        let ducker = FakeDucker()
        let h = Harness(settings: settings(duck: true), ducker: ducker)
        h.coordinator.handle(.start)
        #expect(await eventually { ducker.calls == ["duck"] })
        h.coordinator.handle(.cancel(.escape))
        #expect(ducker.calls == ["duck", "restore"])
    }

    @Test func menuToggleTakesEffectAndOffStillRestores() async {
        let ducker = FakeDucker()
        let h = Harness(ducker: ducker)
        h.coordinator.duckVolume = true
        h.coordinator.handle(.start)
        #expect(await eventually { ducker.calls == ["duck"] })
        h.coordinator.duckVolume = false
        h.coordinator.handle(.stop)
        #expect(ducker.calls == ["duck", "restore"])
    }
}
