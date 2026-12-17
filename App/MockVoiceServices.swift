#if DEBUG
import Foundation

// MARK: - Mock voice services (Debug only)
//
// Deterministic stand-ins used by the unit tests and the simulator UI tests.
// They never touch the microphone, the Speech framework or the audio hardware.
// The UI-test construction reads a launch argument to script one phrase.

@MainActor
final class MockSpeechRecognitionService: SpeechRecognizing {
    var wakeError: SpeechRecognitionError?
    private(set) var wakeFailure: (() -> Void)?
    private(set) var wakeRunning = false
    private var wakeResult: ((WakeSegment) -> Void)?

    func startWake(module: WakeWordModule, result: @escaping (WakeSegment) -> Void,
                   failure: @escaping () -> Void) async throws {
        if let wakeError { throw wakeError }
        guard !isRunning else { throw SpeechRecognitionError.audioEngine }
        wakeFailure = failure
        wakeRunning = true
        wakeResult = result
    }

    func stopWake() {
        wakeFailure = nil
        wakeRunning = false
        wakeResult = nil
    }

    func emitWake(_ text: String, final: Bool, start: Double? = nil, end: Double? = nil) { wakeResult?(WakeSegment(text: text, final: final, start: start, end: end)) }

    /// Phrases delivered in order; the last one repeats.
    private let phrases: [String]
    private var index = 0
    /// When set, `prepare()` throws this instead of succeeding.
    var prepareError: SpeechRecognitionError?
    var startError: SpeechRecognitionError?
    /// When true, a started session only finishes when `deliverFinal()` is
    /// called explicitly (used to test cancellation of a stale result).
    var manualFinal = false

    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cancelCount = 0
    private(set) var isRunning = false
    private(set) var diagnostics = SpeechDiagnostics()
    private(set) var sessionID: UUID?

    var onTranscript: ((UUID, String, Bool) -> Void)?
    var onError: ((UUID, SpeechRecognitionError) -> Void)?
    var onSound: ((UUID, TimeInterval) -> Void)?

    init(phrases: [String] = ["включи музыку"]) {
        self.phrases = phrases.isEmpty ? [""] : phrases
        diagnostics.locale = "ru-RU"
        diagnostics.localeAvailable = true
        diagnostics.onDeviceAvailable = true
        diagnostics.mode = "on-device"
        diagnostics.microphone = "granted"
        diagnostics.speech = "granted"
    }

    /// The phrase scripted from `--voice-phrase=...` in UI tests.
    static func scriptedFromLaunchArguments() -> MockSpeechRecognitionService {
        let phrase = ProcessInfo.processInfo.arguments
            .first { $0.hasPrefix("--voice-phrase=") }
            .map { String($0.dropFirst("--voice-phrase=".count)) } ?? "включи музыку"
        let broken = ProcessInfo.processInfo.arguments.contains("--voice-permission-denied")
        let service = MockSpeechRecognitionService(phrases: [phrase])
        if broken {
            service.diagnostics.microphone = "denied"
            service.prepareError = .microphoneDenied
        }
        return service
    }

    func prepare() async throws {
        if let prepareError {
            diagnostics.lastError = prepareError.rawValue
            throw prepareError
        }
    }

