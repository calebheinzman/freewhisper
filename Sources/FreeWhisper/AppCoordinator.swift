import AppKit
import Foundation
import FreeWhisperKit
import Observation

/// What the app is doing right now. The menu bar renders directly off this, so
/// the user can always tell whether we are recording — the single most
/// important trust property in a tool like this.
enum AppPhase: Equatable {
    case idle
    /// A meeting was detected and we're counting down before auto-recording.
    case meetingDetected(app: String, secondsRemaining: Int)
    /// Opening the audio streams. Can sit here a while on first run, waiting on
    /// the system audio permission prompt.
    case starting
    case recording(startedAt: Date)
    case processing(step: String)

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    /// Whether the Start/Stop button should read "Stop".
    var isActive: Bool {
        switch self {
        case .recording, .starting: true
        default: false
        }
    }
}

/// What detection does when a call starts.
enum DetectionMode: String, CaseIterable, Identifiable {
    case off, ask, record

    var id: Self { self }

    var title: String {
        switch self {
        case .off: "Do nothing"
        case .ask: "Ask before recording"
        case .record: "Record automatically"
        }
    }
}

/// Why a recording is running, which decides what ends it and whether it
/// survives being short.
enum RecordingOrigin: Equatable {
    /// The user pressed Start. Only the user stops it, and it is always kept.
    case manual
    /// The user clicked Record on the detection panel for this app's call.
    case acceptedPrompt(app: String)
    /// Detection started it with no prompt, under the auto-record setting.
    /// Deleted on stop if shorter than `AutoRecordPolicy.minimumKeptDuration`.
    case automatic(app: String)
    /// The user pressed Start while detection could see a call — either one
    /// already running, or one that began during the recording. Always kept,
    /// but it is plainly a recording *of that call*, so hanging up ends it.
    case manualDuringCall(app: String)

    /// Every path tied to a detected call ends with that call. Only a manual
    /// Start with no call in sight is left for the user to stop.
    var endsWithCall: Bool { self != .manual }

    var isAutomatic: Bool {
        if case .automatic = self { return true }
        return false
    }

    var app: String? {
        switch self {
        case .manual: nil
        case .acceptedPrompt(let app), .automatic(let app), .manualDuringCall(let app): app
        }
    }
}

@Observable
@MainActor
final class AppCoordinator {
    private(set) var phase: AppPhase = .idle
    private(set) var status = RecordingStatus()
    private(set) var lastError: String?
    private(set) var meetings: [MeetingMetadata] = []

    let permissions = PermissionsModel()
    let dictation = DictationController()
    let screenshots = ScreenshotController()
    let models = ModelSetupModel.shared
    let updates = UpdateModel()

    @ObservationIgnored private let store = MeetingStore.shared
    @ObservationIgnored private var session: RecordingSession?
    @ObservationIgnored private var statusTimer: Timer?
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private let watcher = MeetingWatcher()
    @ObservationIgnored private let prompt = MeetingPrompt()
    @ObservationIgnored private var countdownTimer: Timer?
    /// When the on-screen prompt gives up, or nil if it waits for an answer.
    @ObservationIgnored private var promptDeadline: Date?
    @ObservationIgnored private var pendingMeeting: DetectedMeeting?
    /// Meetings the user declined, so we don't re-prompt for the same call.
    @ObservationIgnored private var declinedMeetingKey: String?
    /// How the current recording began, or nil when nothing is recording.
    /// Observed, not just bookkeeping: the menu bar uses it to say why it is
    /// recording and what will end it.
    private(set) var recordingOrigin: RecordingOrigin?

