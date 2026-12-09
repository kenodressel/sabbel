import Foundation

/// What the menu bar icon shows.
public enum IconState: Equatable, Sendable { case idle, recording, working, error(String), failed }

/// Where the speech model is. The app sets it as loading progresses.
public enum ModelState: Equatable, Sendable { case loading(progress: Double?), ready, failed(String) }

/// The microphone, as the coordinator sees it.
public protocol AudioSource: AnyObject, Sendable {
    /// Starts capture; returns the name of a chosen mic that was missing (fell back to default), if any.
    func start(device: String?, onSamples: @escaping @Sendable ([Float]) -> Void) throws -> String?
    func stop()
}

/// Reads the app and field that have focus when a take starts.
public protocol FocusProbe: Sendable {
    /// The frontmost app, and whether its focused element is a password field.
    func capture() -> (target: FocusTarget?, secure: Bool)
    /// Sabbel's own pid.
    var ownPID: Int32 { get }
}

/// The menu bar, notifications and live window.
@MainActor public protocol SabbelUI: AnyObject {
    func show(_ icon: IconState, status: String)
    func notify(_ notice: Notice)
    /// `masked`: the take started in a password field, so the text must not be shown.
    func live(_ text: LiveText, masked: Bool)
    /// The recording take's mic level, 0…1, at most `LevelThrottle.maxRate` times a second.
    func level(_ level: Double)
    /// The newest take started, was released, cancelled or finished (the recording overlay).
    func take(_ event: TakeEvent)
}

/// The app's behaviour: one take from hotkey press to pasted text. Port of `SabbelApp`.
///
/// - A take's transcriber, statistics and focus target are created at press
///   time and travel with it, so a second press can never take over the first
///   take's target while that one is still transcribing.
/// - Released takes are pasted one at a time, in take order, off the main actor
///   (`PasteLine`): waiting out held modifiers and polling for the paste froze
///   the menu bar for up to 3 s when it ran on the main thread.
@MainActor
public final class TakeCoordinator {
    /// The take being recorded.
    private struct Capture {
        let transcriber: StreamingTranscriber
        let samples: AsyncStream<[Float]>.Continuation
        let feeder: Task<TakeStats, Never>
        let live: Task<Void, Never>
        let target: FocusTarget?
        let secure: Bool
        /// The take's audio, kept for "Transcribe Last Recording Again"; nil when nothing is kept.
        let audio: TakeAudio?
        /// When the hotkey went down, on `now`'s clock.
        let pressed: TimeInterval
        let id: Int
    }

    private let audio: any AudioSource
    private let focus: any FocusProbe
    private let ui: any SabbelUI
    private let makeTranscriber: @Sendable () -> StreamingTranscriber
    private let errorClearDelay: Duration
    private let now: @Sendable () -> TimeInterval
    private let log: (@Sendable (String) -> Void)?
    private let jobs: AsyncStream<PasteJob>.Continuation
    private let line: PasteLine
    private let injector: Injector
    private let date: @Sendable () -> Date
    private let audioCapacity: Int
    private let ducker: (any AudioDucker)?
    private let duckDelay: Duration

    /// After this long a press is dictation, not an ⌥-combo, and other audio is
    /// lowered. Real combos last 0.14-0.49 s, so a few still dip briefly; a
    /// longer wait would leave the first words under full music.
    public static let defaultDuckDelay: Duration = .milliseconds(300)

    /// The app sets it as loading progresses.
    public var modelState: ModelState = .loading(progress: nil) {
        didSet { modelStateChanged(from: oldValue) }
    }

    /// Accessibility and Microphone are granted and the hotkey is live. Until
    /// then the status line belongs to the app (see `showStatus`).
    public var permissionsReady = false {
        didSet { render() }
    }

    /// The menu toggle. Only changes behaviour; the caller persists it with `Preferences.save`.
    public var historyEnabled: Bool

    /// The menu toggle: lower other audio while a take records. Only changes
    /// behaviour; the caller persists it with `Preferences.save`.
    public var duckVolume: Bool

    /// The microphone chosen in the menu, nil for the system default. Choosing
    /// another one forgets which missing mic the user was already told about.
    public var audioDevice: String? {
        didSet { if audioDevice != oldValue { notifiedMissingDevice = nil } }
    }

    /// What the menu bar shows right now (also for "Copy diagnostics").
    public private(set) var icon: IconState = .working
    public private(set) var status = "Starting"

