import AVFoundation
import Combine
import Foundation

struct VoicePlaybackEvidence: Equatable {
    var song: SongKey?
    var reference: YandexTrackReference?
    var position: Double?
    var generation = 0
    var revision = 0
    var playing = false
    var webState = "—"
    var snapshotSequence = 0
    var mediaPaused: Bool?
    var mediaIdentity: Int? = nil
    var userPaused = false
    var clockPosition: Double?
    var transport = 0
    var observation = "—"
    var confirmedMetadata = true

    var text: String {
        let id = reference.map { "\($0.albumID):\($0.trackID)" } ?? "—"
        let paused = mediaPaused.map { String($0) } ?? "unknown"
        return "track=\(id) position=\(position ?? -1) clock=\(clockPosition ?? -1) snapshot=\(snapshotSequence) mediaPaused=\(paused) media=\(mediaIdentity ?? 0) generation=\(generation) revision=\(revision) transport=\(transport) observation=\(observation) playing=\(playing) webkit=\(webState)"
    }

    func sameSource(as current: Self) -> Bool {
        song != nil && mediaIdentity != nil && generation == current.generation &&
            transport == current.transport && reference == current.reference &&
            song == current.song && mediaIdentity == current.mediaIdentity
    }

    static func continuityTarget(initial: Self?, confirmed: Self?, current: Self?, permitted: Bool) -> Self? {
        guard permitted, let current, !current.userPaused else { return nil }
        if current.playing, current.sameSource(as: current) { return current }
        for candidate in [confirmed, initial].compactMap({ $0 }) where candidate.playing && candidate.sameSource(as: current) {
            return candidate
        }
        return nil
    }
}

struct VoiceMusicPause {
    let before: VoicePlaybackEvidence
    let transport: Int

    func matches(_ now: VoicePlaybackEvidence, transport: Int) -> Bool {
        before.generation == now.generation && self.transport == transport &&
            before.reference == now.reference && before.song == now.song
    }
}

enum VoiceRecoveryOwnership: String {
    case ready, newVoiceTurn, staleRecovery, appInactive, trackEnded, queueNavigationPending
    case playerBusy, explicitUserPause, sourceChanged, transportChanged, mediaIdentityChanged, temporaryUncertainty

    var maySettle: Bool {
        self == .queueNavigationPending || self == .playerBusy || self == .temporaryUncertainty
    }

    static func check(target: VoicePlaybackEvidence, current: VoicePlaybackEvidence,
                      ownsRecovery: Bool, voiceBusy: Bool, appActive: Bool, ended: Bool,
                      queuePending: Bool, playerBusy: Bool) -> Self {
        if voiceBusy { return .newVoiceTurn }
        if !ownsRecovery { return .staleRecovery }
        if !appActive { return .appInactive }
        if current.userPaused { return .explicitUserPause }
        if ended { return .trackEnded }
        if current.transport != target.transport { return .transportChanged }
        if current.generation != target.generation { return .sourceChanged }
        if let song = current.song, song != target.song { return .sourceChanged }
        if let reference = current.reference, reference != target.reference { return .sourceChanged }
        if let identity = current.mediaIdentity, identity != target.mediaIdentity { return .mediaIdentityChanged }
        if queuePending { return .queueNavigationPending }
        if playerBusy { return .playerBusy }
        return target.sameSource(as: current) ? .ready : .temporaryUncertainty
    }
}

enum VoiceCommandOutcome: String {
    case accepted, pending, confirmed, unavailable, failed, cancelled
}

/// How +ONE speaks after a music action. `confirming` is the v10.5.x behaviour
/// that repeats every prepared line; `silentSuccess` executes an obvious,
/// successful music action without announcing it, and only speaks errors,
/// ambiguity, clarifications or content answers (§12).
enum VoiceResponsePolicy: Equatable {
    case confirming
    case silentSuccess

    /// True when this intent is an obvious music action whose success should be
    /// acknowledged by the action itself, not by speech.
    func successIsSilent(_ intent: VoiceIntent) -> Bool {
        guard self == .silentSuccess else { return false }
        switch intent {
        case .playMusic, .pause, .resume, .next, .previous, .like, .dislike, .playQuery:
            return true
        default:
            return false
        }
    }
}

// MARK: - Voice command routing
//
// The voice layer talks to the existing music controller only through the
// typed `MusicCommand` perimeter. The view supplies the routing object; the
// coordinator never runs raw JavaScript and never invents track ids.

@MainActor
protocol VoiceCommandRouting: MusicCommandHandling, AnyObject {
    /// Resolves a spoken track request against the official catalog,
    /// asynchronously, and reports whether the match is unambiguous.
    func resolveCatalog(_ query: String,
                        completion: @escaping (VoiceCatalogResolution) -> Void)
    func prepareSelection(_ selection: MusicSelection, stillCurrent: @escaping () -> Bool) async -> Int
    func installArtistSelection(_ label: String, tracks: [CatalogTrack]) -> Int
    func installAlbum(_ tracks: [CatalogTrack]) -> Int
    /// Temporarily quiets the music before the microphone opens, using the
    /// existing typed commands with the view's own safety guards. Returns a
    /// short label for the report.
    func beginVoiceDucking() -> String
    func beginVoiceDucking(turn: UUID) async -> String
    /// Restores the music after the answer, on error or on cancel. The view
    /// applies the resume guards; music is never self-started.
    func endVoiceDucking(allowResume: Bool)
    func endVoiceDucking(turn: UUID, allowResume: Bool, reason: String)
    func endVoiceDucking(turn: UUID, allowResume: Bool, reason: String, continuity: VoicePlaybackEvidence?)
    func observePlayback() -> VoicePlaybackEvidence?
    func outcome(for command: MusicCommand, before: VoicePlaybackEvidence?) -> VoiceCommandOutcome
    func abandon(_ command: MusicCommand, before: VoicePlaybackEvidence?)
}

extension VoiceCommandRouting {
    func prepareSelection(_ selection: MusicSelection, stillCurrent: @escaping () -> Bool) async -> Int { 0 }
    func installArtistSelection(_ label: String, tracks: [CatalogTrack]) -> Int { 0 }
    func installAlbum(_ tracks: [CatalogTrack]) -> Int { 0 }
    func beginVoiceDucking(turn: UUID) async -> String { beginVoiceDucking() }
    func endVoiceDucking(turn: UUID, allowResume: Bool, reason: String) {
        endVoiceDucking(allowResume: allowResume)
    }
    func endVoiceDucking(turn: UUID, allowResume: Bool, reason: String, continuity: VoicePlaybackEvidence?) {
        endVoiceDucking(turn: turn, allowResume: allowResume, reason: reason)
    }
    func abandon(_ command: MusicCommand, before: VoicePlaybackEvidence?) {}
}

/// A small class bridge the SwiftUI view fills with its own `perform`, catalog
/// search and ducking closures. Being a class it can be held weakly by the
/// coordinator without retaining a view copy.
@MainActor
final class VoiceCommandBridge: VoiceCommandRouting {
    var onCommand: ((MusicCommand) -> MusicCommandResult)?
    var onResolve: ((String, @escaping (VoiceCatalogResolution) -> Void) -> Void)?
    var onSelection: ((MusicSelection, @escaping () -> Bool) async -> Int)?
    var onAlbum: (([CatalogTrack]) -> Int)?
    func installAlbum(_ tracks: [CatalogTrack]) -> Int { onAlbum?(tracks) ?? 0 }
    var onArtistSelection: ((String, [CatalogTrack]) -> Int)?
    var onBeginDuck: (() -> String)?
    var onEndDuck: ((Bool) -> Void)?
    var onBeginTurnDuck: ((UUID) async -> String)?
    var onEndTurnDuck: ((UUID, Bool, String, VoicePlaybackEvidence?) -> Void)?
    var onObserve: (() -> VoicePlaybackEvidence)?
    var onOutcome: ((MusicCommand, VoicePlaybackEvidence?) -> VoiceCommandOutcome)?
    var onAbandon: ((MusicCommand, VoicePlaybackEvidence?) -> Void)?

    func perform(_ command: MusicCommand) -> MusicCommandResult {
        onCommand?(command) ?? .unavailable
    }

    func resolveCatalog(_ query: String,
                        completion: @escaping (VoiceCatalogResolution) -> Void) {
        guard let onResolve else { completion(.failed); return }
        onResolve(query, completion)
    }

    func beginVoiceDucking() -> String { onBeginDuck?() ?? "none" }
    func prepareSelection(_ selection: MusicSelection, stillCurrent: @escaping () -> Bool) async -> Int {
        await onSelection?(selection, stillCurrent) ?? 0
    }
    func installArtistSelection(_ label: String, tracks: [CatalogTrack]) -> Int {
        onArtistSelection?(label, tracks) ?? 0
    }

    func endVoiceDucking(allowResume: Bool) { onEndDuck?(allowResume) }
    func beginVoiceDucking(turn: UUID) async -> String {
        await onBeginTurnDuck?(turn) ?? beginVoiceDucking()
    }
    func endVoiceDucking(turn: UUID, allowResume: Bool, reason: String) {
        endVoiceDucking(turn: turn, allowResume: allowResume, reason: reason, continuity: nil)
    }
    func endVoiceDucking(turn: UUID, allowResume: Bool, reason: String, continuity: VoicePlaybackEvidence?) {
        if let onEndTurnDuck { onEndTurnDuck(turn, allowResume, reason, continuity) }
        else { endVoiceDucking(allowResume: allowResume) }
    }
    func observePlayback() -> VoicePlaybackEvidence? { onObserve?() }
    func outcome(for command: MusicCommand, before: VoicePlaybackEvidence?) -> VoiceCommandOutcome {
        onOutcome?(command, before) ?? .unavailable
    }
    func abandon(_ command: MusicCommand, before: VoicePlaybackEvidence?) { onAbandon?(command, before) }
}

// MARK: - Voice session coordinator
//
// The single owner of one voice turn. It is deliberately button-driven: the
// coordinator opens the microphone only on `start`, closes it on the first
// final result, and releases everything on finish/cancel/stop. It never keeps a
// running record of the person's speech, and it never reacts to its own
// synthesized output.
//
// Music ducking: `duckOthers` does not reliably attenuate the app's own music
// WebView, so +ONE uses a controlled temporary pause through the existing typed
// `MusicCommand`. The music is restored only when it was playing before, the
// person did not ask to keep it stopped, and the voice command did not itself
// change the transport. +ONE never self-starts music and never recreates the
// main music WebView.

@MainActor
enum VoiceState: Equatable {
    case idle
    case requestingPermission
    case listening
    case recognizing
    case finalizing
    case thinking
    case speaking
    case error(String)
    case cancelled

    /// Short, localized label for the Plusik area and accessibility.
    var label: String {
        switch self {
        case .idle: return "Плюсик отдыхает"
        case .requestingPermission: return "Нужно разрешение"
        case .listening: return "Слушаю"
        case .recognizing: return "Распознаю"
        case .finalizing: return "Завершаю фразу"
        case .thinking: return "Думаю"
        case .speaking: return "Говорю"
        case .error: return "Ошибка"
        case .cancelled: return "Отменено"
        }
    }

    var isBusy: Bool {
        switch self {
        case .idle, .error, .cancelled: return false
        default: return true
        }
    }
}

enum PartyCaptureState: String {
    case disabled, suspended, wakeStarting, wakeReady, followUp, failed

    var label: String {
        switch self {
        case .disabled: return "Режим вечеринки выключен"
        case .suspended: return "Ожидание приостановлено"
        case .wakeStarting: return "Подготавливаю локальное распознавание"
        case .wakeReady: return "Микрофон включён · слушаю имя"
        case .followUp: return "Микрофон включён · жду вопрос"
        case .failed: return "Ожидание имени недоступно · воспользуйся кнопкой"
        }
    }
}

/// Honest, copyable voice telemetry. It never stores the transcript.
struct VoiceDiagnostics: Equatable {
    var sessionID = "—"
    var events: [String] = []
    var partials = 0
    var finalReceived = false
    var endpoint = "—"
    var endedAudio = false
    var tapInstalled = false
    var recognitionStart = "—"
    var commandOutcome = "—"
    var synthesis = "—"
    var audioDuring = "—"
    var routeBefore = "—"
    var routeCapture = "—"
    var routeSpeech = "—"
    var restoreError = "none"
    var microphone = "—"
    var speechPermission = "—"
    var locale = "ru-RU"
    var localeAvailable = false
    var onDeviceAvailable = false
    var mode = "—"
    var engineRunning = false
    var recognitionTaskActive = false
    var sessionLifecycle = "—"
    var sessionRetainedAfterTurn = false
    var sampleRateBefore = 0
    var sampleRateDuring = 0
    var sampleRateAfter = 0
    var intent = "—"
    var parameters = "—"
    var recognitionMs: Int?
    var milestones: [String: Int] = [:]
    var timingOrigin: Double?
    var conversationID = "—"
    var commandMs = 0
    var answerMs = 0
    var lastError = "none"
    var musicBefore = "—"
    var musicAfter = "—"
    var ducking = "—"
    var route = "—"
    /// The character/profanity/initiative and the model that actually answered
    /// this cloud turn. Transcript-free, for the owner's diagnostics.
    var intelligence = "—"

