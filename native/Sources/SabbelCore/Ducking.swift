import Foundation

/// Lowers other audio while a take records, and brings it back afterwards.
public protocol AudioDucker: AnyObject, Sendable {
    func duck()
    func restore()
}

/// The output volume of the system's default output device.
public protocol OutputVolume: Sendable {
    /// The default output device's UID and volume (0…1); nil when it has no
    /// volume Sabbel may set, or is muted.
    func current() -> (device: String, volume: Float)?
    /// `device`'s volume, nil when the device is gone.
    func volume(of device: String) -> Float?
    /// False when the device is gone or refuses the value.
    @discardableResult func set(_ volume: Float, of device: String) -> Bool
}

/// Lowers the Mac's output volume while the hotkey is held ("ducking").
///
/// macOS has no public per-app volume, so this lowers the default output
/// device as a whole, to `level` times its volume, and fades it back on
/// release. Every step runs on one serial queue, so a release that arrives
/// mid-fade waits for that fade instead of racing it.
///
/// The volume it restores belongs to the user, so it is careful with it:
/// - The original volume is written to `marker` before the first change. If
///   Sabbel dies while ducked, `recover()` on the next launch puts it back.
/// - If the volume is no longer the one Sabbel set (the user turned it while
///   speaking, or the output device changed), it is left alone.
public final class VolumeDucker: AudioDucker, @unchecked Sendable {
    /// What a duck changed, also the marker's contents.
    struct Ducked: Codable, Equatable {
        let device: String
        let original: Float
        /// The volume the device reported after the fade down. Read back
        /// rather than assumed: Bluetooth devices round to their own steps.
        let ducked: Float
    }

    /// Below this difference a volume counts as untouched. Wider than a
    /// rounding step of Bluetooth absolute volume (1/127), narrower than one
    /// press of the volume keys (1/16).
    static let tolerance: Float = 0.04
    static let fadeDown: TimeInterval = 0.15
    static let fadeUp: TimeInterval = 0.3
    static let fadeSteps = 10

    private let output: any OutputVolume
    private let level: Float
    private let marker: URL
    private let log: (@Sendable (String) -> Void)?
    private let sleep: @Sendable (TimeInterval) -> Void
    private let queue = DispatchQueue(label: "com.sabbel.ducker", qos: .userInitiated)
    /// Only touched on `queue`.
    private var state: Ducked?

    /// - Parameters:
    ///   - level: the fraction of the current volume to duck to; 0 silences.
    ///   - marker: where the original volume is kept while ducked.
    ///   - sleep: the pause between fade steps (tests pass a no-op).
    public init(output: any OutputVolume, level: Double, marker: URL,
                log: (@Sendable (String) -> Void)? = nil,
                sleep: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.output = output
        self.level = Float(min(1, max(0, level)))
        self.marker = marker
        self.log = log
        self.sleep = sleep
    }

    public func duck() { queue.async { self.duckNow() } }

    public func restore() { queue.async { self.restoreNow(fade: Self.fadeUp) } }

    /// Restores without a fade and returns once done. For quitting.
    public func restoreImmediately() { queue.sync { self.restoreNow(fade: 0) } }

    /// After a crash while ducked: restores the volume the marker remembers,
    /// unless the user has changed it since. Call once at launch.
    public func recover() {
        queue.sync {
            guard state == nil, let data = try? Data(contentsOf: marker) else { return }
            guard let saved = try? JSONDecoder().decode(Ducked.self, from: data) else {
                removeMarker()
                return
            }
            log?("Volume was still lowered from the last run")
            state = saved
            restoreNow(fade: 0)
        }
    }

    /// Waits for queued work. For tests.
    func flush() { queue.sync {} }

    // MARK: on the queue

    private func duckNow() {
        guard state == nil, let (device, original) = output.current() else { return }
        let target = original * level
        guard original - target >= Self.tolerance else { return }
        // Written before the first change: a crash mid-fade must still find it.
        let planned = Ducked(device: device, original: original, ducked: target)
        guard writeMarker(planned) else { return }
        fade(device, from: original, to: target, over: Self.fadeDown)
        let reached = output.volume(of: device) ?? target
        let ducked = Ducked(device: device, original: original, ducked: reached)
        if ducked != planned { writeMarker(ducked) }
        state = ducked
        log?(String(format: "Volume lowered: %.2f → %.2f", original, reached))
    }

    private func restoreNow(fade duration: TimeInterval) {
        guard let saved = state else { return }
        state = nil
        defer { removeMarker() }
        guard let now = output.volume(of: saved.device) else {
            log?("Volume not restored: the output device is gone")
            return
        }
        guard abs(now - saved.ducked) <= Self.tolerance else {
            log?(String(format: "Volume not restored: changed to %.2f meanwhile", now))
            return
        }
        fade(saved.device, from: now, to: saved.original, over: duration)
        log?(String(format: "Volume restored: %.2f", saved.original))
    }

    /// Linear in volume; the last step sets `end` exactly.
    private func fade(_ device: String, from start: Float, to end: Float, over duration: TimeInterval) {
        let steps = duration > 0 ? Self.fadeSteps : 1
        for i in 1...steps {
            let value = i == steps ? end : start + (end - start) * Float(i) / Float(steps)
            guard output.set(value, of: device) else { return }
            if i < steps { sleep(duration / Double(steps)) }
        }
    }

    @discardableResult private func writeMarker(_ ducked: Ducked) -> Bool {
        do {
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(ducked).write(to: marker, options: .atomic)
            return true
        } catch {
            // Without the marker a crash would leave the Mac quiet for good.
            log?("Volume not lowered: could not save the original (\(error))")
            return false
        }
    }

    private func removeMarker() { try? FileManager.default.removeItem(at: marker) }
}