    private var shown = false
    private var appStatus = "Starting"
    private var capture: Capture?
    private var nextTakeID = 0
    /// Only the newest take's live text reaches the window.
    private var liveTakeID: Int?
    /// Released takes not yet pasted or rejected.
    private var pending = 0
    /// Their ids, in take order: the paste line delivers results in that order.
    private var released: [Int] = []
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var errorText: String?
    private var errorClear: Task<Void, Never>?
    private var notifiedMissingDevice: String?
    /// Waits out `duckDelay` for the recording take.
    private var duckTimer: Task<Void, Never>?
    /// `ducker.duck()` was called and its `restore()` is still owed.
    private var ducked = false

    /// The last delivered dictations, newest first. Memory only.
    public private(set) var recent: RecentDictations
    /// The audio of the last released take, and the app it started in. Never
    /// kept for a take that started in a secure field.
    private var lastAudio: TakeAudio?
    private var lastTarget: FocusTarget?
    /// For the live text's preview; the paste line runs the final pass.
    private let pipeline: TextPipeline

    /// - Parameters:
    ///   - pipeline: rewrites the final text before it is pasted and saved.
    ///   - errorClearDelay: how long an error stays in the menu bar before it
    ///     clears back to idle.
    ///   - now: a monotonic clock in seconds, for the hold time of a take.
    ///   - log: receives the decisions `app.py` logs, never the dictated text.
    public init(settings: SabbelSettings, paths: SabbelPaths, audio: any AudioSource, focus: any FocusProbe,
                injector: Injector, makeTranscriber: @escaping @Sendable () -> StreamingTranscriber,
                ui: any SabbelUI, pipeline: TextPipeline = .identity, errorClearDelay: Duration = .seconds(2),
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                log: (@Sendable (String) -> Void)? = nil,
                date: @escaping @Sendable () -> Date = { Date() },
                audioCapacity: Int = TakeAudio.defaultCapacity,
                ducker: (any AudioDucker)? = nil, duckDelay: Duration = TakeCoordinator.defaultDuckDelay) {
        self.audio = audio
        self.focus = focus
        self.ui = ui
        self.makeTranscriber = makeTranscriber
        self.errorClearDelay = errorClearDelay
        self.now = now
        self.log = log
        self.injector = injector
        self.date = date
        self.audioCapacity = audioCapacity
        self.ducker = ducker
        self.duckDelay = duckDelay
        duckVolume = settings.duckVolume
        self.pipeline = pipeline
        recent = RecentDictations(limit: settings.recentLimit)
        historyEnabled = settings.historyEnabled
        audioDevice = settings.audioDevice

        let (stream, jobs) = AsyncStream.makeStream(of: PasteJob.self)
        self.jobs = jobs
        let line = PasteLine(injector: injector,
                             history: HistoryLog(url: paths.historyLog, maxBytes: settings.historyMaxBytes),
                             minDuration: settings.minDuration, pipeline: pipeline,
                             voiceCommands: settings.voiceCommands, log: log)
        self.line = line
        let deliver: @Sendable (TakeResult) async -> Void = { [weak self] result in
            await self?.finished(result)
        }
        Task.detached(priority: .userInitiated) { await line.run(stream, deliver: deliver) }
        render()
    }

    deinit { jobs.finish() }

    /// A status line the app owns: "Accessibility missing", "Microphone missing".
    /// Shown while `permissionsReady` is false.
    public func showStatus(_ text: String) {
        appStatus = text
        render()
    }

    public func handle(_ action: HotkeyAction) {
        switch action {
        case .start: start()
        case .stop: stop()
        case .cancel(let reason): cancel(reason)
        }
    }

