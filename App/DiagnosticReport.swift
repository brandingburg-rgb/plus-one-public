import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticTimeline {
    enum Kind: String, Codable {
        case gameStarted, gameEnded
        case attempt, wakeCandidate, wakeConfirmed, wakeRevised, wakeTimeout, captureFailed
        case commandFinalized, duckRequested, followUpReady, followUpAccepted, followUpExpired
        case routed, actionConfirmed, silentSuccess, synthesisStarted, modelResponse, modelFailure
        case modelRejected, localCommand, explicitClose, interrupted, musicRefill, musicLaunch
        case speaking, synthesisFinished, synthesisCancelled, synthesisFailed, gameAnswer, gameAdvance
        case modelEmpty, modelMalformed, modelBadSyntax, modelEncodedAction, modelTruncated, modelSchemaRejected, modelNetworkFailure
        // Build 31 (P0): the real Yandex wave. Each step is distinguishable:
        // a command, the first sound with position movement, and a confirmed
        // source. No login, query string, raw phrase or audio is recorded.
        case waveRequested, waveSeedConfirmed, waveTransition, waveSourceConfirmed, waveLocalLaunchBlocked, waveStopped
        // Build 31 (P1): the single deferred manual order.
        case waveDeferredPlaced, waveDeferredStarted, waveDeferredReturned
    }

    struct Event: Codable {
        let kind: Kind
        let elapsedMs: Int
        let durationMs: Int?
    }

    struct Counters: Codable {
        var attempts = 0
        var candidates = 0
        var confirmed = 0
        var revised = 0
        var timeouts = 0
        var localCommands = 0
        var rejectedPlans = 0
    }

    struct Router: Codable {
        var requests: Int
        var failures: Int
        var inputTokens: Int
        var outputTokens: Int
        var tokenReports: Int
        var costKnown = false

        init(_ usage: BYOKUsage = .init()) {
            requests = usage.requests
            failures = usage.failures
            inputTokens = usage.input
            outputTokens = usage.output
            tokenReports = usage.reported
        }

        func since(_ baseline: Self) -> Self {
            var delta = self
            delta.requests = max(0, requests - baseline.requests)
            delta.failures = max(0, failures - baseline.failures)
            delta.inputTokens = max(0, inputTokens - baseline.inputTokens)
            delta.outputTokens = max(0, outputTokens - baseline.outputTokens)
            delta.tokenReports = max(0, tokenReports - baseline.tokenReports)
            return delta
        }
    }

    enum Conditions: String, Codable, CaseIterable, Identifiable {
        case near, threeMeters, background
        var id: Self { self }
        var label: String {
            switch self {
            case .near: "Рядом"
            case .threeMeters: "Около 3 м"
            case .background: "Фоновая проверка"
            }
        }
    }

    enum Route: String, Codable {
        case builtIn, bluetooth, wired, airPlay, other
    }

    struct Session: Codable {
        let startedAt: Date
        var endedAt: Date?
        let route: Route
        let conditions: Conditions
        let baseline: Router
        var difference: Router?
        var calibration: Counters? = nil
    }

    private var origin = ProcessInfo.processInfo.systemUptime
    private(set) var events: [Event] = []
    private(set) var counters = Counters()
    private(set) var session: Session?

    private struct Saved: Codable {
        let events: [Event]
        let counters: Counters
        let session: Session?
    }

    static let storageKey = "plusone.diagnostics.timeline.v1"

    static func restore(from defaults: UserDefaults) -> Self {
        var timeline = Self()
        guard let data = defaults.data(forKey: storageKey), data.count <= 128 * 1024,
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return timeline }
        timeline.events = Array(saved.events.suffix(256))
        timeline.counters = saved.counters
        timeline.session = saved.session
        if timeline.session?.endedAt == nil { timeline.session?.endedAt = .now }
        timeline.origin -= Double(max(0, timeline.events.last?.elapsedMs ?? 0)) / 1000
        return timeline
    }

    func save(to defaults: UserDefaults) {
        guard !events.isEmpty || session != nil else { defaults.removeObject(forKey: Self.storageKey); return }
        if let data = try? JSONEncoder().encode(Saved(events: events, counters: counters, session: session)) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    mutating func start(route: Route, conditions: Conditions, router: Router) {
        self = Self()
        session = Session(startedAt: .now, route: route, conditions: conditions, baseline: router)
    }

    mutating func finish(router: Router) {
        guard let baseline = session?.baseline, session?.endedAt == nil else { return }
        session?.endedAt = .now
        session?.difference = router.since(baseline)
        session?.calibration = counters
    }

    mutating func record(_ kind: Kind, durationMs: Int? = nil, at time: Double = ProcessInfo.processInfo.systemUptime) {
        if kind == .attempt, session?.endedAt != nil { return }
        switch kind {
        case .attempt: counters.attempts += 1
        case .wakeCandidate: counters.candidates += 1
        case .wakeConfirmed: counters.confirmed += 1
        case .wakeRevised: counters.revised += 1
        case .wakeTimeout: counters.timeouts += 1
        case .localCommand: counters.localCommands += 1
        case .modelRejected: counters.rejectedPlans += 1
        default: break
        }
        if events.count == 256 { events.removeFirst() }
        events.append(Event(kind: kind, elapsedMs: Int(max(0, time - origin) * 1000), durationMs: durationMs))
    }
}