    var text: String {
        [
            "+ONE v11.0.1 · голос",
            "voiceTurnID=\(sessionID) events=\(events.joined(separator: " → "))",
            "microphone=\(microphone)",
            "speech=\(speechPermission)",
            "locale=\(locale) available=\(localeAvailable)",
            "onDevice=\(onDeviceAvailable) mode=\(mode)",
            "captureEngineRunning=\(engineRunning) microphoneTapInstalled=\(tapInstalled) recognitionTaskActive=\(recognitionTaskActive)",
            "endAudio=\(endedAudio) endpoint=\(endpoint) partials=\(partials) final=\(finalReceived) recognitionStart=\(recognitionStart)",
            "intent=\(intent) parameters=\(parameters)",
            "recognitionMs=\(recognitionMs.map(String.init) ?? "—") commandMs=\(commandMs) answerMs=\(answerMs)",
            "conversationID=\(conversationID) " + milestones.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "),
            "error=\(lastError)",
            "musicBefore=\(musicBefore)",
            "musicAfter=\(musicAfter)",
            "ducking=\(ducking)",
            "intelligence=\(intelligence)",
            "command=\(commandOutcome) synthesis=\(synthesis) restoreError=\(restoreError)",
            "audioDuring=\(audioDuring)",
            "\(sessionLifecycle) sessionRetainedAfterTurn=\(sessionRetainedAfterTurn)",
            "sampleRateBefore=\(sampleRateBefore) sampleRateDuring=\(sampleRateDuring) sampleRateAfter=\(sampleRateAfter)",
            "routes before=\(routeBefore) capture=\(routeCapture) synthesis=\(routeSpeech) after=\(route)",
        ].joined(separator: "\n")
    }
}

struct VoiceEndpoint {
    /// BUG-006: the silence window was raised from 1.45 s and, more importantly,
    /// is no longer driven by raw audio energy alone. A natural pause between
    /// words is common speech and must not end the turn; only a pause after
    /// which neither audio nor recognized text moved closes it.
    var silence: TimeInterval = 2.6
    var noSpeech: TimeInterval = 5
    /// BUG-006: the absolute ceiling was raised so a longer, calmly-spoken
    /// command is not cut off mid-sentence. It remains a safety ceiling.
    var maximum: TimeInterval = 20
    var finalWait: TimeInterval = 2
    var poll: TimeInterval = 0.1
    var commandWait: TimeInterval = 18
    var lastSound: TimeInterval?
    /// The last moment recognized text changed. Counted together with
    /// `lastSound` so a quiet continuation keeps the turn open (BUG-006).
    var lastText: TimeInterval?
    var interactionLimit: TimeInterval = 55
    var retryLimit = 2

    /// The turn is still alive while *either* audio or recognized text moved
    /// recently. Raw energy alone would end early on a quiet phrase; text alone
    /// would end early on a loud but silent room, so both are considered.
    private func lastActivity() -> TimeInterval? {
        switch (lastSound, lastText) {
        case let (sound?, text?): return max(sound, text)
        case let (sound?, nil): return sound
        case let (nil, text?): return text
        default: return nil
        }
    }

    func reason(now: TimeInterval, since start: TimeInterval, hasText: Bool) -> String? {
        if now - start >= maximum { return "absolute-limit" }
        if let last = lastActivity(), hasText, now - last >= silence { return "silence" }
        if lastActivity() == nil, !hasText, now - start >= noSpeech { return "no-speech" }
        return nil
    }
}

@MainActor
final class VoiceSessionCoordinator: ObservableObject {
    @Published private(set) var partyCapture: PartyCaptureState = .disabled
    private var partyEnabled = false
    private var foreground = false
    private var wakeModule: WakeWordModule = .none
    private var wakeTask: Task<Void, Never>?
    private var wakeDeadline: Task<Void, Never>?
    private var wakeOwner: UUID?
    private var wakeMonitor: Task<Void, Never>?
    private var recoveryBudget = CaptureRecovery()
    private var health = VoiceHealth()
    private var speakingSince: Double?
    private var suppressHistory = false
    private var detailed = false
    private var albumChoices: [CatalogTrack] = []
    private var conversationExpiry: Task<Void, Never>?

    var activeVoiceLabel: String? {
        guard health.ttsEngine != nil else { return nil }
        return synthesis.displayLabel
    }

    var activeEngine: String { synthesis.engineLabel }
    var healthSnapshot: VoiceHealth {
        var report = health
        report.signal = speech.inputReading
        report.recognitionActive = speech.diagnostics.recognitionTaskActive
        report.recognitionMode = speech.diagnostics.mode
        report.voiceProcessing = speech.diagnostics.voiceProcessing
        report.voiceProcessingMode = speech.diagnostics.voiceProcessingMode
        report.voiceProcessingFallback = speech.diagnostics.voiceProcessingFallback
        report.contextHints = speech.diagnostics.contextHints
        if let last = report.signal?.lastUptime {
            report.recentBuffer = speech.diagnostics.tapInstalled && ProcessInfo.processInfo.systemUptime - last < 1
        }
        report.calibrationConfirmed = health.calibrationConfirmed ?? addressCheckCount
        report.contextTurns = conversation.turns.count
        return report
    }

    private func measureSpeech() {
        if let speakingSince {
            health.speechMilliseconds = Int((ProcessInfo.processInfo.systemUptime - speakingSince) * 1000)
            self.speakingSince = nil
        }
    }