    /// Returns once every released take has been pasted or rejected and shown.
    public func waitUntilIdle() async {
        guard pending > 0 else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    // MARK: takes

    private func start() {
        switch modelState {
        case .failed(let message):
            info("Recording blocked: model failed to load")
            ui.notify(.modelFailed(message))
            return
        case .loading:
            info("Recording blocked: model still loading")
            ui.notify(.modelLoading)
            return
        case .ready:
            break
        }
        guard capture == nil else { return }
        info("Recording start requested")
        let pressed = now()

        // Snapshot the target app now: transcription takes seconds and the user
        // often switches windows while it runs.
        let focused = focus.capture()
        var target = focused.target
        if target?.pid == focus.ownPID {
            // Sabbel itself (its menu, say) is never the destination. With
            // no target the injector judges whatever field is frontmost at paste
            // time, and leaves the text in the clipboard if that is Sabbel again.
            target = nil
        }

        let transcriber = makeTranscriber()
        // Nothing of a secure take is kept, and nothing at all when Recent is off.
        let kept = (focused.secure || recent.limit == 0) ? nil : TakeAudio(capacity: audioCapacity)
        let (samples, sink) = AsyncStream.makeStream(of: [Float].self)
        nextTakeID += 1
        let id = nextTakeID
        let meter = LevelMeter(now: now)
        let missing: String?
        do {
            missing = try audio.start(device: audioDevice) { [weak self] buffer in
                sink.yield(buffer)
                if let level = meter.measure(buffer) {
                    Task { @MainActor in self?.deliverLevel(level, take: id) }
                }
            }
        } catch {
            info("Recorder error: \(error)")
            sink.finish()
            showError("Mic error")
            return
        }
        if let missing {
            if missing != notifiedMissingDevice {
                notifiedMissingDevice = missing
                ui.notify(.micFallback(missing))
            }
        } else {
            notifiedMissingDevice = nil
        }

        // One serial consumer per take: `append` must see the buffers in order,
        // and the stats must count every one of them.
        let feeder = Task.detached(priority: .userInitiated) { () -> TakeStats in
            var stats = TakeStats()
            for await buffer in samples {
                stats.add(buffer)
                kept?.append(buffer)
                await transcriber.append(buffer)
            }
            return stats
        }

        liveTakeID = id
        let secure = focused.secure
        ui.live(LiveText(settled: "", provisional: ""), masked: secure)
        let pipeline = self.pipeline, previewTarget = target
        let live = Task { [weak self] in
            // Settled text only grows, so its preview is redone only when it changes.
            var settled = "", preview = ""
            for await text in transcriber.updates {
                guard let self else { return }
                guard self.liveTakeID == id else { continue }
                if secure {
                    self.ui.live(text, masked: true)
                    continue
                }
                if text.settled != settled {
                    settled = text.settled
                    preview = pipeline.preview(settled, target: previewTarget)
                }
                self.ui.live(LiveText(settled: preview, provisional: text.provisional), masked: false)
            }
        }

        capture = Capture(transcriber: transcriber, samples: sink, feeder: feeder, live: live,
                          target: target, secure: secure, audio: kept, pressed: pressed, id: id)
        // A new take replaces an error still on display.
        clearError()
        ui.take(.started(take: id))
        scheduleDuck(take: id)
        render()
    }

    // MARK: ducking

    private func scheduleDuck(take id: Int) {
        guard duckVolume, let ducker else { return }
        let delay = duckDelay
        duckTimer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.capture?.id == id, !self.ducked else { return }
            self.ducked = true
            ducker.duck()
        }
    }

    /// Ends ducking for the take that just stopped or was cancelled. Restores
    /// even if the toggle was switched off meanwhile.
    private func endDuck() {
        duckTimer?.cancel()
        duckTimer = nil
        guard ducked else { return }
        ducked = false
        ducker?.restore()
    }

    /// Only the take still recording moves the bars.
    private func deliverLevel(_ level: Double, take id: Int) {
        guard capture?.id == id else { return }
        ui.level(level)
    }

    private func stop() {
        guard let take = capture else {
            info("Recording stop ignored — capture never started")
            return
        }
        capture = nil
        info("Recording stop requested")
        audio.stop()
        endDuck()
        take.samples.finish()
        lastAudio = take.audio
        lastTarget = take.target
        pending += 1
        released.append(take.id)
        ui.take(.released(take: take.id))
        jobs.yield(PasteJob(transcriber: take.transcriber, feeder: take.feeder, target: take.target,
                            secure: take.secure, saveHistory: historyEnabled, held: now() - take.pressed))
        render()
    }

    /// Drop the audio, transcribe nothing.
    ///
    /// Two very different events land here. A combo cancel is ⌥-typing and
    /// happens dozens of times a day, so it stays silent. Escape is a deliberate
    /// abort, and staying silent there reads as a bug: the user spoke and got
    /// nothing back, with no sign the app meant it.
    private func cancel(_ reason: CancelReason) {
        guard let take = capture else { return }
        capture = nil
        info("Recording cancelled (\(reason))")
        audio.stop()
        endDuck()
        take.samples.finish()
        take.feeder.cancel()
        take.live.cancel()
        ui.live(LiveText(settled: "", provisional: ""), masked: take.secure)
        if reason == .escape { ui.notify(.cancelled) }
        ui.take(.cancelled(take: take.id))
        render()
    }