/// Process-local counters and a bounded trace. No free-form strings from the page.
struct PlayerTrace: Encodable {
    enum Event: String, Encodable { case requested, dispatch, outcome, source, level, route, duck, ended, pause, recovery }
    enum Path: String, Encodable { case row = "track-button", header = "single-widget-header", session = "media-session" }
    enum Fade: String, Encodable {
        case down = "fading-down", up = "fading-up", ducked, restored, unsupported, stale
        case missing = "no-element", changed = "source-changed", rejected = "restore-rejected"
    }
    let event: Event
    let attempt, generation, revision: Int
    let kind: PlayerAttempt.Kind?
    let result: PlayerAttempt.Result?
    let path: Path?
    let at: Double
    let previousAt, previousPosition, position: Double?
    let media, ready: Int?
    let paused, seeking, ended, muted: Bool?
    let volume, base, target, readback: Double?
    let lease: Int?
    let fade: Fade?
    let route: DiagnosticTimeline.Route
    let systemVolume: Float
    let webState: Int
    var mediaCount: Int? = nil
    var duckReason: String? = nil
}

/// Build 31 (P0): one honest step of a real Yandex wave. It never contains a
/// login, a URL with parameters, a raw phrase or audio — only the requested and
/// confirmed source, a generation id, an anonymized seed relation, the
/// initiator, the local-launch counter, a refusal reason and the time.
struct WaveTrace: Encodable {
    enum Event: String, Encodable {
        case requested, seedConfirmed, transition, sourceConfirmed, localLaunchBlocked, stopped, stale
        /// P1: one deferred manual order — placed, started, returned to the wave.
        case deferredPlaced, deferredStarted, deferredReturned
    }
    let event: Event
    let requested: String
    let confirmed: String
    let generation: Int
    /// Who entered the wave ("manual" | "voice" | "company" | "personal").
    let startedBy: String
    /// Who caused this row ("app" | "yandex" | "system").
    let by: String
    let evidence: String
    let seedLabel: String
    let sourceLabel: String
    let localLaunches: Int
    let reason: String?
    let at: Double
}

struct VoiceHealth: Encodable {
    enum End: String, Encodable { case finalResult, streamEnded, noBuffers, cancelled, recognitionError, finalTimeout, routeChange, startupError }
    enum Input: String, Encodable { case builtIn, bluetooth, wired, other, absent }
    enum After: String, Encodable { case waiting, listening, wake, followUp, idle, failed, interrupted }
    var input: Input = .absent
    var signal: InputPulse.Reading?
    var recentBuffer = false
    var lastEnd: End?
    var streamRestarts = 0
    var stalledRestarts = 0
    var afterSpeech: After?
    var speechMilliseconds: Int?
    var ttsEngine: String?
    var systemVoice: String?
    var contextTurns = 0
    var contextClearReason: String?
    var commandSource: String?
    var selectedEngine: String?
    var fallbackReason: String?
    var quizPercent: Int?
    var lastWindow: InputPulse.Window?
    var partialResults = 0
    var audioMode: String?
    var outputPorts: [String] = []
    var inputPorts: [String] = []
    var calibrationTarget: Int?
    var calibrationConfirmed: Int?
    var recognitionActive = false
    var recognitionMode = "—"
    var contextHints = false
    var voiceProcessing: Bool?
    var voiceProcessingMode = "standard"
    var voiceProcessingFallback = "none"
    var lastFailureClass: String?
    var duckStartedMs: Int?
    var duckRequestMs: Int?
    var duckResultMs: Int?
    var duckConfirmed: Bool?
    var rejections: [String: Int] = [:]
    var responseFormat: AIResponse.Format?
    var modelIssue: DiagnosticTimeline.Kind?
}

struct DiagnosticReport: Encodable {
    struct Capture: Encodable {
        let microphoneAvailable: Bool
        let recognitionActive: Bool
        let engineRunning: Bool
        let awaitingName: Bool
        let awaitingReply: Bool
        let route: DiagnosticTimeline.Route
        var health: VoiceHealth? = nil
    }

    struct Playback: Encodable {
        let playing: Bool
        let queueCount: Int
        let reserveCount: Int
        let artistCount: Int
        let completedSongs: Int
        let launchFailures: Int
        let navigationPending: Bool
        var sessionTrace: [PlayerTrace]? = nil
        var sessionStarts: Int? = nil
        var sessionFailures: Int? = nil
        /// Build 31 (P0): the real Yandex wave state and its bounded trace.
        var waveOwner: String? = nil
        var waveSource: String? = nil
        var waveEvidence: String? = nil
        var waveGeneration: Int? = nil
        var waveSeed: String? = nil
        var waveLocalLaunches: Int? = nil
        var waveTransitions: Int? = nil
        var waveTrace: [WaveTrace]? = nil
        var stableReason: String? = nil
        var autoplay: String? = nil
        var metadataPresent: Bool? = nil
        var audibility: String? = nil
    }

    let schema = 1
    let version: String
    let build: String
    let system: String
    let deviceFamily: String
    let capture: Capture
    let playback: Playback
    let router: DiagnosticTimeline.Router
    let completedGames: Int
    let wake: DiagnosticTimeline.Counters
    let session: DiagnosticTimeline.Session?
    let events: [DiagnosticTimeline.Event]
    struct Evening: Encodable {
        let started, ended, people: Int
        let phase, game, camera, volumeReason: String
        let activeLeases: [String]
        let target, confirmed: Double?
        let sessionFailure: String?
        let questionSource: String?
        let generated, rejectedRepeats, inputTokens, outputTokens: Int
    }
    var evening: Evening? = nil

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    func filename(now: Date = .now) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return "PLUSONE_Diagnostics_v\(version)_\(formatter.string(from: now)).json"
    }
}

struct DiagnosticDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data

    init(report: DiagnosticReport) throws {
        data = try report.encoded()
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