    private func monitorWake(owner: UUID) {
        wakeMonitor?.cancel()
        guard speech.inputReading != nil else { return }
        let start = ProcessInfo.processInfo.systemUptime
        wakeMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.wakeOwner == owner,
                      let meter = self.speech.inputReading else { return }
                if meter.stalled(since: start, now: ProcessInfo.processInfo.systemUptime) {
                    self.wakeFailed(owner, reason: .noBuffers)
                    return
                }
            }
        }
    }
    private var nameDeadline: Double = 0
    private var wakeCandidate: UUID?
    private var addressedPartial: WakeSegment?
    private var candidateDeadline: Task<Void, Never>?
    private var earlyDucking: Task<Void, Never>?
    private var awaitingContinuation = false
    private var expectsShortReply = false
    /// P0-2: the person's own words for a free descriptive play request that a
    /// local catalog search could not resolve. It is spent on a single bounded
    /// recovery model call and then cleared, so a phrase never loops back into
    /// another recovery. Set only by the local `.playQuery` branch, never by a
    /// search the model itself suggested.
    private var localRecoveryPending: String?
    /// P0-2: whether the phrase that started the current model turn arrived while
    /// the bounded follow-up window was open. `handleWakeSegment` closes the
    /// window before `processPhrase` runs, so this captured flag — not a live
    /// `followUp.isActive` read — is the honest signal for widening the free
    /// follow-up menu to the music kinds. It is consumed once, at the top of
    /// `processPhrase`, so it never leaks into a later, unrelated turn.
    private var acceptedInFollowUpWindow = false
    private var pendingCatalogChoice: (options: [CatalogTrack], deadline: Double, repeated: Bool)?
    private var conversationID = UUID()
    private var eventOrigin: Double?
    @Published var diagnosticTimeline = DiagnosticTimeline() {
        didSet {
            guard let defaults = diagnosticDefaults else { return }
            if diagnosticTimeline.events.isEmpty {
                diagnosticTimeline.save(to: defaults)
            } else if diagnosticCheckpoint == nil {
                diagnosticCheckpoint = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled else { return }
                    self?.saveDiagnostics()
                }
            }
        }
    }
    private var addressBaseline: Int?
    var addressCheckCount: Int? {
        addressBaseline.map { max(0, diagnosticTimeline.counters.confirmed - $0) }
    }

    func beginFiveAddresses() {
        guard let session = diagnosticTimeline.session, session.endedAt == nil, addressBaseline == nil else { return }
        addressBaseline = diagnosticTimeline.counters.confirmed
        health.calibrationTarget = 5
        objectWillChange.send()
    }

    func finishAddressCheck() {
        health.calibrationConfirmed = addressCheckCount
        addressBaseline = nil
    }

    func resetAddressCheck() {
        addressBaseline = nil
        health.calibrationTarget = nil
        health.calibrationConfirmed = nil
    }

    private var diagnosticDefaults: UserDefaults?
    private var diagnosticCheckpoint: Task<Void, Never>?

    func loadDiagnostics(from defaults: UserDefaults) {
        guard diagnosticDefaults == nil else { return }
        diagnosticTimeline = .restore(from: defaults)
        diagnosticDefaults = defaults
    }

    func saveDiagnostics() {
        diagnosticCheckpoint?.cancel()
        diagnosticCheckpoint = nil
        if let diagnosticDefaults { diagnosticTimeline.save(to: diagnosticDefaults) }
    }
    var followUpSeconds = 10
    /// P2 (Build 33): the hard ceiling on the post-answer listening window.
    /// After Дмитрий finishes an answer +ONE keeps the microphone ready for at
    /// most this long; a reply that begins inside the window is waited out, and
    /// silence closes the follow-up and restores the music.
    static let followUpWindowSeconds: Double = 3.5

    /// The effective follow-up window: the person's own setting, capped by the
    /// 3.5 s ceiling and by whatever is left of the conversation. Pure so the
    /// rule is unit-tested without a device.
    static func followUpWindow(userSeconds: Int, remainingConversation: Double) -> Double {
        min(Double(userSeconds), followUpWindowSeconds, remainingConversation)
    }
    var disableParty: (() -> Void)?
    private var conversation = ConversationContext()
    private var followUp = ConversationWindow()
    private var conversationDeadline: Double = 0
    private var modelDeadline: Double = 0
    private var modelRequests = 0
    private var continueAfterAnswer = false
    private var wakeNotBefore: TimeInterval = 0
    var currentGameQuestion: (() -> EntertainmentEngine.Question?)?
    var entertainmentCommand: ((String, EntertainmentEngine.Question?) -> String?)?
    private var turnQuestion: EntertainmentEngine.Question?
    private var gamePresentation: EntertainmentEngine.Question?
    private var gameReadback = false
    private var gameListening = false
    var waitingForGameAnswer: Bool { gameListening && isCapturing }
    /// Whether the owner switched on the proactive host. Off by default, so an
    /// ordinary evening never speaks unprompted. Switching it off drops any
    /// waiting moment immediately.
    var hostEnabled = false {
        didSet {
            guard !hostEnabled else {
                // AI-002: switching the host on is itself a suitable moment to
                // arm the one bounded pause. Previously the host only armed
                // after a spoken turn, so a quiet evening of music alone never
                // got its suggestion. `armHostMoment` still requires foreground
                // and initiative and stays a single, cancellable wait.
                refreshHostClock()
                armHostMoment()
                return
            }
            stopHostClock()
            hostTimer?.cancel()
            hostPending = nil
        }
    }
    /// How long the host waits for a quiet pause before it may speak. Bounded
    /// and configurable so tests need not wait out the real delay. The UI derives
    /// it from the initiative level; 0 % disables the wait through
    /// `hostInitiativeActive`.
    var hostPauseSeconds: Double = 12
    /// Whether the initiative level allows an unprompted moment at all. Defaults
    /// to true so a host switched on by hand may still speak.
    var hostInitiativeActive = true
    /// Best-effort check for an active party game, injected by the UI layer.
    var localMemory: (() -> String)?
    var isGameActive: (() -> Bool)?
    /// AI-001: injected by the UI layer. It returns the compact evening snapshot
    /// (names, queue, tastes, game) the model receives as context before a turn.
    var companyContext: (() -> VoiceCompanyContext)?
    /// Opens the quiz for an accepted game offer; injected by the UI layer.
    var hostOpenGame: (() -> String?)?
    private var lastSubject = ""
    private var evening = EveningContext()
    /// P3: when the host last spoke and how much active-evening time has passed.
    /// The clock counts only live, foreground evening time, so an idle iPad never
    /// banks a missed suggestion.
    private var hostLastSpokenAt: Double?
    private var eveningActiveSeconds: Double = 0
    private var hostClock: Task<Void, Never>?
    /// P3 production cadence: the first suggestion after an hour of active
    /// evening, then a random 20–30 minutes after each spoken one. Tests lower
    /// `hostFirstDelaySeconds` to zero so they need not wait out an hour.
    var hostFirstDelaySeconds: Double = HostCadence.firstDelay
    var hostGapSeconds: Double = HostCadence.nextGap(roll: 0.5)
    private var hostDeclined = false
    private var hostPending: HostOffer?
    /// AI-003: rotates the local toast/joke reserve so a direct request never
    /// answers twice with the same sentence.
    private var hostLineIndex = 0
    /// A one-shot wait for a quiet pause after an answered turn. The host
    /// speaks only when this fires and no new turn began meanwhile, so an
    /// ordinary conversation is never interrupted.
    private var hostTimer: Task<Void, Never>?
    private var aiSettings: AISettings?
    private var aiHost: AIHost?
    private var cloudTurn: UUID?
    @Published private(set) var state: VoiceState = .idle {
        didSet { if oldValue != state { note(state.label) } }
    }
    @Published private(set) var recognizedText = ""
    @Published private(set) var answer = ""
    @Published private(set) var diagnostics = VoiceDiagnostics()
    private var recentDiagnostics: [VoiceDiagnostics] = []
    var report: String {
        ([diagnostics] + Array(recentDiagnostics.reversed())).map(\.text).joined(separator: "\n\n")
    }

    private let speech: SpeechRecognizing
    private let synthesis: SpeechSynthesizing
    private let audioSession: VoiceAudioSessionControlling
    private weak var router: VoiceCommandRouting?
    private var endpoint: VoiceEndpoint
    private let policy: VoiceResponsePolicy
    private var sessionID: UUID?
    private var duckTurn: UUID?
    private var originalMusic: VoicePlaybackEvidence?
    private var confirmedMusic: VoicePlaybackEvidence?
    private var recognitionID: UUID?
    private var timer: Task<Void, Never>?
    private var commandTask: Task<Void, Never>?
    private var interactionTimer: Task<Void, Never>?
    private var activeCommand: (MusicCommand, VoicePlaybackEvidence?)?
    private var attempts = 0
    private var listenAfterSpeech = false
    private var turnStart = Date()
    private var recognitionStarted: TimeInterval?
    private var commandStarted: Date?
    private(set) var playbackDeadline: Double?
    private func startPlaybackBudget() {
        if playbackDeadline == nil { playbackDeadline = ProcessInfo.processInfo.systemUptime + endpoint.commandWait }
    }
    private var beforeDucking: VoicePlaybackEvidence?
    private var audioOwned = false
    private var duckOwned = false
    private var keepMusicStopped = false
    private var resumeSafe = true
    /// True while the current intent is an obvious music action whose success
    /// must stay silent under the `silentSuccess` policy.
    private var silentSuccess = false

    init(
        speech: SpeechRecognizing, synthesis: SpeechSynthesizing,
        audioSession: VoiceAudioSessionControlling, endpoint: VoiceEndpoint = VoiceEndpoint(),
        policy: VoiceResponsePolicy = .confirming
    ) {
        self.speech = speech
        self.synthesis = synthesis
        self.audioSession = audioSession
        self.endpoint = endpoint
        self.policy = policy
        speech.setEngineCheckpoint { [weak self] in self?.audioCheckpoint($0) }
        speech.onTranscript = { [weak self] id, text, final in self?.receive(id, text: text, isFinal: final) }
        speech.onError = { [weak self] id, error in
            guard let self, id == self.recognitionID, self.isRecognizing else { return }
            self.failRecognition(error)
        }
        speech.onSound = { [weak self] id, instant in
            guard let self, id == self.recognitionID, self.isCapturing else { return }
            self.endpoint.lastSound = max(self.endpoint.lastSound ?? 0, instant)
        }
        synthesis.onStart = { [weak self] in
            guard let self, self.state == .speaking else { return }
            self.speakingSince = ProcessInfo.processInfo.systemUptime
            self.health.ttsEngine = self.synthesis.engineLabel
            if let apple = self.synthesis as? SpeechSynthesisService {
                self.health.systemVoice = apple.voice?.identifier.hasPrefix("com.apple.") == true ? apple.voice?.identifier : nil
            } else {
                self.health.systemVoice = nil
            }
            self.mark("synthesisStartedMs")
            self.diagnostics.synthesis = "started \(self.synthesis.voiceDescription)"
            self.diagnostics.routeSpeech = self.audioSession.routeReport
            self.note("synthesis-started")
        }
        synthesis.onFinish = { [weak self] in self?.finishSpeech(error: nil) }
        synthesis.onFailure = { [weak self] reason in self?.finishSpeech(error: reason) }
    }

    func attach(router: VoiceCommandRouting) { self.router = router }

    func attachAI(_ settings: AISettings) {
        guard aiSettings !== settings else { return }
        aiSettings = settings
        aiHost = AIHost(provider: settings.provider, validator: ActionValidator(maxSteps: 1))
        settings.onCredentialsChange = { [weak self] in
            guard let self, self.state == .thinking, self.cloudTurn != nil else { return }
            self.cancel()
        }
    }

    func setParty(enabled: Bool, foreground: Bool, module: WakeWordModule) {
        let wasEnabled = partyEnabled
        if enabled && !wasEnabled { recoveryBudget = CaptureRecovery() }
        let changed = partyEnabled != enabled || self.foreground != foreground || wakeModule != module
        partyEnabled = enabled
        self.foreground = foreground
        wakeModule = module
        guard changed else { return }
        if !enabled || !foreground {
            clearConversation()
            hostTimer?.cancel()
            hostPending = nil
            stopHostClock()
            suspendWake()
            if state.isBusy, wasEnabled {
                endTurn(reason: enabled ? "app-inactive" : "party-disabled", allowResume: !enabled)
            }
        } else {
            refreshHostClock()
            armHostMoment()
            scheduleWake()
        }
    }

    func partyInterruptionEnded() { scheduleWake() }

    private func clearConversation(_ reason: String = #function) {
        if !conversation.isEmpty { health.contextClearReason = reason }
        followUp.cancel()
        awaitingContinuation = false
        expectsShortReply = false
        pendingCatalogChoice = nil
        conversationExpiry?.cancel()
        albumChoices = []
        conversation.reset()
        conversation.currentTrack = nil
        conversationDeadline = 0
        modelDeadline = 0
        conversationID = UUID()
        modelRequests = 0
    }

    private func renewConversation(now: Double) {
        if now >= conversationDeadline {
            clearConversation("idle-timeout")
        }
        if now >= modelDeadline {
            modelDeadline = now + 120
            modelRequests = 0
        }
        conversationDeadline = now + 600
    }

    func dismissOffer() {
        hostTimer?.cancel()
        guard hostPending != nil else { return }
        hostPending = nil
        if !isCapturing { endTurn(reason: "offer-dismissed", allowResume: true, keepContext: true) }
    }

    func finishEvening() {
        hostEnabled = false
        partyEnabled = false
        suspendWake()
        endTurn(reason: "evening-ended", allowResume: true)
        clearConversation()
        recognizedText = ""
        answer = ""
        lastSubject = ""
        evening = EveningContext()
        hostLastSpokenAt = nil
        eveningActiveSeconds = 0
        stopHostClock()
        hostDeclined = false
        hostTimer?.cancel()
    }

    private func expireConversationAfterIdle() {
        conversationExpiry?.cancel()
        conversationExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled else { return }
            self?.clearConversation("idle-timeout")
        }
    }

    private func suspendWake() {
        candidateDeadline?.cancel()
        candidateDeadline = nil
        wakeCandidate = nil
        addressedPartial = nil
        wakeOwner = nil
        wakeMonitor?.cancel()
        wakeMonitor = nil
        wakeTask?.cancel()
        wakeTask = nil
        wakeDeadline?.cancel()
        wakeDeadline = nil
        speech.stopWake()
        nameDeadline = 0
        partyCapture = partyEnabled ? .suspended : .disabled
    }

    private func scheduleWake() {
        guard partyEnabled, foreground, wakeModule != .none, !state.isBusy, wakeOwner == nil else { return }
        let owner = UUID()
        wakeOwner = owner
        partyCapture = .wakeStarting
        wakeTask = Task { [weak self] in
            // Let TTS and its acoustic tail drain before installing the new
            // tap. Every new stream discards earlier partial results.
            let delay = max(0, (self?.wakeNotBefore ?? 0) - ProcessInfo.processInfo.systemUptime)
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self, self.wakeOwner == owner, !Task.isCancelled else { return }
            do {
                self.prepareMusicAudio()
                guard self.audioSession.ownsMusicSession else { throw SpeechRecognitionError.captureRouteMismatch }
                try self.audioSession.activateForVoice()
                try self.audioSession.validateCaptureRoute()
                var firstAddress: WakeSegment?
                try await self.speech.startWake(module: self.wakeModule, result: { [weak self] segment in
                    guard let self, self.wakeOwner == owner else { return }
                    if self.partyCapture == .wakeStarting {
                        if segment.text.count <= 600 && WakeWordGate.addressedCommand(segment.text) != nil {
                            firstAddress = segment
                        } else if segment.final, firstAddress?.final != true {
                            firstAddress = nil
                        }
                        return
                    }
                    guard self.partyCapture == .wakeReady || self.partyCapture == .followUp else { return }
                    self.handleWakeSegment(segment)
                }, failure: { [weak self] in self?.wakeFailed(owner, reason: .streamEnded) })
                guard self.wakeOwner == owner else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.awaitingContinuation, now < self.conversationDeadline {
                    self.awaitingContinuation = false
                    self.followUp.idleSeconds = Self.followUpWindow(userSeconds: self.followUpSeconds,
                                                                    remainingConversation: self.conversationDeadline - now)
                    self.followUp.open(.followUp, now: now)
                    self.partyCapture = .followUp
                    self.note("followUpReady expiresInMs=\(Int(self.followUp.idleSeconds * 1000))")
                    self.watchFollowUp(owner: owner)
                } else {
                    if now >= self.conversationDeadline { self.clearConversation() }
                    self.partyCapture = .wakeReady
                }
                self.health.afterSpeech = self.partyCapture == .followUp ? .followUp : .wake
                self.monitorWake(owner: owner)
                if let segment = firstAddress {
                    firstAddress = nil
                    self.handleWakeSegment(segment)
                }
            } catch {
                self.wakeFailed(owner)
            }
        }
    }

    private func wakeFailed(_ owner: UUID, reason: VoiceHealth.End = .startupError) {
        guard wakeOwner == owner else { return }
        diagnosticTimeline.record(.captureFailed)
        if wakeCandidate != nil { rollbackCandidate("wake-stream-failed") }
        suspendWake()
        health.lastEnd = reason
        guard partyEnabled, foreground, reason != .startupError, recoveryBudget.take() else {
            partyCapture = .failed
            health.afterSpeech = .failed
            note("wake-start-or-stream-failed")
            return
        }
        if reason == .noBuffers { health.stalledRestarts += 1 } else { health.streamRestarts += 1 }
        awaitingContinuation = followUp.isActive(now: ProcessInfo.processInfo.systemUptime)
        wakeNotBefore = ProcessInfo.processInfo.systemUptime + 0.7
        scheduleWake()
    }

    static func isAddressedFollowUp(_ phrase: String, expectsShortReply: Bool = false) -> Bool {
        let value = VoiceIntentParser.normalize(phrase)
        guard !VoiceIntentParser.containsQuotedCommand(in: phrase) else { return false }
        if LegacyMusicGain.requestsSystemVolume(phrase) { return true }
        if ["а еще", "а еще один", "почему", "нет другую", "нет не эту", "давай русскую", "давай другой",
            "повтори правила", "повтори вопрос", "повтори последний вопрос",
            "следующий вопрос", "пропусти вопрос", "заверши игру",
            "что нибудь повеселее", "расскажи еще", "а теперь музыку"].contains(value) { return true }
        if expectsShortReply && ["да", "нет", "первую", "вторую"].contains(value) { return true }
        let local = VoiceIntentParser.parse(phrase)
        switch local {
        case .finishConversation: return true
        default: break
        }
        if ["открой развлечения", "пауза", "продолжить", "продолжи", "продолжай", "стоп", "предыдущий трек", "следующая песня", "следующий трек", "следующую песню", "предыдущая песня",
            "поставь на паузу", "продолжай музыку", "что сейчас играет", "дальше", "нет дальше",
            "еще дальше", "а кто ее поет", "кто ее поет", "кто поет"].contains(value) { return true }
        if ["расскажи ", "поставь ", "включи ", "объясни ", "скажи ", "нет давай ", "а поставь ", "а включи ",
             "а что ты думаешь", "а кто это поет", "давай другой ", "давай другую ",
             "а теперь "].contains(where: value.hasPrefix) { return true }
        if EntertainmentEngine.requestedGame(value) != nil { return true }
        if ["какая ", "сколько ", "какие ", "а какая ", "а какие ", "а какой ", "а сколько ", "а где ", "а когда ", "а кто ", "а что ", "а как ", "а почему ", "а зачем "].contains(where: value.hasPrefix) { return true }
        return phrase.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") &&
            ["что ", "как ", "почему ", "зачем ", "кто ", "когда "].contains(where: value.hasPrefix)
    }

    /// A free continuation inside the bounded window that opens right after the
    /// host finished speaking. The person must not have to repeat Плюсик, so any
    /// substantial, meaningful reply is accepted — not only the templated
    /// phrases above. Aggressively conservative: noise, a quoted third-party
    /// command, a bare negation and single filler words are refused, and the
    /// caller only reaches this while `followUp.isActive`.
    static func acceptsFreeFollowUp(_ phrase: String, expectsShortReply: Bool = false) -> Bool {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !VoiceIntentParser.containsQuotedCommand(in: phrase) else { return false }
        let value = VoiceIntentParser.normalize(phrase)
        guard !value.isEmpty else { return false }
        if isAddressedFollowUp(phrase, expectsShortReply: expectsShortReply) { return true }
        if LegacyMusicGain.requestsSystemVolume(phrase) { return true }
        if VoiceIntentParser.parse(phrase) != .unknown { return true }
        // A one-word reply is only meaningful when a short answer is expected.
        let words = value.split(whereSeparator: \.isWhitespace)
        if words.count < 2 { return false }
        // A genuine request has at least one content word beyond filler.
        let filler: Set<String> = ["ну", "э", "эм", "вот", "это", "как", "так", "и", "а", "да", "ок", "окей", "ладно"]
        return words.contains { !filler.contains(String($0)) }
    }

    /// P0-2: inside the open follow-up window, a request spoken while a track is
    /// confirmed is likely a request to change the music ("а теперь пожёстче"),
    /// so the music menu is opened for it. This is decided structurally — the
    /// window is active and a track is confirmed — never by matching a hardcoded
    /// mood, genre or phrase list.
    static func opensMusicMenuForFreeFollowUp(windowActive: Bool, trackConfirmed: Bool) -> Bool {
        windowActive && trackConfirmed
    }

    private func watchFollowUp(owner: UUID) {
        wakeDeadline?.cancel()
        let delay = max(0, followUp.deadline - ProcessInfo.processInfo.systemUptime)
        wakeDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.wakeOwner == owner, self.wakeCandidate == nil else { return }
            self.note("followUpExpired conversationClosed=silence")
            self.followUp.cancel()
            self.expectsShortReply = false
            self.partyCapture = .wakeReady
            // An unanswered suggestion simply lapses.
            self.hostPending = nil
            // The pause after an unanswered answer is the natural moment for
            // the host's one optional suggestion.
            self.offerHostMoment()
        }
    }

    /// Arms the single bounded wait for a quiet pause. Called when an answered
    /// turn ends; cancelled by any new turn. When it fires in silence the host
    /// may make its suggestion. The wait is at least the quiet pause and at
    /// least the remaining active time until the P3 cadence is due, so the first
    /// suggestion really waits for an hour of evening and the next ones for the
    /// 20–30 minute gap. No polling and no model request.
    private func armHostMoment() {
        hostTimer?.cancel()
        guard hostEnabled, foreground, !hostDeclined, !state.isBusy, hostInitiativeActive else { return }
        let cadence = HostCadence.remaining(activeSeconds: eveningActiveSeconds,
                                            lastSpokenAt: hostLastSpokenAt,
                                            firstDelay: hostFirstDelaySeconds,
                                            gap: hostGapSeconds)
        let wait = max(hostPauseSeconds, cadence)
        hostTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self, !self.state.isBusy else { return }
            self.offerHostMoment()
        }
    }

    /// P3: counts active-evening seconds. It runs only while the host is on and
    /// the scene is in the foreground, so a backgrounded or idle iPad never
    /// banks a missed suggestion. One local timer, no model call.
    private func refreshHostClock() {
        guard hostEnabled, foreground, hostInitiativeActive else { stopHostClock(); return }
        guard hostClock == nil else { return }
        hostClock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, self.hostEnabled, self.foreground else { return }
                self.eveningActiveSeconds += 1
            }
        }
    }

    private func stopHostClock() {
        hostClock?.cancel()
        hostClock = nil
    }

    /// One local, bounded suggestion in a quiet moment. Off unless the owner
    /// switched the host on; never during a game and never after the person
    /// waved it away. It is offered only once the P3 cadence is due — after an
    /// hour of active evening, then every random 20–30 minutes. It speaks
    /// through the normal synthesis path and asks nothing of the model.
    /// Internal so tests can drive the moment without waiting for a real hour.
    func offerHostMoment() {
        guard hostEnabled, foreground, !hostDeclined, !state.isBusy, hostInitiativeActive else { return }
        guard HostCadence.due(activeSeconds: eveningActiveSeconds, lastSpokenAt: hostLastSpokenAt,
                              firstDelay: hostFirstDelaySeconds, gap: hostGapSeconds) else { return }
        guard isGameActive?() != true else { return }
        var context = evening
        context.musicPlaying = router?.observePlayback()?.playing ?? false
        guard let offer = ProactiveHost.offer(for: context,
                                              alreadyOffered: false,
                                              declined: hostDeclined,
                                              index: hostLineIndex) else { return }
        hostLastSpokenAt = eveningActiveSeconds
        hostGapSeconds = HostCadence.nextGap(roll: Double.random(in: 0...1))
        hostLineIndex += 1
        hostPending = offer
        suspendWake()
        let id = beginTurn()
        expectsShortReply = true
        continueAfterAnswer = partyEnabled
        state = .thinking
        note("host-offer-\(offer.kind.rawValue)")
        commandTask = Task { [weak self] in
            guard let self, self.sessionID == id, !Task.isCancelled else { return }
            await self.quietMusic()
            guard self.sessionID == id, !Task.isCancelled else { return }
            if self.isGameActive?() == true || !self.hostEnabled || !self.foreground || self.hostPending == nil {
                self.endTurn(reason: "offer-expired", allowResume: true, keepContext: true)
                return
            }
            self.speak(offer.line)
        }
    }

    private func mark(_ name: String) {
        guard let eventOrigin else { return }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - eventOrigin) * 1000)
        diagnostics.milestones[name] = elapsed
        if name == "duckStartedMs" { health.duckStartedMs = elapsed }
        let kind: DiagnosticTimeline.Kind?
        switch name {
        case "wakeCandidateDetectedMs": kind = .wakeCandidate
        case "wakeConfirmedMs": kind = .wakeConfirmed
        case "commandFinalizedMs": kind = .commandFinalized
        case "duckRequestedMs": kind = .duckRequested
        case "routingStartedMs": kind = .routed
        case "actionConfirmedMs": kind = .actionConfirmed
        case "synthesisStartedMs": kind = .synthesisStarted
        default: kind = nil
        }
        if let kind { diagnosticTimeline.record(kind, durationMs: elapsed) }
    }

    private func beginWakeCandidate(now: Double) {
        guard wakeCandidate == nil else { return }
        acceptedInFollowUpWindow = false
        let turn = beginTurn()
        health.commandSource = "wake"
        eventOrigin = now
        diagnostics.timingOrigin = now
        wakeCandidate = turn
        health.lastWindow = speech.inputReading?.window
        health.duckRequestMs = nil
        health.duckStartedMs = nil
        health.duckConfirmed = nil
        health.duckResultMs = nil
        diagnostics.conversationID = conversationID.uuidString
        refreshSpeechDiagnostics()
        mark("wakeCandidateDetectedMs")
        state = .listening
        wakeDeadline?.cancel()
        earlyDucking = Task { [weak self] in
            guard let self, self.sessionID == turn, !Task.isCancelled else { return }
            await self.quietMusic()
        }
        watchCandidate(turn: turn, seconds: 8)
    }

    private func watchCandidate(turn: UUID, seconds: Double) {
        candidateDeadline?.cancel()
        candidateDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.wakeCandidate == turn else { return }
            self.rollbackCandidate("wake-candidate-timeout")
        }
    }

    private func rollbackCandidate(_ reason: String) {
        guard wakeCandidate != nil else { return }
        health.rejections[reason, default: 0] += 1
        sessionID = nil
        wakeCandidate = nil
        addressedPartial = nil
        nameDeadline = 0
        earlyDucking?.cancel()
        earlyDucking = nil
        candidateDeadline?.cancel()
        interactionTimer?.cancel()
        state = .idle
        release(allowResume: true, reason: reason, preservingWake: true)
        note(reason)
        if reason == "wake-hypothesis-revised" { diagnosticTimeline.record(.wakeRevised) }
        if reason == "wake-candidate-timeout" { diagnosticTimeline.record(.wakeTimeout) }
        if let owner = wakeOwner, followUp.isActive(now: ProcessInfo.processInfo.systemUptime) {
            partyCapture = .followUp
            watchFollowUp(owner: owner)
        } else {
            followUp.cancel()
            partyCapture = .wakeReady
        }
    }

    static func recoverFinal(_ final: WakeSegment, from partial: WakeSegment?) -> Bool {
        guard final.final, let partial, !partial.final,
              let start = partial.start, let end = partial.end,
              let finalStart = final.start, let finalEnd = final.end,
              start.isFinite, end.isFinite, finalStart.isFinite, finalEnd.isFinite,
              abs(start - finalStart) <= 0.15, min(end, finalEnd) > max(start, finalStart),
              let command = WakeWordGate.addressedCommand(partial.text),
              VoiceIntentParser.normalize(command) == VoiceIntentParser.normalize(final.text),
              !VoiceIntentParser.containsQuotedCommand(in: final.text),
              isAddressedFollowUp(final.text) else { return false }
        switch IntentRouter.route(final.text) {
        case .local(.next), .local(.previous), .local(.pause), .local(.resume), .local(.nowPlaying): return true
        default: return false
        }
    }

    private func handleWakeSegment(_ segment: WakeSegment) {
        let text = segment.text
        if !segment.final { health.partialResults += 1 }
        let now = ProcessInfo.processInfo.systemUptime
        let addressed = WakeWordGate.addressedCommand(text)
        if !segment.final, addressed == nil, !VoiceIntentParser.containsQuotedCommand(in: text), WakeWordGate.probableName(text) {
            beginWakeCandidate(now: now)
            return
        }
        if !segment.final, addressed != nil { addressedPartial = segment }
        let revisedLocal = Self.recoverFinal(segment, from: addressedPartial)
        let namedContinuation = nameDeadline > now
        let followUpAllowed = followUp.isActive(now: now) ||
            (wakeCandidate != nil && followUp.isOpen && now < conversationDeadline)
        let quizReply = currentGameQuestion?() != nil &&
            ["ответ ", "правильный ответ ", "вариант "].contains { VoiceIntentParser.normalize(text).hasPrefix($0) }
        let choiceReply = pendingCatalogChoice.map { now < $0.deadline && Self.isChoiceReply(text, options: $0.options) } ?? false
        let continuation = quizReply || choiceReply || Self.isAddressedFollowUp(text, expectsShortReply: expectsShortReply)
        // P0-2: inside the bounded post-answer window the person should not have
        // to repeat the name or use a templated phrase. A final, substantial,
        // meaningful reply is accepted as a free continuation.
        let freeContinuation = segment.final && Self.acceptsFreeFollowUp(text, expectsShortReply: expectsShortReply)
        if segment.final, addressed == nil, WakeWordGate.probableName(text) {
            if wakeCandidate != nil { rollbackCandidate("split-name-unconfirmed") }
            return
        }
        let eligible = addressed != nil || revisedLocal || (namedContinuation && (!segment.final || continuation)) ||
            (followUpAllowed && (continuation || freeContinuation))
        guard eligible else {
            // A volatile hypothesis can omit the leading word on its next
            // revision. Wait for final confirmation or the bounded deadline.
            if segment.final && wakeCandidate != nil { rollbackCandidate("wake-hypothesis-revised") }
            return
        }
        beginWakeCandidate(now: now)
        guard segment.final, let turn = wakeCandidate else { return }
        addressedPartial = nil
        if addressed != nil || revisedLocal { mark("wakeConfirmedMs") }
        let phrase = addressed ?? text
        if phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if nameDeadline == 0 {
                nameDeadline = now + 5
                partyCapture = .followUp
                watchCandidate(turn: turn, seconds: 5)
            }
            return
        }
        let duck = earlyDucking
        earlyDucking = nil
        health.lastEnd = .finalResult
        mark("commandFinalizedMs")
        diagnostics.finalReceived = true
        suspendWake()
        renewConversation(now: now)
        expireConversationAfterIdle()
        diagnostics.conversationID = conversationID.uuidString
        if addressed == nil && !namedContinuation { note("followUpAccepted") }
        // P0-2: the window is cancelled on the next line, so remember that this
        // phrase arrived while it was still open. The model turn can then still
        // widen a free follow-up to the music kinds ("а теперь пожёстче").
        acceptedInFollowUpWindow = followUpAllowed
        followUp.cancel()
        state = .thinking
        commandStarted = Date()
        note("wake-addressed")
        commandTask = Task { [weak self] in
            guard let self, self.sessionID == turn else { return }
            await duck?.value
            guard self.sessionID == turn, !Task.isCancelled else { return }
            self.processPhrase(phrase)
        }
    }

    var musicAudioReport: String { audioSession.lifecycleReport }
    var captureEngineRunning: Bool { speech.diagnostics.engineRunning }

    func prepareMusicAudio() {
        // A voice turn in fallback mode owns its own configuration until release.
        guard !state.isBusy || audioSession.ownsMusicSession else { return }
        do { try audioSession.prepareMusicSession() }
        catch { note("prepare-music-error code=\((error as NSError).code) \(audioSession.lifecycleReport)") }
    }

    func endMusicAudio(reason: String) {
        if state.isBusy { endTurn(reason: reason, allowResume: false) }
        audioSession.endMusicSession(reason: reason)
        diagnostics.sessionLifecycle = audioSession.lifecycleReport
    }

    static func live(allowsNetworkRecognition: @escaping () -> Bool,
                     policy: VoiceResponsePolicy = .confirming,
                     processing: @escaping () -> MicrophoneProcessing = { .standard }) -> VoiceSessionCoordinator {
        VoiceSessionCoordinator(
            speech: SpeechRecognitionService(allowsNetworkRecognition: allowsNetworkRecognition,
                                             processing: processing),
            synthesis: SpeechSynthesisFactory.makeFromDefaults(),
            audioSession: SystemVoiceAudioSession(),
            policy: policy
        )
    }

    var isListening: Bool { state.isBusy }
    var isCapturing: Bool { state == .listening || state == .recognizing }
    var isRecognizing: Bool { isCapturing || state == .finalizing }
    var buttonLabel: String {
        state == .speaking ? "Перебить и слушать" : isCapturing ? "Завершить фразу" : (state.isBusy ? "Отменить голос" : "Слушать голос")
    }

    func toggle() {
        if state == .speaking {
            health.afterSpeech = .interrupted
            endTurn(reason: "barge-button", allowResume: true, keepContext: true)
            start()
        }
        else if isCapturing { stopListening() }
        else if state.isBusy { cancel() }
        else { start() }
    }

    private func beginTurn() -> UUID {
        health.commandSource = "local"
        eventOrigin = nil
        let id = UUID()
        sessionID = id
        turnQuestion = currentGameQuestion?()
        recognitionID = nil
        attempts = 0
        listenAfterSpeech = false
        activeCommand = nil
        if diagnostics.sessionID != "—" {
            recentDiagnostics.append(diagnostics)
            if recentDiagnostics.count > 6 { recentDiagnostics.removeFirst() }
        }
        diagnostics = VoiceDiagnostics()
        diagnostics.sessionID = id.uuidString
        diagnostics.musicBefore = audioSession.current.text
        diagnostics.routeBefore = audioSession.routeReport
        diagnostics.sessionLifecycle = audioSession.lifecycleReport
        diagnostics.sampleRateBefore = audioSession.sampleRate
        note("audioSessionBeforeTurn \(diagnostics.sessionLifecycle)")
        recognizedText = ""
        answer = ""
        turnStart = Date()
        recognitionStarted = nil
        commandStarted = nil
        playbackDeadline = nil
        beforeDucking = nil
        originalMusic = nil
        confirmedMusic = nil
        endpoint.lastSound = nil
        endpoint.lastText = nil
        audioOwned = false
        duckOwned = false
        keepMusicStopped = false
        resumeSafe = true
        silentSuccess = false
        continueAfterAnswer = false
        suppressHistory = false
        detailed = false
        interactionTimer?.cancel()
        interactionTimer = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(self.endpoint.interactionLimit))
            guard !Task.isCancelled, self.sessionID == id else { return }
            self.endTurn(reason: "interaction-timeout", allowResume: true)
            self.answer = "Время голосового хода истекло."
        }
        return id
    }

    func start() {
        guard !state.isBusy else { return }
        acceptedInFollowUpWindow = false
        hostTimer?.cancel()
        suspendWake()
        let now = ProcessInfo.processInfo.systemUptime
        renewConversation(now: now)
        expireConversationAfterIdle()
        let id = beginTurn()
        health.commandSource = "button"
        state = .requestingPermission
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.speech.prepare()
                guard self.sessionID == id else { return }
                await self.quietMusic()
                guard self.sessionID == id else { return }
                await self.capture(turn: id)
            } catch {
                guard self.sessionID == id else { return }
                self.failRecognition(error as? SpeechRecognitionError ?? .audioEngine)
            }
        }
    }

    func previewVoice(_ text: String = "Ну что, друзья, поставим что-нибудь из старого доброго?") {
        guard !state.isBusy else { return }
        suspendWake()
        clearConversation()
        let id = beginTurn()
        state = .thinking
        commandTask = Task { [weak self] in
            guard let self, self.sessionID == id else { return }
            await self.quietMusic()
            guard self.sessionID == id, !Task.isCancelled else { return }
            self.speak(text)
        }
    }

    func presentGameSpeech(_ text: String, question: EntertainmentEngine.Question?) {
        stopGameSpeech()
        guard !state.isBusy, foreground else { return }
        suspendWake()
        let id = beginTurn()
        gamePresentation = question
        gameReadback = true
        state = .thinking
        commandTask = Task { [weak self] in
            guard let self, self.sessionID == id, !Task.isCancelled else { return }
            await self.quietMusic()
            guard self.sessionID == id, !Task.isCancelled else { return }
            self.speak(text)
        }
    }

    func stopGameSpeech() {
        if gameReadback || gameListening || (state == .speaking && turnQuestion != nil) {
            endTurn(reason: "game-question-changed", allowResume: true)
            scheduleWake()
        }
    }

    private func capture(turn: UUID) async {
        guard sessionID == turn else { return }
        // On button interruption allow the synthesizer and speaker tail to drain.
        let remaining = wakeNotBefore - ProcessInfo.processInfo.systemUptime
        if remaining > 0 {
            try? await Task.sleep(for: .seconds(remaining))
            guard sessionID == turn, !Task.isCancelled else { return }
            if synthesis.isSpeaking {
                endTurn(reason: "tts-still-active", allowResume: true)
                return
            }
        }
        let captureID = UUID()
        attempts += 1
        recognitionID = captureID
        recognizedText = ""
        endpoint.lastSound = nil
        endpoint.lastText = nil
        diagnostics.endpoint = "—"
        diagnostics.partials = 0
        diagnostics.finalReceived = false
        state = .requestingPermission
        do {
            audioOwned = true
            audioCheckpoint("capture-activation:before")
            try audioSession.activateForVoice()
            audioCheckpoint("capture-activation:after")
            for step in 0...4 {
                guard sessionID == turn, recognitionID == captureID else { return }
                diagnostics.routeCapture = audioSession.routeReport
                do { try audioSession.validateCaptureRoute(); break }
                catch {
                    if step == 4 { throw error }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            diagnostics.audioDuring = audioSession.current.text
            diagnostics.sampleRateDuring = audioSession.sampleRate
            state = .listening
            recognitionStarted = ProcessInfo.processInfo.systemUptime
            diagnostics.recognitionStart = ISO8601DateFormatter().string(from: Date())
            note("capture-start attempt=\(attempts) id=\(captureID)")
            audioCheckpoint("engine-start:before")
            try speech.start(sessionID: captureID, requiresOnDevice: gameListening)
            health.afterSpeech = .listening
            audioCheckpoint("engine-start:after")
            refreshSpeechDiagnostics()
            if isCapturing { watchEndpoint(captureID) }
        } catch {
            guard sessionID == turn else { return }
            diagnostics.routeCapture = audioSession.routeReport
            note("capture-error code=\((error as NSError).code)")
            failRecognition(error as? SpeechRecognitionError ?? .audioEngine)
        }
    }

    func testVoice() {
        guard !state.isBusy else { return }
        suspendWake()
        let id = beginTurn()
        state = .thinking
        note("synthesis-test")
        Task { [weak self] in
            guard let self, self.sessionID == id else { return }
            await self.quietMusic()
            guard self.sessionID == id else { return }
            self.speak(VoiceLines.greeting)
        }
    }

    private func quietMusic() async {
        beforeDucking = router?.observePlayback()
        if !duckOwned { originalMusic = beforeDucking }
        guard let router, let id = sessionID else { return }
        duckTurn = id
        duckOwned = true
        mark("duckRequestedMs")
        if diagnostics.milestones["wakeCandidateDetectedMs"] != nil {
            health.duckRequestMs = diagnostics.milestones["duckRequestedMs"]
        }
        let mode = await router.beginVoiceDucking(turn: id)
        guard id == sessionID else { return }
        if let origin = eventOrigin, diagnostics.milestones["wakeCandidateDetectedMs"] != nil {
            health.duckResultMs = Int((ProcessInfo.processInfo.systemUptime - origin) * 1000)
            health.duckConfirmed = health.duckStartedMs != nil && mode.hasPrefix("duckingMode=ducking")
        }
        diagnostics.ducking = mode
        if let beforeDucking { note("media-before \(beforeDucking.text)") }
        guard !mode.hasPrefix("duckingMode=ducking"), beforeDucking?.playing == true else { return }
        for _ in 0..<12 {
            guard id == sessionID else { return }
            if router.observePlayback()?.playing == false {
                note("music-pause-observed")
                return
            }
            try? await Task.sleep(for: .milliseconds(75))
        }
        if id == sessionID { note("music-pause-unconfirmed") }
    }

    private func watchEndpoint(_ id: UUID) {
        timer?.cancel()
        timer = Task { [weak self] in
            while let self, self.recognitionID == id, self.isCapturing && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(self.endpoint.poll))
                guard !Task.isCancelled, self.recognitionID == id, self.isCapturing,
                      let started = self.recognitionStarted else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.speech.inputReading?.stalled(since: started, now: now) == true {
                    self.health.lastEnd = .noBuffers
                    self.speech.cancel()
                    self.recognitionID = nil
                    guard self.attempts == 1, self.recoveryBudget.take(), let turn = self.sessionID else {
                        self.endTurn(reason: "capture-stalled", allowResume: true)
                        return
                    }
                    self.health.stalledRestarts += 1
                    self.commandTask = Task { [weak self] in await self?.capture(turn: turn) }
                    return
                }
                var policy = self.endpoint
                if self.gameListening {
                    policy.noSpeech = 15
                    policy.maximum = 18
                }
                if let reason = policy.reason(now: now, since: started, hasText: !self.recognizedText.isEmpty) {
                    if self.gameListening && self.recognizedText.isEmpty {
                        self.endTurn(reason: "game-answer-timeout", allowResume: true)
                        return
                    }
                    self.finalizePhrase(reason)
                    return
                }
            }
        }
    }

    func stopListening() {
        if wakeCandidate != nil { cancel() }
        else { finalizePhrase("manual") }
    }

    private func finalizePhrase(_ reason: String) {
        guard isCapturing, let id = recognitionID else { return }
        diagnostics.endpoint = reason
        state = .finalizing
        timer?.cancel()
        speech.stop()
        refreshSpeechDiagnostics()
        guard state == .finalizing else { return }
        timer = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(self.endpoint.finalWait))
            guard !Task.isCancelled, self.recognitionID == id, self.state == .finalizing else { return }
            // A missing final is never turned into an executed partial: a
            // truncated phrase could run a command the person did not finish
            // (BUG-006 root cause is the silence window, fixed in VoiceEndpoint,
            // not a shortcut that guesses from a partial).
            self.health.lastEnd = .finalTimeout
            self.diagnostics.lastError = "final-timeout"
            self.note("final-timeout")
            self.speech.cancel()
            self.speak(self.recognizedText.isEmpty ? "Я не услышал фразу. Попробуй ещё раз." : "Фраза не завершилась. Повтори команду.")
        }
    }

    func cancel() {
        let preserve = !conversation.isEmpty
        endTurn(reason: "cancelled", allowResume: true, keepContext: preserve)
        if preserve { scheduleWake() }
    }

    func handleInterruption(reason: String = "interruption") {
        suspendWake()
        clearConversation()
        if reason == "system-interruption" { audioSession.invalidateActivation(reason: reason) }
        endTurn(reason: reason, allowResume: false)
    }

    func recordRouteChange(_ reason: String, abort: Bool, deviceChanged: Bool = false) {
        if deviceChanged {
            health.lastEnd = .routeChange
            audioSession.updateRouteExpectation()
            if wakeOwner != nil {
                if wakeCandidate != nil { rollbackCandidate("capture-route-changed") }
                suspendWake()
                clearConversation()
                scheduleWake()
            }
        }
        guard state.isBusy else { return }
        note("route-change=\(reason) \(audioSession.routeReport)")
        if abort { handleInterruption(reason: "route-disconnected") }
        else if isCapturing {
            do { try audioSession.validateCaptureRoute() }
            catch {
                endTurn(reason: "capture-route-mismatch", allowResume: false)
                answer = VoiceLines.routeUnavailable
            }
        }
    }

    private func endTurn(reason: String, allowResume: Bool, keepContext: Bool = false) {
        guard state.isBusy else { return }
        if wakeCandidate != nil { suspendWake() }
        earlyDucking?.cancel()
        earlyDucking = nil
        sessionID = nil
        recognitionID = nil
        interactionTimer?.cancel()
        timer?.cancel()
        commandTask?.cancel()
        aiHost?.cancel()
        cloudTurn = nil
        hostTimer?.cancel()
        if state == .speaking {
            wakeNotBefore = ProcessInfo.processInfo.systemUptime + 0.4
            measureSpeech()
            diagnosticTimeline.record(.synthesisCancelled)
        }
        if isRecognizing && reason != "capture-stalled" { health.lastEnd = .cancelled }
        gameReadback = false
        gameListening = false
        gamePresentation = nil
        if !keepContext { clearConversation(reason) }
        if let (command, before) = activeCommand { router?.abandon(command, before: before) }
        activeCommand = nil
        note(reason)
        diagnostics.commandOutcome = VoiceCommandOutcome.cancelled.rawValue
        if isRecognizing { speech.cancel() }
        synthesis.stop()
        release(allowResume: allowResume, reason: reason)
        recognizedText = ""
        state = allowResume ? .cancelled : .idle
        answer = allowResume ? VoiceLines.cancelled : ""
        if allowResume && !keepContext { scheduleWake() }
    }

    private func receive(_ id: UUID, text: String, isFinal: Bool) {
        guard id == recognitionID, isRecognizing else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        recognizedText = text
        refreshSpeechDiagnostics()
        if !isFinal {
            health.partialResults += 1
            diagnostics.partials += 1
            // BUG-006: any recognized text counts as activity, so a natural
            // pause between words does not close the turn while speech is still
            // being decoded.
            if !text.isEmpty { endpoint.lastText = ProcessInfo.processInfo.systemUptime }
            if isCapturing { state = .recognizing }
            return
        }
        timer?.cancel()
        recognitionID = nil
        diagnostics.finalReceived = true
        health.lastEnd = .finalResult
        note("capture-final attempt=\(attempts)")
        if diagnostics.endpoint == "—" { diagnostics.endpoint = "recognizer-final" }
        if let recognitionStarted {
            diagnostics.recognitionMs = Int((ProcessInfo.processInfo.systemUptime - recognitionStarted) * 1000)
        }
        state = .thinking
        commandStarted = Date()
        guard !text.isEmpty else {
            speak("Я не услышал фразу. Попробуй ещё раз.")
            return
        }
        let command = WakeWordGate.addressedCommand(text) ?? text
        processPhrase(command.isEmpty ? text : command)
    }

    var awaitingCatalogChoice: Bool { pendingCatalogChoice.map { ProcessInfo.processInfo.systemUptime < $0.deadline } ?? false }

    private func discardChoices() {
        pendingCatalogChoice = nil
        albumChoices = []
        expectsShortReply = false
        listenAfterSpeech = false
    }

    func manualSelection() {
        let pending = pendingCatalogChoice != nil || state == .thinking || activeCommand != nil || listenAfterSpeech || (isRecognizing && attempts > 1)
        discardChoices()
        if pending {
            endTurn(reason: "manual-selection", allowResume: false, keepContext: true)
            scheduleWake()
        }
    }

    private static func isChoiceReply(_ text: String, options: [CatalogTrack]) -> Bool {
        VoiceIntentParser.clarification(text, choices: options) != nil ||
            ["вот этот", "вот эту", "этот", "эту"].contains(VoiceIntentParser.normalize(text))
    }

    private func processPhrase(_ text: String) {
        mark("routingStartedMs")
        // P0-2: consume the follow-up-window flag captured when this phrase was
        // accepted. It is spent here so a later turn can never inherit it.
        let withinFollowUpWindow = acceptedInFollowUpWindow
        acceptedInFollowUpWindow = false
        detailed = ["подробно", "подробнее", "развернуто"].contains { VoiceIntentParser.normalize(text).contains($0) }
        if VoiceIntentParser.normalize(text) == "что ты обо мне помнишь", let localMemory {
            suppressHistory = true
            speak(localMemory())
            return
        }
        evening.record(person: text)
        if let offer = hostPending {
            let normalized = VoiceIntentParser.normalize(text)
            switch ProactiveHost.answer(to: normalized) {
            case .decline:
                hostDeclined = true
                hostPending = nil
                note("host-offer-declined")
                speak("Хорошо, больше не предлагаю.")
                return
            case .accept:
                hostPending = nil
                note("host-offer-accepted")
                if offer.kind == .game, let reply = hostOpenGame?() {
                    speak(reply)
                } else {
                    speak(offer.onAccept)
                }
                return
            case .dismiss:
                // The offer lapses, but the evening continues.
                hostPending = nil
            }
        }
        if gameListening, EntertainmentEngine.requestedGame(VoiceIntentParser.normalize(text)) == .quiz {
            gameListening = false
        }
        if gameListening {
            gameListening = false
            guard let expected = turnQuestion, expected == currentGameQuestion?() else {
                endTurn(reason: "game-question-changed", allowResume: true)
                return
            }
            if let reply = entertainmentCommand?(text, expected) {
                speak(reply)
            } else {
                speak("Не разобрал вариант. Можно выбрать ответ на экране.")
            }
            return
        }
        if let choice = pendingCatalogChoice {
            let options = choice.options
            let album = albumChoices
            discardChoices()
            let normalized = VoiceIntentParser.normalize(text)
            let intent = VoiceIntentParser.parse(text)
            if ProcessInfo.processInfo.systemUptime < choice.deadline,
               intent == .unknown || intent == .repeatPrompt,
               !VoiceIntentParser.containsQuotedCommand(in: text),
               normalized != "открой развлечения", EntertainmentEngine.requestedGame(normalized) == nil {
                let named = options.filter { VoiceIntentParser.normalize($0.title) == normalized }
                let ordinal = ["первый","первая","первую","1","один","вторая","второй","вторую","два","2","третья","третий","третью","три","3"]
                let number = normalized.hasPrefix("вариант ") ? String(normalized.dropFirst(8)) : normalized
                let selected = ordinal.contains(number) ? VoiceIntentParser.clarification(text, choices: options) :
                    (named.count == 1 ? named.first : nil)
                if let track = selected {
                    let rows = album.filter { $0.albumID == track.albumID }
                    if rows.isEmpty { play(track) }
                    else if let router, router.installAlbum(rows) > 0 { run(.playMusic) }
                    else { speak(VoiceLines.notFound) }
                    return
                }
                if intent == .repeatPrompt || ordinal.contains(number) || ["этот","эту","вот этот","вот эту"].contains(normalized) {
                    guard !choice.repeated else { speak("Выбор отменён."); return }
                    albumChoices = album
                    offerChoices(options, deadline: choice.deadline)
                    return
                }
            }
        }
        if LegacyMusicGain.requestsSystemVolume(text) {
            diagnosticTimeline.record(.localCommand)
            diagnostics.intent = "system-volume-guidance"
            continueAfterAnswer = partyEnabled
            speak("Громкость меняется кнопками iPad или ползунком плеера.")
            return
        }
        if let reply = entertainmentCommand?(text, turnQuestion) {
            diagnosticTimeline.record(.localCommand)
            continueAfterAnswer = partyEnabled
            speak(reply)
            return
        }
        if ["выключи режим вечеринки", "отключи режим вечеринки"].contains(VoiceIntentParser.normalize(text)) {
            endTurn(reason: "party-disabled-by-command", allowResume: true)
            disableParty?()
            return
        }
        // AI-003: a direct request for a toast or a joke is answered locally from
        // a varied reserve when no model is configured — a single canned line is
        // not acceptable. With a configured model the same request still flows to
        // it, so the answer stays fresh and in character.
        if let kind = HostMaterial.directRequest(VoiceIntentParser.normalize(text)),
           aiSettings?.configured != true {
            hostLineIndex += 1
            diagnosticTimeline.record(.localCommand)
            continueAfterAnswer = partyEnabled
            speak(HostMaterial.line(for: kind, index: hostLineIndex).onAccept)
            return
        }
        guard let aiHost, let settings = aiSettings else { run(VoiceIntentParser.parse(text)); return }
        let route = IntentRouter.route(text)
        if case let .local(intent) = route {
            diagnosticTimeline.record(.localCommand)
            if intent == .nowPlaying && partyEnabled {
                conversation.currentTrack = router?.observePlayback().flatMap { $0.confirmedMetadata ? $0.song : nil }.map { "\($0.artist), \($0.title)" }
                conversation.record(.person, text)
                continueAfterAnswer = true
            }
            // P0-2: a free description ("включи школьные дискотеки", "хиты
            // 2000-х") still starts as an ordinary local catalog search. Only if
            // that search finds nothing does it earn one recovery model call, so
            // no phrase/genre/year list has to be hardcoded and a real title is
            // still tried locally first.
            if case let .playQuery(query) = intent, IntentRouter.isDescriptivePlayQuery(query) {
                localRecoveryPending = query
            }
            run(intent)
            return
        }
        guard settings.configured else { speak("Сейчас могу помочь с местными командами и музыкой."); return }
        guard let id = sessionID, modelRequests < 6, ProcessInfo.processInfo.systemUptime < modelDeadline else {
            continueAfterAnswer = partyEnabled
            suppressHistory = true
            speak("Сделаем короткую паузу. Музыкальные команды доступны.")
            return
        }
        modelRequests += 1
        cloudTurn = id
        aiHost.allowsModel = true
        diagnostics.intelligence = "character=\(settings.personality.character.rawValue) profanity=\(settings.personality.profanity.rawValue) initiative=\(settings.personality.initiative) primary=\(PlusikModelCatalog.title(settings.model)) reserve=\(settings.fallbackModel.isEmpty ? "—" : PlusikModelCatalog.title(settings.fallbackModel))"
        let playingSong = router?.observePlayback()
        conversation.currentTrack = playingSong.flatMap { $0.confirmedMetadata ? $0.song : nil }.map { "\($0.artist), \($0.title)" }
        // AI-001: the model may act, not only answer, but the menu still follows
        // the route. A pure conversation, a contextual turn or an ambiguous
        // request keeps the dialogue-only set (answer/clarify/noAction): the
        // model must stay free to reply in plain text, and an ambiguous phrase is
        // answered with one clarifying question rather than a guessed action.
        // Only a music wish or a hard search widens the menu to the selection and
        // transport kinds, so a free or compound music request is understood. The
        // transport kinds are reachable from a wish answer because the handler
        // below executes `.startMusic/.pause/.resume/.next/.previous/.like/
        // .dislike`. Every returned step still crosses `ActionValidator`
        // (allow-list, single step, no empty/duplicate search) before it runs.
        var allowed: Set<AIActionKind> = [.answer, .clarify, .noAction]
        let normalized = VoiceIntentParser.normalize(text)
        // P0-2: a free follow-up inside the open window that arrives while music
        // is playing may reasonably be a request to change it ("а теперь
        // пожёстче"), so the music menu is opened there too. This is decided
        // structurally — window open, a track confirmed — never by matching a
        // hardcoded mood/phrase list.
        let freeMusicFollowUp = Self.opensMusicMenuForFreeFollowUp(
            windowActive: followUp.isActive(now: ProcessInfo.processInfo.systemUptime) || withinFollowUpWindow,
            trackConfirmed: playingSong?.confirmedMetadata == true)
        if route == .model(.musicWish) || freeMusicFollowUp
            || ["а теперь музыку", "нет не эту", "нет другую", "нет давай "].contains(where: normalized.hasPrefix) {
            allowed.formUnion([.musicSelection, .playQuery, .queueQuery,
                               .startMusic, .pause, .resume, .next, .previous, .like, .dislike])
        } else if route == .model(.hardSearch) || ["поставь ", "включи ", "добавь "].contains(where: normalized.hasPrefix) {
            allowed.formUnion([.playQuery, .queueQuery])
        }
        var promptContext = conversation
        if let company = companyContext?() {
            promptContext.companyNames = company.names
            promptContext.guestDetails = company.guestDetails
            promptContext.queuedArtists = company.queuedArtists
            promptContext.likedArtists = company.likedArtists
            promptContext.dislikedArtists = company.dislikedArtists
            promptContext.gameActive = company.gameActive
            if let override = company.overrideTrack { promptContext.currentTrack = override }
        }
        let continuation = ["а ", "у них ", "какая у них ", "расскажи подробнее", "подробнее"].contains(where: normalized.hasPrefix)
        if continuation && !lastSubject.isEmpty && !promptContext.turns.contains(where: { $0.text == lastSubject }) {
            promptContext.turns.insert(ConversationTurn(role: .person, text: lastSubject), at: 0)
        }
        let context = promptContext
        commandTask = Task { [weak self] in
            let outcome = await aiHost.handle(text, context: context, allowed: allowed)
            guard let self, self.sessionID == id, !Task.isCancelled else { return }
            defer { if self.cloudTurn == id { self.cloudTurn = nil } }
            await self.handleModelOutcome(outcome, phrase: text, continuing: continuation, restore: context)
        }
    }

    /// Runs one validated model outcome. Shared by the routed exchange and the
    /// single recovery call an unresolvable free play request may spend, so both
    /// paths execute identically and still cross every existing safety guard.
    /// `restore` is the conversation as it stood before this turn, used to undo a
    /// rejected reply exactly as the routed path always did.
    private func handleModelOutcome(_ outcome: AIHostOutcome, phrase text: String,
                                    continuing continuation: Bool,
                                    restore: ConversationContext) async {
        guard let id = sessionID else { return }
        self.diagnostics.commandMs = self.commandStarted.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        switch outcome {
            case let .model(response, plan, _):
                self.health.responseFormat = response.format
                self.diagnosticTimeline.record(.modelResponse, durationMs: response.latencyMilliseconds)
                self.diagnostics.milestones["providerLatencyMs"] = response.latencyMilliseconds
                self.note("ai model=\(response.modelID) latencyMs=\(response.latencyMilliseconds) \(response.usage.report)")
                guard plan.count == 1, let action = plan.first else { self.speak(VoiceLines.unknown); return }
                self.conversation.record(.person, text)
                switch action {
                case let .answer(value), let .clarify(value):
                    self.continueAfterAnswer = true
                    self.expectsShortReply = action.kind == .clarify || value.hasSuffix("?")
                    let reply = SpokenReply.clean(value, brief: !self.detailed)
                    if !continuation && reply != SpokenReply.retry { self.lastSubject = String(text.prefix(140)) }
                    self.suppressHistory = true
                    if reply == SpokenReply.retry {
                        self.conversation = restore
                    } else {
                        self.conversation.record(.plusik, reply)
                    }
                    self.speak(reply)
                case let .playQuery(query): self.run(.playQuery(query))
                case let .musicSelection(selection):
                    self.startPlaybackBudget()
                    let count = await self.router?.prepareSelection(selection, stillCurrent: { [weak self] in
                        self?.sessionID == id && self?.cloudTurn == id
                    }) ?? 0
                    guard self.sessionID == id, !Task.isCancelled else { return }
                    self.cloudTurn = nil
                    if count > 0 {
                        self.run(.playMusic)
                    } else {
                        self.continueAfterAnswer = true
                        self.speak(count < 0 ? "Каталог не ответил. Попробуй ещё раз." : "Не нашёл подходящих записей. Уточни, что поставить.")
                    }
                case let .queueQuery(query):
                    self.router?.resolveCatalog(query) { [weak self] result in
                        guard let self, self.sessionID == id else { return }
                        guard case let .resolved(track) = result, let router = self.router,
                              case .accepted = router.perform(.enqueue(track)) else {
                            self.continueAfterAnswer = true
                            self.speak("Уточни название песни и исполнителя.")
                            return
                        }
                        self.finishSilently()
                    }
                // AI-001: the model may now pick a transport action from the real
                // menu (a free "сделай повеселее / останови это / верни" phrase),
                // not only answer/clarify. Each runs through the same typed
                // `VoiceIntent` path the local command uses, so its own safety
                // guards and honest confirmations still apply.
                case .startMusic: self.run(.playMusic)
                case .pause: self.run(.pause)
                case .resume: self.run(.resume)
                case .next: self.run(.next)
                case .previous: self.run(.previous)
                case .like: self.run(.like)
                case .dislike: self.run(.dislike)
                default: self.finishSilently()
                }
            case let .fallback(reason, _, _):
                let event: DiagnosticTimeline.Kind
                switch reason {
                case "empty-response": event = .modelEmpty
                case "malformed-json": event = .modelMalformed
                case "invalid-json-syntax": event = .modelBadSyntax
                case "encoded-action": event = .modelEncodedAction
                case "truncated-response": event = .modelTruncated
                case "invalid-response": event = .modelSchemaRejected
                case "transport", "timeout": event = .modelNetworkFailure
                default: event = .modelFailure
                }
                self.health.modelIssue = event
                switch reason {
                case "unsupported-action", "authorization", "quota-exceeded", "rate-limited", "content-filtered", "model-unavailable":
                    self.health.lastFailureClass = reason
                default: self.health.lastFailureClass = event.rawValue
                }
                self.suppressHistory = true
                self.diagnosticTimeline.record(event)
                self.note("ai-failure=\(reason)")
                self.continueAfterAnswer = !self.conversation.isEmpty
                self.speak(SpokenReply.retry)
            case .rejected:
                self.health.modelIssue = .modelRejected
                self.suppressHistory = true
                self.diagnosticTimeline.record(.modelRejected)
                self.continueAfterAnswer = true
                self.speak("Уточни, пожалуйста, что ты хочешь.")
            case .cancelled: return
            case let .local(intent, _, _): self.run(intent)
        }
    }

    private func run(_ intent: VoiceIntent) {
        diagnostics.intent = intent.name
        silentSuccess = policy.successIsSilent(intent)
        switch intent {
        case .unknown: askAgain(VoiceLines.unknown, reason: "unknown-command")
        case .repeatPrompt: askAgain("Слушаю. Повтори команду.", reason: "repeat-request")
        case .finishConversation:
            diagnosticTimeline.record(.explicitClose)
            endTurn(reason: "conversation-finished", allowResume: true)
        case .greeting: speak(VoiceLines.greeting)
        case .playMusic: execute(.startFlow, response: VoiceLines.playingMusic, startsMusic: true)
        case .pause:
            keepMusicStopped = true
            execute(.pause, response: VoiceLines.paused)
        case .resume: execute(.resume, response: VoiceLines.resumed, startsMusic: true)
        case .next: execute(.next, response: VoiceLines.next, startsMusic: true)
        case .previous: execute(.previous, response: VoiceLines.previous, startsMusic: true)
        case .nowPlaying: speak(describeNowPlaying())
        case .like: execute(.like, response: VoiceLines.liked)
        case .dislike: execute(.dislike, response: VoiceLines.disliked)
        case .openKaraoke: execute(.screen(.karaoke), response: VoiceLines.karaoke)
        case .backToMusic: execute(.screen(.music), response: VoiceLines.backToMusic)
        case let .wave(owner):
            switch owner {
            case .yandexCompany:
                execute(.waveCompany, response: VoiceLines.waveCompany, startsMusic: true)
            case .yandexPersonal:
                execute(.wavePersonal, response: VoiceLines.wavePersonal, startsMusic: true)
            default:
                execute(.waveByTrack, response: VoiceLines.waveByTrack, startsMusic: true)
            }
        case let .waveEra(spoken):
            if let query = EraWave.query(for: spoken) {
                execute(.waveEra(query), response: VoiceLines.waveEra, startsMusic: true)
            } else {
                speak(VoiceLines.notFound)
            }
        case .leaveWave: execute(.leaveWave, response: VoiceLines.waveReturn)
        case let .playQuery(query):
            diagnostics.parameters = "catalog-query"
            diagnostics.commandOutcome = VoiceCommandOutcome.pending.rawValue
            guard let router, let id = sessionID else { speak(VoiceLines.notFound); return }
            startPlaybackBudget()
            let budget = endpoint.commandWait
            commandTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(budget))
                guard !Task.isCancelled, let self, self.sessionID == id, self.state == .thinking else { return }
                self.diagnostics.commandOutcome = VoiceCommandOutcome.failed.rawValue
                self.speak("Каталог не ответил. Попробуй ещё раз.")
            }
            router.resolveCatalog(query) { [weak self] result in
                guard let self, id == self.sessionID, self.state == .thinking else { return }
                self.commandTask?.cancel()
                // The local search finished, so its recovery token is spent
                // whether or not a track was found — it can never leak into a
                // later, unrelated search.
                let recovery = self.localRecoveryPending
                self.localRecoveryPending = nil
                if case let .resolved(track) = result {
                    self.play(track)
                } else {
                    self.diagnostics.commandOutcome = VoiceCommandOutcome.failed.rawValue
                    switch result {
                    case let .artistSelection(label, tracks):
                        if router.installArtistSelection(label, tracks: tracks) > 0 { self.run(.playMusic) }
                        else { self.speak(VoiceLines.notFound) }
                    case let .albumOptions(rows):
                        var seen = Set<UInt64>()
                        self.albumChoices = rows
                        self.offerChoices(Array(rows.filter { seen.insert($0.albumID).inserted }.prefix(3)))
                    case let .choices(options):
                        self.albumChoices = []
                        self.offerChoices(options)
                    case .ambiguous:
                        if !self.startLocalRecovery(query, pending: recovery) { self.speak(VoiceLines.ambiguous) }
                    case .failed: self.speak("Каталог недоступен. Попробуй ещё раз.")
                    default:
                        if !self.startLocalRecovery(query, pending: recovery) { self.speak(VoiceLines.notFound) }
                    }
                }
            }
        }
    }

    /// P0-2: one bounded recovery exchange. The person's free description reached
    /// a local search that found nothing, so it is retried once through the
    /// semantic (model) path before +ONE admits it cannot help. `pending` is the
    /// token captured when that search began; it is accepted only for the exact
    /// same query, so a stale token can never power an unrelated recovery.
    /// Returns false when no recovery is possible (no token, no host, budget
    /// spent or the model not configured), so the caller keeps its honest local
    /// message.
    private func startLocalRecovery(_ query: String, pending: String?) -> Bool {
        guard let pending, pending == query,
              let aiHost, let settings = aiSettings, settings.configured,
              let id = sessionID, modelRequests < 6,
              ProcessInfo.processInfo.systemUptime < modelDeadline else { return false }
        modelRequests += 1
        cloudTurn = id
        aiHost.allowsModel = true
        diagnostics.parameters = "catalog-recovery"
        diagnostics.intelligence = "character=\(settings.personality.character.rawValue) profanity=\(settings.personality.profanity.rawValue) initiative=\(settings.personality.initiative) primary=\(PlusikModelCatalog.title(settings.model)) reserve=\(settings.fallbackModel.isEmpty ? "—" : PlusikModelCatalog.title(settings.fallbackModel))"
        conversation.currentTrack = router?.observePlayback().flatMap { $0.confirmedMetadata ? $0.song : nil }.map { "\($0.artist), \($0.title)" }
        var promptContext = conversation
        if let company = companyContext?() {
            promptContext.companyNames = company.names
            promptContext.guestDetails = company.guestDetails
            promptContext.queuedArtists = company.queuedArtists
            promptContext.likedArtists = company.likedArtists
            promptContext.dislikedArtists = company.dislikedArtists
            promptContext.gameActive = company.gameActive
            if let override = company.overrideTrack { promptContext.currentTrack = override }
        }
        let context = promptContext
        let allowed: Set<AIActionKind> = [.musicSelection, .playQuery,
                                          .answer, .clarify, .noAction]
        commandTask = Task { [weak self] in
            let outcome = await aiHost.handle(query, context: context, allowed: allowed, forceModel: true)
            guard let self, self.sessionID == id, !Task.isCancelled else { return }
            defer { if self.cloudTurn == id { self.cloudTurn = nil } }
            await self.handleModelOutcome(outcome, phrase: query, continuing: false, restore: context)
        }
        return true
    }

    private func play(_ track: CatalogTrack) {
        guard let reference = track.reference else { speak(VoiceLines.notFound); return }
        silentSuccess = policy.successIsSilent(.playQuery(""))
        execute(.playReference(reference), response: "Ставлю \(track.artist), \(track.title)", startsMusic: true)
    }

    private func offerChoices(_ options: [CatalogTrack], deadline: Double? = nil) {
        pendingCatalogChoice = (options, deadline ?? (ProcessInfo.processInfo.systemUptime + Double(followUpSeconds) + 45), deadline != nil)
        let labels = options.enumerated().map { index, track in
            let sharedLabel = options.contains {
                $0.trackID != track.trackID && $0.artist == track.artist && $0.title == track.title
            }
            let edition = sharedLabel ? ", альбом \(track.albumID)" : ""
            return "\(index + 1). \(track.artist) — \(track.title)\(edition)"
        }
        let prompt = albumChoices.isEmpty ? "Есть несколько вариантов. \(labels.joined(separator: ". ")). Назови номер." :
            "С какого альбома начать? Назови номер по песне. \(labels.joined(separator: ". "))."
        if partyEnabled {
            continueAfterAnswer = true
            expectsShortReply = true
            speak(prompt)
        } else {
            askAgain(prompt, reason: "catalog-choices")
        }
    }

    private func askAgain(_ text: String, reason: String) {
        listenAfterSpeech = attempts <= endpoint.retryLimit
        note("retry attempt=\(attempts) reason=\(reason) allowed=\(listenAfterSpeech)")
        speak(listenAfterSpeech ? text : "Не получилось понять команду. Голосовой ход завершён.")
    }

    private func execute(_ command: MusicCommand, response: String, startsMusic: Bool = false) {
        guard let router, let id = sessionID else {
            diagnostics.commandOutcome = VoiceCommandOutcome.unavailable.rawValue
            speak("Команда сейчас недоступна.")
            return
        }
        if startsMusic, !audioSession.ownsMusicSession,
           !diagnostics.ducking.hasPrefix("duckingMode=ducking"), !restoreAudio(reactivate: true) {
            diagnostics.commandOutcome = VoiceCommandOutcome.failed.rawValue
            speak("Не получилось восстановить звуковую сессию.")
            return
        }
        startPlaybackBudget()
        let before = router.observePlayback()
        let result = router.perform(command)
        switch result {
        case .accepted: diagnostics.commandOutcome = VoiceCommandOutcome.accepted.rawValue
        case .pending, .searching: diagnostics.commandOutcome = VoiceCommandOutcome.pending.rawValue
        default:
            diagnostics.commandOutcome = VoiceCommandOutcome.unavailable.rawValue
            speak("Команда сейчас недоступна.")
            return
        }
        note("command-\(diagnostics.commandOutcome)")
        activeCommand = (command, before)
        commandTask = Task { [weak self, weak router] in
            guard let self, let router else { return }
            let deadline = self.playbackDeadline ?? (ProcessInfo.processInfo.systemUptime + self.endpoint.commandWait)
            var verdict = router.outcome(for: command, before: before)
            while verdict == .pending || verdict == .accepted {
                guard self.sessionID == id, !Task.isCancelled else { return }
                if ProcessInfo.processInfo.systemUptime >= deadline { verdict = .failed; break }
                try? await Task.sleep(for: .milliseconds(125))
                verdict = router.outcome(for: command, before: before)
            }
            guard self.sessionID == id, !Task.isCancelled else { return }
            self.diagnostics.commandOutcome = verdict.rawValue
            if let started = self.commandStarted {
                self.diagnostics.commandMs = Int(Date().timeIntervalSince(started) * 1000)
            }
            self.activeCommand = nil
            if verdict == .confirmed {
                self.mark("actionConfirmedMs")
                if startsMusic {
                    self.confirmedMusic = router.observePlayback()
                    if !self.silentSuccess && !self.diagnostics.ducking.hasPrefix("duckingMode=ducking") {
                        await self.quietMusic()
                    }
                }
                guard self.sessionID == id else { return }
                if self.silentSuccess {
                    self.finishSilently()
                } else {
                    self.speak(response)
                }
            } else {
                router.abandon(command, before: before)
                self.speak("Не удалось подтвердить выполнение команды.")
            }
        }
    }

    private func describeNowPlaying() -> String {
        if let live = router?.observePlayback() {
            if live.reference == nil && live.song == nil && live.observation == "idle" { return VoiceLines.nothingPlaying }
            guard live.confirmedMetadata, let song = live.song else { return "Пока уточняю, что играет." }
            let wasPlaying = beforeDucking.map {
                $0.generation == live.generation && $0.revision == live.revision && $0.reference == live.reference &&
                $0.song == song && $0.mediaIdentity == live.mediaIdentity && $0.transport == live.transport && $0.playing
            } ?? false
            let playing = live.playing || (wasPlaying && !live.userPaused && diagnostics.ducking.hasPrefix("duckingMode=none"))
            return playing ? "Сейчас играет: \(song.artist), \(song.title)" : "На паузе: \(song.artist), \(song.title)"
        }
        guard let result = router?.perform(.status), case let .status(track?, playing, _) = result else {
            return VoiceLines.nothingPlaying
        }
        return playing ? "Сейчас играет: \(track.artist), \(track.title)" : "На паузе: \(track.artist), \(track.title)"
    }

    private func speak(_ text: String) {
        timer?.cancel()
        interactionTimer?.cancel()
        answer = text
        if let commandStarted { diagnostics.commandMs = Int(Date().timeIntervalSince(commandStarted) * 1000) }
        diagnostics.answerMs = Int(Date().timeIntervalSince(turnStart) * 1000)
        state = .speaking
        do {
            if audioSession.ownsMusicSession || !listenAfterSpeech || !audioOwned {
                let preserve = audioOwned && diagnostics.ducking.hasPrefix("duckingMode=ducking")
                audioOwned = true
                try audioSession.activateForSpeech(preservingCaptureCategory: preserve)
            }
        } catch {
            diagnostics.routeSpeech = audioSession.routeReport
            if error as? SpeechRecognitionError == .speechRouteMismatch {
                answer = "Колонка недоступна для ответа. Проверь подключение Bluetooth."
            }
            finishSpeech(error: "speech-audio-session:\((error as NSError).code)")
            return
        }
        diagnostics.routeSpeech = audioSession.routeReport
        if diagnostics.sampleRateDuring == 0 { diagnostics.sampleRateDuring = audioSession.sampleRate }
        diagnostics.synthesis = "requested \(synthesis.voiceDescription)"
        note("ttsVolume=1.0")
        let id = sessionID
        let deadline = Self.synthesisDeadline(for: text)
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(deadline))
            guard !Task.isCancelled, let self, self.sessionID == id, self.state == .speaking else { return }
            self.finishSpeech(error: "synthesis-timeout")
        }
        synthesis.speak(SpokenReply.clean(text))
    }

    private func finishSpeech(error: String?) {
        guard state == .speaking else { return }
        measureSpeech()
        health.afterSpeech = partyEnabled ? .waiting : .idle
        wakeNotBefore = ProcessInfo.processInfo.systemUptime + 0.6
        timer?.cancel()
        diagnostics.synthesis = error ?? "finished"
        diagnosticTimeline.record(error == nil ? .synthesisFinished : .synthesisFailed)
        if let error {
            diagnostics.lastError = error
            synthesis.stop()
        }
        note("synthesis-\(diagnostics.synthesis)")
        if gameReadback {
            let expected = gamePresentation
            gameReadback = false
            gamePresentation = nil
            release(allowResume: true, reason: "game-question-spoken")
            if error == nil, let id = sessionID, let expected, expected == currentGameQuestion?() {
                gameListening = true
                turnQuestion = expected
                state = .requestingPermission
                commandTask = Task { [weak self] in
                    guard let self else { return }
                    try? await Task.sleep(for: .milliseconds(650))
                    guard !Task.isCancelled, self.sessionID == id else { return }
                    do {
                        try await self.speech.prepare()
                        guard self.sessionID == id, expected == self.currentGameQuestion?() else { return }
                        await self.capture(turn: id)
                    } catch {
                        guard self.sessionID == id else { return }
                        self.endTurn(reason: "game-capture-unavailable", allowResume: true)
                    }
                }
                return
            }
        }
        if listenAfterSpeech, error == nil, let id = sessionID {
            listenAfterSpeech = false
            state = .requestingPermission
            note("retry-after-synthesis")
            Task { [weak self] in await self?.capture(turn: id) }
            return
        }
        sessionID = nil
        recognitionID = nil
        interactionTimer?.cancel()
        release(allowResume: true, reason: error ?? "finished")
        gameListening = false
        recognizedText = ""
        state = .idle
        if continueAfterAnswer {
            let now = ProcessInfo.processInfo.systemUptime
            if now < conversationDeadline {
                if error == nil && !suppressHistory { conversation.record(.plusik, answer) }
                awaitingContinuation = partyEnabled
                note("followUpOpened remainingModelRequests=\(6 - modelRequests)")
            }
        } else if !suppressHistory && conversation.isEmpty && pendingCatalogChoice == nil {
            clearConversation()
        }
        // Without the always-on microphone there is no follow-up window, so the
        // host arms its own one-shot pause instead.
        if !partyEnabled { armHostMoment() }
        scheduleWake()
    }

    static func synthesisDeadline(for text: String) -> Double {
        min(90, max(12, 7 + Double(text.count) / 7))
    }

    /// Closes a turn after an obvious music action succeeded without speaking
    /// (§12). It restores the audio session and ducking exactly like a spoken
    /// answer, but never opens the synthesizer and never sets an answer.
    private func finishSilently() {
        guard state == .thinking || state == .finalizing else { return }
        timer?.cancel()
        diagnostics.synthesis = "silent"
        note("silent-success")
        sessionID = nil
        recognitionID = nil
        interactionTimer?.cancel()
        release(allowResume: true, reason: "silent-success")
        recognizedText = ""
        state = .idle
        if partyEnabled && ProcessInfo.processInfo.systemUptime < conversationDeadline {
            awaitingContinuation = true
        } else {
            clearConversation()
        }
        scheduleWake()
    }

    private func failRecognition(_ error: SpeechRecognitionError) {
        health.lastEnd = .recognitionError
        if isRecognizing { speech.cancel() }
        diagnostics.lastError = error.category
        refreshSpeechDiagnostics()
        switch error {
        case .microphoneDenied, .speechDenied: speak(VoiceLines.permissionDenied)
        case .onDeviceUnavailable: speak(VoiceLines.networkConsent)
        case .builtInInputUnavailable, .captureRouteMismatch:
            endTurn(reason: error.category, allowResume: true)
            answer = VoiceLines.routeUnavailable
        case .recognition where recognizedText.isEmpty: speak("Я не услышал фразу. Попробуй ещё раз.")
        case .recognition: speak("Не получилось завершить фразу. Попробуй ещё раз.")
        default: speak(VoiceLines.unavailable)
        }
    }

    private func restoreAudio(reactivate: Bool) -> Bool {
        guard audioOwned else { return resumeSafe }
        let restored = audioSession.restore(reactivate: reactivate) { [weak self] stage in
            self?.audioCheckpoint(stage)
        }
        audioOwned = !restored
        resumeSafe = resumeSafe && restored
        diagnostics.musicAfter = audioSession.musicSessionAfter
        diagnostics.restoreError = audioSession.restoreError
        diagnostics.route = audioSession.routeReport
        note("audio-restore \(reactivate ? "keep-active" : "deactivate") \(restored ? "ok" : "failed")")
        return restored
    }

    private func release(allowResume: Bool, reason: String, preservingWake: Bool = false) {
        if !preservingWake && (speech.diagnostics.engineRunning || speech.diagnostics.tapInstalled || speech.diagnostics.recognitionTaskActive) {
            speech.cancel()
        }
        let canResume = allowResume && !keepMusicStopped
        let current = router?.observePlayback()
        let ducking = diagnostics.ducking.hasPrefix("duckingMode=ducking")
        let continuity = ducking ? VoicePlaybackEvidence.continuityTarget(
            initial: originalMusic, confirmed: confirmedMusic, current: current, permitted: canResume
        ) : nil
        let playing = ducking ? (continuity != nil || current?.playing == true) : beforeDucking?.playing == true
        note("original=\(originalMusic?.playing == true ? "play" : "pause") finalPlaybackIntent=\(continuity != nil || (canResume && playing) ? "play" : (canResume ? "keep" : "no-restart")) reason=\(reason)")
        let restored: Bool
        if audioSession.ownsMusicSession {
            audioOwned = false
            diagnostics.musicAfter = audioSession.current.text
            diagnostics.route = audioSession.routeReport
            diagnostics.sessionRetainedAfterTurn = true
            audioCheckpoint("voice-turn-ended-session-retained")
            restored = true
        } else {
            audioCheckpoint("restore:before")
            restored = restoreAudio(reactivate: canResume && playing == true)
            audioCheckpoint("restore:after")
        }
        diagnostics.sessionLifecycle = audioSession.lifecycleReport
        diagnostics.sampleRateAfter = audioSession.sampleRate
        if duckOwned, let duckTurn {
            duckOwned = false
            self.duckTurn = nil
            router?.endVoiceDucking(turn: duckTurn, allowResume: canResume && restored && resumeSafe, reason: reason,
                                    continuity: restored && resumeSafe ? continuity : nil)
        }
        refreshSpeechDiagnostics()
    }

    private func audioCheckpoint(_ stage: String) {
        let time = Int64(Date().timeIntervalSince1970 * 1_000)
        let media = router?.observePlayback()?.text ?? "—"
        note("audioStage=\(stage) atMs=\(time) cachedMedia={\(media)} category=\(audioSession.current.text) \(audioSession.routeReport)")
    }

    func note(_ event: String) {
        let kind: DiagnosticTimeline.Kind?
        if event.hasPrefix("followUpReady expiresInMs=") { kind = .followUpReady }
        else {
            switch event {
            case "followUpAccepted": kind = .followUpAccepted
            case "followUpExpired conversationClosed=silence": kind = .followUpExpired
            case "silent-success": kind = .silentSuccess
            default: kind = nil
            }
        }
        if let kind { diagnosticTimeline.record(kind) }
        diagnostics.events.append(event)
        if diagnostics.events.count > 80 { diagnostics.events.removeFirst() }
    }

    func noteDucking(turn: UUID, _ event: String, fallback: String? = nil) {
        if diagnostics.sessionID == turn.uuidString {
            if let fallback { diagnostics.ducking = fallback }
            note(event)
        } else if let index = recentDiagnostics.firstIndex(where: { $0.sessionID == turn.uuidString }) {
            recentDiagnostics[index].events.append(event)
        }
    }

    func noteDuckingMilestone(turn: UUID, _ name: String) {
        if diagnostics.sessionID == turn.uuidString {
            mark(name)
        } else if let index = recentDiagnostics.firstIndex(where: { $0.sessionID == turn.uuidString }),
                  let origin = recentDiagnostics[index].timingOrigin {
            recentDiagnostics[index].milestones[name] = Int((ProcessInfo.processInfo.systemUptime - origin) * 1000)
        }
    }

    private func refreshSpeechDiagnostics() {
        let current = speech.diagnostics
        diagnostics.microphone = current.microphone
        diagnostics.speechPermission = current.speech
        diagnostics.locale = current.locale
        diagnostics.localeAvailable = current.localeAvailable
        diagnostics.onDeviceAvailable = current.onDeviceAvailable
        diagnostics.mode = current.mode
        diagnostics.engineRunning = current.engineRunning
        diagnostics.recognitionTaskActive = current.recognitionTaskActive
        diagnostics.tapInstalled = current.tapInstalled
        diagnostics.endedAudio = current.endedAudio
    }
}