    private func finished(_ result: TakeResult) {
        pending -= 1
        if !released.isEmpty { ui.take(.finished(take: released.removeFirst(), result.end)) }
        switch result {
        case .rejected(.tooShort):
            showError("Too short")
        case .rejected(.deadStream):
            showError("No signal")
            ui.notify(.deadStream)
        case .rejected(.noSpeech):
            showError("No audio")
            ui.notify(.noAudio)
        case .rejected(.accept):
            render()
        case .failed:
            showError("Error")
        case .notRecognized:
            showError("Not recognized")
        case .sentReturn:
            render()
        case .outcome(let outcome):
            if let notice = Self.notice(for: outcome) { ui.notify(notice) }
            render()
        case .delivered(let outcome, let text, let app):
            remember(text, app: app)
            if let notice = Self.notice(for: outcome) { ui.notify(notice) }
            render()
        }
        releaseIdleWaiters()
    }

    private func releaseIdleWaiters() {
        guard pending == 0 else { return }
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    // MARK: recent dictations

    /// A take or a re-transcription is running; neither starts while one is.
    private var busy: Bool { capture != nil || pending > 0 }

    /// "Transcribe Last Recording Again" is possible: audio is kept and nothing runs.
    public var canRetranscribe: Bool {
        lastAudio != nil && lastAudio?.count != 0 && !busy && modelState == .ready
    }

    /// How many samples of the last take are kept (0 when none).
    public var retainedSampleCount: Int { lastAudio?.count ?? 0 }

    private func remember(_ text: String, app: String?) {
        recent.append(RecentDictation(text: text, date: date(), appName: app))
    }

    /// Pastes the newest entry into whatever app is frontmost, through the same
    /// injector (so its focus and password-field checks apply).
    public func pasteLastDictation() {
        guard let text = recent.entries.first?.text else { return }
        Task { [weak self, line] in
            let outcome = await line.paste(text)
            guard let self else { return }
            self.info("Paste last: \(outcome.rawValue)")
            if let notice = Self.notice(for: outcome) { self.ui.notify(notice) }
        }
    }

    /// Copies an entry to the clipboard as an ordinary copy.
    public func copyRecent(id: RecentDictation.ID) {
        guard let entry = recent.entries.first(where: { $0.id == id }) else { return }
        injector.copy(entry.text)
        ui.notify(.copiedRecent)
    }

    /// Forgets the entries and the kept audio.
    public func clearRecent() {
        recent.clear()
        if !busy { lastAudio = nil }
    }

    /// Recognises the last released take again, runs the pipeline with its
    /// original target and copies the result (not pasted: focus has moved on).
    public func retranscribeLast() {
        guard canRetranscribe, let audio = lastAudio else { return }
        info("Re-transcribing the last recording: samples=\(audio.count)")
        let transcriber = makeTranscriber()
        let target = lastTarget
        clearError()
        pending += 1
        render()
        Task { [weak self, line] in
            let result = await line.retranscribe(audio.samples, with: transcriber, target: target)
            self?.retranscribed(result, target: target)
        }
    }

    private func retranscribed(_ result: Retranscription, target: FocusTarget?) {
        pending -= 1
        switch result {
        case .text(let text):
            remember(text, app: target?.name)
            injector.copy(text)
            ui.notify(.copiedRecent)
            render()
        case .notRecognized:
            showError("Not recognized")
        case .failed:
            showError("Error")
        }
        releaseIdleWaiters()
    }

    private static func notice(for outcome: InjectOutcome) -> Notice? {
        switch outcome {
        case .pasted: nil
        case .leftInClipboard: .textCopiedNoField
        case .focusChanged: .textCopiedFocusChanged
        case .refusedSecure: .discardedSecure
        }
    }

    // MARK: status

    private func modelStateChanged(from old: ModelState) {
        if case .failed(let message) = modelState, modelState != old {
            // Deliberately not an error that clears: that would claim "Ready"
            // after two seconds while every hotkey press is refused.
            clearError()
            ui.notify(.modelFailed(message))
        }
        render()
    }

    /// Shows `text` in the menu bar and clears it after `errorClearDelay`.
    private func showError(_ text: String) {
        info("Sabbel error: \(text)")
        clearError()
        errorText = text
        let delay = errorClearDelay
        errorClear = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.errorText = nil
            self.render()
        }
        render()
    }