    func start(sessionID: UUID) throws {
        startCount += 1
        if let startError { throw startError }
        self.sessionID = sessionID
        isRunning = true
        diagnostics.engineRunning = true
        diagnostics.tapInstalled = true
        diagnostics.recognitionTaskActive = true
        diagnostics.endedAudio = false
        let phrase = phrases[min(index, phrases.count - 1)]
        index += 1
        if phrase.isEmpty { return }
        // Interim text first, the final result a moment later.
        onSound?(sessionID, ProcessInfo.processInfo.systemUptime)
        onTranscript?(sessionID, phrase, false)
        if !manualFinal {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.isRunning, self.sessionID == sessionID else { return }
                self.finishCurrent()
            }
        }
    }

    /// Forces the final result out; a cancelled session ignores it.
    func deliverFinal() { finishCurrent() }

    /// Simulates a rogue late callback from a session that was already
    /// cancelled, bypassing the running guard.
    func forceFinal(_ text: String, sessionID: UUID? = nil) {
        if let id = sessionID ?? self.sessionID { onTranscript?(id, text, true) }
    }

    private func finishCurrent() {
        guard let sessionID else { return }
        isRunning = false
        diagnostics.engineRunning = false
        diagnostics.tapInstalled = false
        diagnostics.endedAudio = true
        let phrase = phrases[min(max(0, index - 1), phrases.count - 1)]
        diagnostics.recognitionTaskActive = false
        onTranscript?(sessionID, phrase, true)
    }

    func stop() {
        stopCount += 1
        guard isRunning else { return }
        isRunning = false
        diagnostics.engineRunning = false
        diagnostics.tapInstalled = false
        diagnostics.endedAudio = true
        if !manualFinal { finishCurrent() }
    }

    func cancel() {
        cancelCount += 1
        isRunning = false
        diagnostics.engineRunning = false
        diagnostics.tapInstalled = false
        diagnostics.recognitionTaskActive = false
    }
}

@MainActor
final class MockSpeechSynthesisService: SpeechSynthesizing {
    private(set) var spoken: [String] = []
    private(set) var stopped = 0
    var isSpeaking = false
    var voiceDescription = "ru-RU/mock"
    var engineLabel = "mock"
    var displayLabel = "mock · ru-RU/mock"
    /// When false, `speak` finishes automatically; when true the test calls
    /// `finishNow()`. Defaults to automatic for the UI flow.
    var autoFinish = true
    /// When set, speaking this exact text never finishes (to test waiting).
    var neverFinishes: String?
    var onStart: (() -> Void)?
    var onFinish: (() -> Void)?
    var onFailure: ((String) -> Void)?
    private var generation = 0

    func speak(_ text: String) {
        spoken.append(text)
        isSpeaking = true
        generation += 1
        let id = generation
        onStart?()
        if text == neverFinishes { return }
        if autoFinish {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.generation == id else { return }
                self.finishNow()
            }
        }
    }

    func finishNow() {
        guard isSpeaking else { return }
        isSpeaking = false
        onFinish?()
    }

    func stop() {
        generation += 1
        stopped += 1
        isSpeaking = false
    }
}

@MainActor
final class MockVoiceAudioSession: VoiceAudioSessionControlling {
    private(set) var current = AudioSessionSnapshot(
        category: "playback", mode: "default", options: [])
    private(set) var activated = 0
    private(set) var restored = 0
    private(set) var musicSessionBefore = "—"
    private(set) var musicSessionAfter = "—"
    var restoreError = "none"
    var allowsRestore = true
    var captureRouteError: SpeechRecognitionError?
    var preparationError: SpeechRecognitionError?
    private(set) var ownsMusicSession = false
    private(set) var preparationCount = 0
    private(set) var endReasons: [String] = []
    private(set) var invalidationReasons: [String] = []
    var routeReport = "in=— out=— a2dp=false sampleRate=0"

    func prepareMusicSession() throws {
        if let preparationError { throw preparationError }
        guard !ownsMusicSession else { return }
        ownsMusicSession = true
        preparationCount += 1
        current = AudioSessionSnapshot(category: "playAndRecord", mode: "default",
                                       options: ["allowBluetoothA2DP", "mixWithOthers"])
    }

    func endMusicSession(reason: String) {
        guard ownsMusicSession else { return }
        ownsMusicSession = false
        endReasons.append(reason)
        _ = restore(reactivate: false)
    }

    func invalidateActivation(reason: String) {
        if ownsMusicSession { invalidationReasons.append(reason) }
    }

    var lifecycleReport: String {
        "audioSessionStrategy=\(ownsMusicSession ? "persistent" : "restore-per-turn")"
    }