    /// Master switch. Off means we never auto-start, never listen for meetings,
    /// and the menu bar says so plainly.
    var autoDetectEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoDetectEnabled, forKey: Self.autoDetectKey)
            syncWatcher()
        }
    }

    private static let autoDetectKey = SettingsKeys.autoDetect

    /// Record detected calls straight away instead of asking. Depends on
    /// detection, so turning it on turns detection on too — a switch that
    /// silently does nothing is worse than one that pulls its prerequisite in.
    var autoRecordEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoRecordEnabled, forKey: SettingsKeys.autoRecord)
            if autoRecordEnabled, !autoDetectEnabled { autoDetectEnabled = true }
            Log.detection.notice("auto-record \(self.autoRecordEnabled ? "on" : "off", privacy: .public)")
        }
    }

    /// Both switches as the one three-way choice Settings shows. Reading it
    /// never contradicts the menu bar's quick toggle: with detection off, the
    /// auto-record preference is kept but reported as `.off`, and turning
    /// detection back on picks it up again.
    var detectionMode: DetectionMode {
        get {
            guard autoDetectEnabled else { return .off }
            return autoRecordEnabled ? .record : .ask
        }
        set {
            switch newValue {
            case .off:
                autoDetectEnabled = false
            case .ask:
                autoRecordEnabled = false
                autoDetectEnabled = true
            case .record:
                autoRecordEnabled = true
            }
        }
    }

    /// Which speech model meetings use. Read here rather than passed in so
    /// the setting applies to auto-transcription as well as manual runs.
    var transcriptionModel: ModelCatalog.Model {
        ModelCatalog.transcriber(
            id: UserDefaults.standard.string(forKey: SettingsKeys.transcriptionModel),
            or: ModelCatalog.defaultTranscriber
        )
    }

    var autoTranscribe: Bool {
        UserDefaults.standard.bool(forKey: SettingsKeys.autoTranscribe)
    }

    /// How long the "record this call?" panel stays up before giving up. 0 means
    /// it waits until answered. Nothing here ever starts a recording on its own.
    var promptTimeout: Int {
        UserDefaults.standard.integer(forKey: SettingsKeys.autoStartCountdown)
    }

    /// Minutes of silence that end a recording, or 0 for never.
    var silenceStopMinutes: Int {
        UserDefaults.standard.integer(forKey: SettingsKeys.silenceStopMinutes)
    }

    /// Watches the current recording for a call that has gone quiet. Replaced
    /// at every start, so the setting in force is the one the recording began
    /// under and an earlier recording's silence never carries over.
    @ObservationIgnored private var silencePolicy = SilenceStopPolicy(timeout: 0)

    init() {
        SettingsKeys.registerDefaults()
        autoDetectEnabled = UserDefaults.standard.bool(forKey: Self.autoDetectKey)
        autoRecordEnabled = UserDefaults.standard.bool(forKey: SettingsKeys.autoRecord)
        // Quitting mid-recording would cut the meeting off, and mid-processing
        // would leave it untranscribed until the next launch noticed.
        updates.installBlocker = { [unowned self] in
            switch phase {
            case .recording, .starting: "Stop the recording before updating."
            case .processing: "Wait for the current transcription to finish before updating."
            case .idle, .meetingDetected: nil
            }
        }
    }

    func onAppear() async {
        await permissions.refresh()
        reloadMeetings()
        Log.app.info("""
            FreeWhisper ready; auto-detect=\(self.autoDetectEnabled, privacy: .public) \
            auto-record=\(self.autoRecordEnabled, privacy: .public)
            """)
    }

    @ObservationIgnored private var hasStarted = false

    /// Launch-time setup. Idempotent: the menu bar label's onAppear can fire
    /// more than once over the app's life.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        SettingsKeys.registerDefaults()
        // Before anything can ask whether a model is present: earlier builds put
        // the CoreML weights in ~/Documents, and this moves them without a
        // re-download.
        ModelStorage.migrateFromDocumentsIfNeeded()
        let recovered = store.repairInterruptedMeetings()
        dictation.start()
        screenshots.start(coordinator: self)
        observeDictationState()
        syncWatcher()

        // Fetch whatever the shipped configuration needs, then warm the
        // dictation model. Downloading here rather than on first use matters:
        // lazily, the first inference is the moment right after the user's
        // first real meeting, and a 600 MB download that fails offline would
        // lose them the transcript of a call they have already had.
        Task {
            await models.downloadDefaultsIfNeeded()

            // Only after the weights exist, and only for dictation, whose whole
            // value is that text appears the instant you stop talking.
            guard models.defaultsAreReady else { return }
            self.warmDictationModel()

            // A recording the app died in the middle of is finished as though
            // it had been stopped: the audio up to that moment is on disk and
            // was repaired above, so the user gets a transcript without having
            // to notice anything went wrong. Once only — repair has already
            // moved it off `.recording`, so a transcription that itself crashes
            // cannot turn this into a loop on every launch.
            if self.autoTranscribe, !recovered.isEmpty {
                Log.app.notice("transcribing \(recovered.count, privacy: .public) recovered recording(s)")
                for id in recovered {
                    await self.transcribeAndSummarize(meetingID: id)
                }
            }
        }

        observeActivation()
    }

    func warmDictationModel() {
        DictationWarmup.warm(dictation.model)
    }

    /// Granting a permission happens in System Settings, in another process, and
    /// macOS tells us nothing when it does. Coming back to FreeWhisper is the one
    /// moment we know something might have changed, so re-read everything then.
    ///
    /// This is also the only thing that revives the dictation chord: its event
    /// tap cannot be created without Accessibility, and without a re-arm here it
    /// stays dead until the app is relaunched, with nothing on screen saying why.
    private func observeActivation() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.permissions.refresh()
                self.dictation.rearmChordIfNeeded()
            }
        }
    }

    // MARK: Dictation

    @ObservationIgnored private let hud = DictationHUD()
    @ObservationIgnored private var hudTimer: Timer?

    /// The HUD is driven by polling rather than by observing `state` directly:
    /// the controller is updated from a global hotkey handler, and a 10 Hz poll
    /// is simpler than threading observation through an AppKit panel.
    private func observeDictationState() {
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.dictation.state == .idle {
                    self.hud.hide()
                } else {
                    self.hud.show(controller: self.dictation)
                }
            }
        }
        hudTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: Detection

    /// Apps to watch: the built-in list plus anything the user added via the
    /// `watchedApps` default (an array of bundle ID prefixes).
    private var watchedApps: [KnownApp] {
        let extra = (UserDefaults.standard.array(forKey: SettingsKeys.watchedApps) as? [String]) ?? []
        return KnownApps.defaults + extra.compactMap { bundleID in
            guard !KnownApps.defaults.contains(where: { bundleID.hasPrefix($0.bundleIDPrefix) }) else {
                return nil
            }
            return KnownApp(bundleIDPrefix: bundleID, kind: .other, displayName: bundleID)
        }
    }

    private func syncWatcher() {
        guard autoDetectEnabled else {
            watcher.stop()
            dismissPrompt()
            return
        }
        watcher.update(apps: watchedApps)
        watcher.start { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handle(event)
            }
        }
    }

    private func handle(_ event: MeetingDetector.Event) {
        switch event {
        case .meetingStarted(let meeting):
            // A call that starts while the user is already recording by hand
            // is almost certainly what they started recording for. Tie the
            // recording to it so hanging up ends it, instead of it running on
            // into whatever comes after.
            if phase.isActive, recordingOrigin == .manual {
                Log.detection.notice("""
                    \(meeting.displayName, privacy: .public) started during a manual \
                    recording; it now ends with the call
                    """)
                recordingOrigin = .manualDuringCall(app: meeting.app.displayName)
                return
            }
            if autoRecordEnabled {
                autoRecord(meeting)
            } else {
                askAbout(meeting)
            }
        case .meetingEnded(let meeting):
            dismissPrompt()
            // `declinedMeetingKey` is deliberately not cleared here. An app that
            // releases the mic for longer than `stopDelay` and then reacquires it
            // — which muting does on some clients — produces exactly this event
            // pair, and clearing here meant "won't be asked about again" was
            // never true in the one case it exists for. `present` clears it
            // instead, when a genuinely different call turns up.
            //
            // Only stop what the prompt started. If the user hit Start
            // themselves, it is not ours to end.
            if phase.isRecording, recordingOrigin?.endsWithCall == true {
                Log.detection.notice("\(meeting.displayName, privacy: .public) ended; stopping recording")
                stopRecording()
            }
        }
    }

    /// The auto-record path: no panel, no question. The call ending stops it,
    /// exactly as if the user had clicked Record on the prompt, and
    /// `stopRecording` throws it away if it turns out too short to be a meeting.
    private func autoRecord(_ meeting: DetectedMeeting) {
        guard !phase.isActive, session == nil, !isStarting else {
            Log.detection.info("not auto-recording \(meeting.displayName, privacy: .public): already recording")
            return
        }
        // A prompt left over from before the setting was turned on would now be
        // asking about a call that is already being recorded.
        dismissPrompt()
        Log.detection.notice("auto-recording \(meeting.displayName, privacy: .public)")
        startRecording(
            detectedApp: meeting.app.displayName,
            meetingKind: meeting.app.kind.rawValue,
            origin: .automatic(app: meeting.app.displayName)
        )
    }

    private func askAbout(_ meeting: DetectedMeeting) {
        switch MeetingPromptPolicy.decide(
            meetingKey: meeting.promptKey,
            countdownSeconds: promptTimeout,
            isRecordingOrStarting: phase.isActive,
            declinedKey: declinedMeetingKey,
            askingAboutKey: pendingMeeting?.promptKey
        ) {
        case .ignore(let reason):
            Log.detection.info("""
                not asking about \(meeting.displayName, privacy: .public): \
                \(reason.rawValue, privacy: .public)
                """)
        case .askUntilAnswered:
            present(meeting, deadline: nil)
        case .ask(let seconds):
            present(meeting, deadline: Date().addingTimeInterval(TimeInterval(seconds)))
        }
    }

    private func present(_ meeting: DetectedMeeting, deadline: Date?) {
        pendingMeeting = meeting
        promptDeadline = deadline
        // A different call than the one that was turned down: that "no" is spent.
        if declinedMeetingKey != meeting.promptKey { declinedMeetingKey = nil }

        let seconds = deadline.map { MeetingPromptPolicy.remainingSeconds(until: $0) } ?? 0
        phase = .meetingDetected(app: meeting.displayName, secondsRemaining: seconds)

        prompt.show(
            app: meeting.displayName,
            deadline: deadline,
            onRecord: { [weak self] in self?.acceptPendingMeeting() },
            onDismiss: { [weak self] in self?.declinePendingMeeting() }
        )

        guard deadline != nil else { return }
        startPromptTimer()
    }

    /// Ticks the label and enforces the deadline.
    ///
    /// The remaining time is derived from a `Date` rather than counted down in a
    /// variable: a `Timer` does not fire while the Mac is asleep, so a lid closed
    /// mid-prompt used to wake to a panel frozen at "3s" that never expired.
    private func startPromptTimer() {
        // Nothing should be able to leave two of these running, but an orphaned
        // 1 Hz timer here answers a question the user never saw.
        countdownTimer?.invalidate()

        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      case .meetingDetected(let app, _) = self.phase,
                      let deadline = self.promptDeadline else { return }
                let remaining = MeetingPromptPolicy.remainingSeconds(until: deadline)
                guard remaining > 0 else { return self.expirePrompt() }
                self.phase = .meetingDetected(app: app, secondsRemaining: remaining)
                self.prompt.update(secondsRemaining: remaining)
            }
        }
        countdownTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Ran out with nobody there. Take the panel away and record nothing — a
    /// question nobody answered is not a yes.
    ///
    /// Not remembered as a decline: "I wasn't at my desk" is not "no", so if the
    /// call is somehow re-detected the user gets asked again.
    private func expirePrompt() {
        if let meeting = pendingMeeting {
            Log.detection.notice("prompt for \(meeting.displayName, privacy: .public) expired unanswered")
        }
        dismissPrompt()
    }

    func acceptPendingMeeting() {
        guard let meeting = pendingMeeting else { return }
        dismissPrompt()
        startRecording(
            detectedApp: meeting.app.displayName,
            meetingKind: meeting.app.kind.rawValue,
            origin: .acceptedPrompt(app: meeting.app.displayName)
        )
    }

    func declinePendingMeeting() {
        if let meeting = pendingMeeting {
            declinedMeetingKey = meeting.promptKey
            Log.detection.notice("declined \(meeting.displayName, privacy: .public)")
        }
        dismissPrompt()
    }

    /// The one way the prompt comes down. Panel, timer, deadline and pending
    /// meeting go together so they cannot drift apart — every bug this area has
    /// had was one of the four outliving the others.
    private func dismissPrompt() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        promptDeadline = nil
        pendingMeeting = nil
        prompt.hide()
        if case .meetingDetected = phase { phase = .idle }
    }

    /// The meeting a screenshot should attach to.
    ///
    /// Non-nil only while genuinely recording — not while starting, not while
    /// a call has merely been detected — so a stray hotkey press can say so
    /// rather than writing a PNG into a meeting nobody will look at.
    var recordingMeeting: MeetingMetadata? {
        guard phase.isRecording else { return nil }
        return session?.metadata
    }

    func refreshPermissions() async {
        await permissions.refresh()
    }

    func reloadMeetings() {
        meetings = store.list()
    }

    // MARK: Recording

    func toggleRecording() {
        if phase.isActive {
            stopRecording()
        } else if autoDetectEnabled, let call = watcher.activeMeeting {
            // Start pressed mid-call: a recording of that call, which ends
            // with it — the same as if the prompt had been answered.
            dismissPrompt()
            startRecording(
                detectedApp: call.app.displayName,
                meetingKind: call.app.kind.rawValue,
                origin: .manualDuringCall(app: call.app.displayName)
            )
        } else {
            startRecording()
        }
    }

    func startRecording(
        detectedApp: String? = nil,
        meetingKind: String? = nil,
        origin: RecordingOrigin = .manual
    ) {
        guard session == nil, !isStarting else { return }
        recordingOrigin = origin
        lastError = nil
        isStarting = true
        phase = .starting

        // Starting must not run on the main actor. Creating the process tap
        // blocks until the user answers the audio-capture permission prompt, and
        // doing that inline freezes the whole menu bar panel behind the dialog.
        Task {
            do {
                let session = try await Task.detached(priority: .userInitiated) {
                    let session = try RecordingSession(
                        detectedApp: detectedApp,
                        meetingKind: meetingKind
                    )
                    try session.start()
                    return session
                }.value

                self.session = session
                self.isStarting = false
                self.silencePolicy = SilenceStopPolicy(timeout: TimeInterval(self.silenceStopMinutes * 60))
                self.phase = .recording(startedAt: session.metadata.startedAt)
                self.startStatusPolling()
            } catch {
                self.isStarting = false
                self.phase = .idle
                self.recordingOrigin = nil
                self.lastError = error.localizedDescription
                Log.app.error("could not start recording: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func stopRecording() {
        guard let session else { return }
        stopStatusPolling()

        let metadata = session.stop()
        let wasAutoStarted = recordingOrigin?.isAutomatic == true
        self.session = nil
        recordingOrigin = nil
        status = RecordingStatus()
        phase = .idle

        Log.app.info("recording finished: \(metadata.id, privacy: .public)")

        if wasAutoStarted, !AutoRecordPolicy.keeps(duration: metadata.duration) {
            discardShortRecording(metadata)
            return
        }

        reloadMeetings()

        if autoTranscribe {
            transcribeInBackground(meetingID: metadata.id)
        }
    }

    /// An auto-started recording too short to be a meeting: gone, audio and
    /// all, before anything spends a minute transcribing it.
    private func discardShortRecording(_ metadata: MeetingMetadata) {
        do {
            try store.delete(id: metadata.id)
            Log.app.notice("""
                discarded auto-recording \(metadata.id, privacy: .public): \
                \(Int(metadata.duration), privacy: .public)s is under the \
                \(Int(AutoRecordPolicy.minimumKeptDuration), privacy: .public)s minimum
                """)
        } catch {
            // Left on disk is the safe failure: it shows up in the list and the
            // user can delete it by hand.
            Log.app.error("""
                could not discard short auto-recording \(metadata.id, privacy: .public): \
                \(error.localizedDescription, privacy: .public)
                """)
        }
        reloadMeetings()
    }

    /// Transcribe after the call ends rather than during it. Whisper on a
    /// 600 MB model is not free, and running it live would compete with the
    /// meeting itself for CPU.
    private func transcribeInBackground(meetingID: String) {
        Task { await transcribeAndSummarize(meetingID: meetingID) }
    }

    private func transcribeAndSummarize(meetingID: String) async {
        // Never take the panel over from a recording that is under way — a
        // recovered meeting can be queued just as a new call starts.
        if case .idle = phase { phase = .processing(step: "Transcribing…") }
        let model = self.transcriptionModel

        let pipeline = TranscriptionPipeline(store: store)
        do {
            _ = try await pipeline.run(meetingID: meetingID, model: model) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard case .processing = self?.phase else { return }
                    self?.phase = .processing(step: Self.describe(progress))
                }
            }

            if LLMSettings.summarizationEnabled {
                // A summarization failure must not lose the transcript,
                // which is the part that took a meeting to produce.
                do {
                    _ = try await pipeline.summarize(meetingID: meetingID) { [weak self] step in
                        Task { @MainActor [weak self] in
                            guard case .processing = self?.phase else { return }
                            self?.phase = .processing(step: step)
                        }
                    }
                } catch {
                    self.lastError = "Transcript saved, but summarizing failed: \(error.localizedDescription)"
                    Log.llm.error("summarization failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            self.lastError = error.localizedDescription
            Log.transcription.error("auto-transcription failed: \(error.localizedDescription, privacy: .public)")
        }
        // Only clear the phase if nothing else has taken over — a new
        // recording may well have started while this was running.
        if case .processing = self.phase { self.phase = .idle }
        self.reloadMeetings()
    }

    private static func describe(_ progress: EngineProgress) -> String {
        switch progress {
        case .downloadingModel(let name, _): "Preparing \(name)…"
        case .loadingModel: "Loading model…"
        case .transcribing: "Transcribing…"
        case .diarizing: "Identifying speakers…"
        }
    }

    /// Polls rather than pushing: the capture callbacks run on real-time audio
    /// threads and must not be hopping to the main actor 20 times a second.
    private func startStatusPolling() {
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let session = self.session else { return }
                self.status = session.status()
                self.stopIfSilent()
            }
        }
        statusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// The backstop for a call ending in a way detection cannot see. Rides
    /// on the meter poll, which already reads both levels ten times a second.
    private func stopIfSilent() {
        guard phase.isRecording,
              silencePolicy.observe(micRMS: status.micRMS, systemRMS: status.systemRMS)
        else { return }
        Log.app.notice("""
            no sound for \(Int(self.silencePolicy.timeout), privacy: .public)s; \
            stopping recording
            """)
        stopRecording()
    }

    /// How long silence lasts before the current recording stops itself, or
    /// nil when nothing is recording or the setting is off.
    var silenceTimeout: TimeInterval? {
        guard phase.isRecording, silencePolicy.isEnabled else { return nil }
        return silencePolicy.timeout
    }

    private func stopStatusPolling() {
        statusTimer?.invalidate()
        statusTimer = nil
    }
}