    private func clearError() {
        errorClear?.cancel()
        errorClear = nil
        errorText = nil
    }

    /// The status line when nothing more specific is showing. Never "Ready"
    /// while the model is loading or failed, so the menu never claims the app
    /// works while every press is refused.
    private var baseStatus: String {
        guard permissionsReady else { return appStatus }
        switch modelState {
        case .loading(let progress?):
            let percent = min(100, max(0, Int((progress * 100 + 1e-6).rounded(.down))))
            return "Downloading model… \(percent)%"
        case .loading(nil): return "Loading model..."
        case .ready: return "Ready"
        case .failed: return "Model failed — restart Sabbel"
        }
    }

    /// Derives icon and status from the state, in priority order: a failed
    /// model, recording (the user must always see the mic is live), an error,
    /// work in progress (takes or the model loading), idle.
    private func render() {
        let next: (IconState, String)
        if case .failed = modelState {
            next = (.failed, "Model failed — restart Sabbel")
        } else if capture != nil {
            next = (.recording, baseStatus)
        } else if let errorText {
            next = (.error(errorText), errorText)
        } else if pending > 0 || modelState != .ready {
            next = (.working, baseStatus)
        } else {
            next = (.idle, baseStatus)
        }
        guard !shown || next.0 != icon || next.1 != status else { return }
        shown = true
        (icon, status) = next
        ui.show(icon, status: status)
    }

    private func info(_ message: String) { log?(message) }
}

extension TakeResult {
    /// The overlay's reading of the result; failures use the menu bar's error text.
    var end: TakeEnd {
        switch self {
        case .rejected(.tooShort): .failed("Too short")
        case .rejected(.deadStream): .failed("No signal")
        case .rejected(.noSpeech): .failed("No audio")
        case .rejected(.accept), .failed: .failed("Error")
        case .notRecognized: .failed("Not recognized")
        case .outcome(.pasted): .pasted
        case .outcome(.leftInClipboard), .outcome(.focusChanged): .copied
        case .outcome(.refusedSecure): .failed("Discarded")
        case .delivered(.pasted, _, _): .pasted
        case .delivered(.refusedSecure, _, _): .failed("Discarded")
        case .delivered: .copied
        case .sentReturn(let pressed): pressed ? .pasted : .failed("Not sent")
        }
    }
}

/// A released take on its way to the paste line.
struct PasteJob: Sendable {
    let transcriber: StreamingTranscriber
    /// Ends when capture has stopped and every buffer was appended.
    let feeder: Task<TakeStats, Never>
    let target: FocusTarget?
    /// The take started in a password field.
    let secure: Bool
    let saveHistory: Bool
    /// How long the hotkey was held, press to release.
    let held: TimeInterval
}

/// What became of a released take.
enum TakeResult: Sendable {
    case rejected(TakeVerdict)
    /// The final recognition threw.
    case failed
    case notRecognized
    /// A send-only dictation: nothing pasted; Return pressed, or refused (focus moved, password field).
    case sentReturn(pressed: Bool)
    /// What became of the paste; `.refusedSecure` also for a take that started in a password field.
    case outcome(InjectOutcome)
    /// The text reached the injector (and was not refused for a password field):
    /// what became of it, the text and the name of the app the take started in.
    case delivered(InjectOutcome, text: String, app: String?)
}

/// The result of recognising a kept recording again.
enum Retranscription: Sendable {
    case text(String)
    case notRecognized
    case failed
}