    func activateForVoice() throws {
        if ownsMusicSession { return }
        activated += 1
        musicSessionBefore = current.text
        current = AudioSessionSnapshot(category: "playAndRecord", mode: "default",
                                       options: ["allowBluetoothA2DP"])
        musicSessionAfter = current.text
    }

    func activateForSpeech() throws {
        if ownsMusicSession { return }
        activated += 1
        musicSessionBefore = current.text
    }

    func validateCaptureRoute() throws {
        if let captureRouteError { throw captureRouteError }
    }

    func restore(reactivate: Bool) -> Bool {
        restored += 1
        guard allowsRestore else { restoreError = "fixture-restore-failure"; return false }
        current = AudioSessionSnapshot(category: "playback", mode: "default",
                                       options: [])
        musicSessionAfter = current.text
        return true
    }
}

// MARK: - Mock AI provider (Debug only)
//
// A deterministic stand-in for a language model. It performs no network I/O and
// is only reachable from `#if DEBUG`. The tests script a fixed response, an
// error or a delay, so the host's routing, validation, timeout, cancellation and
// fallback behaviour can be exercised without ever calling a real provider.

@MainActor
final class MockAIProvider: AIProvider {
    var identifier = "mock"
    /// The response returned when the provider is asked to answer.
    var response: AIResponse?
    /// When set, `respond` throws this instead of returning a response.
    var error: AIProviderError?
    /// When above zero, the call sleeps this long (and respects cancellation)
    /// before answering, to exercise the host timeout.
    var delay: TimeInterval = 0
    /// Set to true to ignore cancellation, emulating a hung provider.
    var ignoresCancellation = false

    private(set) var requests: [AIRequest] = []
    private(set) var cancelled = 0

    init(identifier: String = "mock") { self.identifier = identifier }

    func respond(to request: AIRequest) async throws -> AIResponse {
        requests.append(request)
        if delay > 0 {
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                if ignoresCancellation { return response ?? .empty(modelID: identifier) }
                cancelled += 1
                throw AIProviderError.cancelled
            }
        }
        if let error { throw error }
        return response ?? AIResponse(text: "", plan: [.noAction], usage: .zero, modelID: identifier)
    }
}

// MARK: - Mock wake-word service (Debug only)
//
// Deterministic stand-in for the local name wait. It performs no audio work and
// is only reachable from `#if DEBUG`; the tests drive it directly.

@MainActor
final class MockWakeWordService: WakeWordListening {
    var availability = WakeWordAvailability(state: .available, apiAvailable: true,
                                            russianSupported: true, russianInstalled: true,
                                            module: .dictation, reason: "ready")
    var onActivation: ((WakeWordActivation) -> Void)?
    var onAvailabilityChange: ((WakeWordAvailability) -> Void)?
    private(set) var started = 0
    private(set) var stopped = 0
    private(set) var refreshes = 0
    private(set) var activations: [WakeWordActivation] = []

    func refreshAvailability() async {
        refreshes += 1
        onAvailabilityChange?(availability)
    }

    func start() {
        started += 1
        guard availability.isUsable else { return }
        activations.append(.waiting)
        onActivation?(.waiting)
    }

    func stop() {
        stopped += 1
        activations.append(.ignored(reason: "stopped"))
        onActivation?(.ignored(reason: "stopped"))
    }

    /// Delivers a scripted segment through the same gate the real service uses.
    func ingest(segment: String, ownSpeech: String? = nil, recentlyActivated: Bool = false) {
        if WakeWordGate.shouldIgnore(segment: segment, ownSpeech: ownSpeech, recentlyActivated: recentlyActivated) {
            record(.ignored(reason: "own-speech-or-echo"))
            return
        }
        guard WakeWordGate.startsWithName(segment) else { return }
        record(.detected)
        let command = WakeWordGate.command(afterNameIn: segment)
        guard !command.isEmpty else { record(.ignored(reason: "name-only")); return }
        record(.listening)
        record(.recognized(command))
    }

    private func record(_ activation: WakeWordActivation) {
        activations.append(activation)
        onActivation?(activation)
    }
}
#endif