/// Finishes, judges, pastes and saves released takes one at a time, in take order.
///
/// Its executor is a dedicated serial queue, so the injector's blocking waits
/// (held modifiers, paste verification) never occupy the main thread or a
/// thread of the shared concurrency pool.
actor PasteLine {
    private let queue = DispatchSerialQueue(label: "com.sabbel.paste", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let injector: Injector
    private let history: HistoryLog
    private let minDuration: TimeInterval
    private let pipeline: TextPipeline
    private let voiceCommands: Bool
    private let log: (@Sendable (String) -> Void)?

    /// Time for the target app to insert pasted text before Return is pressed.
    static let returnSettle: TimeInterval = 0.08

    init(injector: Injector, history: HistoryLog, minDuration: TimeInterval, pipeline: TextPipeline,
         voiceCommands: Bool = true, log: (@Sendable (String) -> Void)?) {
        self.injector = injector
        self.history = history
        self.minDuration = minDuration
        self.pipeline = pipeline
        self.voiceCommands = voiceCommands
        self.log = log
    }

    /// The single consumer: a job's result is delivered before the next job
    /// starts, so pastes and their notices keep take order.
    func run(_ jobs: AsyncStream<PasteJob>, deliver: @Sendable (TakeResult) async -> Void) async {
        for await job in jobs {
            await deliver(await process(job))
        }
    }

    private func process(_ job: PasteJob) async -> TakeResult {
        let stats = await job.feeder.value
        let verdict = stats.verdict(minDuration: minDuration, heldFor: job.held)
        log?("Processing take: duration=\(String(format: "%.3f", stats.duration))s "
             + "held=\(String(format: "%.3f", job.held))s verdict=\(verdict)")

        // Judged before the text is awaited, but a rejected take still finishes,
        // so its transcriber's live stream closes.
        guard verdict == .accept else {
            _ = try? await job.transcriber.finish()
            return .rejected(verdict)
        }

        // A take that started in a password field is a dictated password: it is
        // never pasted, copied or saved, wherever focus has moved since. The
        // injector's own check only sees the field focused at paste time.
        if job.secure {
            _ = try? await job.transcriber.finish()
            log?("Take started in a secure field — discarded")
            return .outcome(.refusedSecure)
        }

        let recognized: String
        do {
            recognized = try await job.transcriber.finish()
        } catch {
            log?("Transcription error: \(error)")
            return .failed
        }
        // A take of nothing but fillers ends up empty here, like silence.
        // The send command goes first, so the pipeline (app rules included)
        // sees the text without it.
        let (spoken, send) = voiceCommands ? VoiceCommands.extractSend(recognized) : (recognized, false)
        let text = pipeline.process(spoken, target: job.target)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if send {
                // Only the send command: Return without a paste.
                let pressed = injector.pressReturn(target: job.target)
                if pressed { log?("Send command: Return pressed") }
                return .sentReturn(pressed: pressed)
            }
            log?("Recording rejected: empty transcription")
            return .notRecognized
        }

        log?("Transcription succeeded: chars=\(recognized.count)"
             + (text == recognized ? "" : " after rewrite=\(text.count)"))
        let outcome = injector.inject(text, target: job.target)
        log?("Inject outcome: \(outcome.rawValue)")
        if send && outcome == .pasted
            && injector.pressReturn(target: job.target, settle: Self.returnSettle) {
            log?("Send command: Return pressed")
        }
        // Only once the outcome is known: a dictation refused by a password field
        // must not end up on disk either.
        if outcome != .refusedSecure && job.saveHistory {
            do {
                try history.append(text)
            } catch {
                log?("Failed to save to history: \(error)")
            }
        }
        if outcome == .refusedSecure { return .outcome(outcome) }
        return .delivered(outcome, text: text, app: job.target?.name)
    }

    /// Pastes `text` into whatever is frontmost, off the main actor like a take's paste.
    func paste(_ text: String) -> InjectOutcome {
        let outcome = injector.inject(text, target: nil)
        log?("Paste last outcome: \(outcome.rawValue)")
        return outcome
    }

    /// A fresh recognition of kept audio, then the pipeline. The audio goes in
    /// second-sized buffers, as the microphone delivers it, so the streaming
    /// transcriber sees it as it did live.
    func retranscribe(_ samples: [Float], with transcriber: StreamingTranscriber,
                      target: FocusTarget?) async -> Retranscription {
        var i = 0
        while i < samples.count {
            await transcriber.append(Array(samples[i..<min(i + 16_000, samples.count)]))
            i += 16_000
        }
        let recognized: String
        do {
            recognized = try await transcriber.finish()
        } catch {
            log?("Re-transcription error: \(error)")
            return .failed
        }
        // The result is copied, not pasted, so a send command is just dropped.
        let spoken = voiceCommands ? VoiceCommands.extractSend(recognized).text : recognized
        let text = pipeline.process(spoken, target: target)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            log?("Re-transcription rejected: empty transcription")
            return .notRecognized
        }
        log?("Re-transcription succeeded: chars=\(text.count)")
        return .text(text)
    }
}
