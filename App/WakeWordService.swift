import Foundation
import Combine

#if canImport(Speech)
import Speech
#endif

// MARK: - Local wake-word proof of concept
//
// An isolated, opt-in proof of concept for the "Плюсик, ..." wake phrase. It is
// deliberately NOT wired into the live voice turn: this stage defines the
// lifecycle, the honest asynchronous availability checks and the echo guard.
// When enabled it must reuse the already-accepted capture path — it never
// creates a second `AVAudioEngine` and never changes the shared audio session
// on each activation.
//
// Verified facts (Apple Developer documentation, iPadOS 26.0):
//   * `SpeechAnalyzer` is an `actor` introduced at iOS/iPadOS 26.0.
//   * `SpeechTranscriber` and `DictationTranscriber` are modules introduced at
//     iOS/iPadOS 26.0. `DictationTranscriber` "does not support languages or
//     locales that SFSpeechRecognizer only supports via network access".
//   * `supportedLocales` lists downloadable locales; `installedLocales` lists
//     only the ones installed on the device. In current SDKs these are
//     asynchronous (`static var … { get async }`), so the probe is `async`.
//   * `DictationTranscriber.ContentHint.farField` biases distant speech and
//     `AnalysisContext.contextualStrings` biases recognition towards custom
//     words — used here to bias towards "Плюсик".
// The Russian locale asset is NOT assumed: availability and installation are
// checked at run time, and the app keeps its manual voice mode when unsupported.

/// The honest runtime state of the local wake word on this device. The states
/// are distinct so the technical panel can report the real reason instead of a
/// vague failure.
enum WakeWordAvailabilityState: String, Equatable {
    case notChecked
    case checking
    case unsupportedOS
    case unsupportedLocale
    case assetMissing
    case available
    case failed
}

/// Which native module reported the result, if any. Purely diagnostic.
enum WakeWordModule: String, Equatable {
    case dictation = "DictationTranscriber"
    case speech = "SpeechTranscriber"
    case none = "—"
}

/// The honest runtime readiness of the local wake word. Nothing here requires
/// iOS 26 to compile: availability is checked at run time.
struct WakeWordAvailability: Equatable {
    var state: WakeWordAvailabilityState = .notChecked
    /// The OS exposes `SpeechAnalyzer`/the transcribers at all (iOS 26+).
    var apiAvailable = false
    /// A Russian locale is offered by at least one transcriber (downloadable).
    var russianSupported = false
    /// The Russian locale asset is actually installed (not just downloadable).
    var russianInstalled = false
    /// Which module reported the best result.
    var module: WakeWordModule = .none
    /// A short, transcript-free reason the feature is unavailable, if any.
    var reason = "not-checked"

    /// The wake word may only be offered when a Russian locale is genuinely
    /// usable. Otherwise +ONE keeps manual voice only.
    var isUsable: Bool { state == .available }

    /// The technical-panel text. It never claims the feature works.
    var panelText: String {
        switch state {
        case .available: return "Локальная активация по имени доступна (\(module.rawValue))"
        case .checking: return "Проверяю локальную активацию по имени…"
        case .notChecked: return "Локальная активация по имени не проверена"
        case .unsupportedOS: return "Локальная активация по имени недоступна: \(reason)"
        case .unsupportedLocale: return "Локальная активация по имени недоступна: \(reason)"
        case .assetMissing: return "Локальная активация по имени недоступна: \(reason)"
        case .failed: return "Локальная активация по имени недоступна: \(reason)"
        }
    }
}

/// The local pre-roll ring buffer that keeps a short, in-RAM slice of audio
/// before activation so the command after the name is not clipped. It never
/// writes to disk and drops the oldest audio beyond `capacity`.
struct WakeWordPreRoll {
    /// Maximum frames retained. At 16 kHz a 0.5 s slice is ~8000 frames.
    var capacity = 8000
    private(set) var frames: [Float] = []

    mutating func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        frames.append(contentsOf: samples)
        if frames.count > capacity { frames.removeFirst(frames.count - capacity) }
    }

    mutating func clear() { frames.removeAll(keepingCapacity: true) }

    var isEmpty: Bool { frames.isEmpty }
    var duration: Int { frames.count }
}

/// The activation lifecycle, independent of any audio engine so it is testable.
/// It enforces the agreed sequence: detect → duck → recognize → route → act →
/// restore → wait, and never acts on the name alone.
enum WakeWordActivation: Equatable {
    case waiting
    case detected
    case listening
    case recognized(String)
    case ignored(reason: String)

    var label: String {
        switch self {
        case .waiting: return "waiting"
        case .detected: return "detected"
        case .listening: return "listening"
        case let .recognized(text): return "recognized"
        case let .ignored(reason): return "ignored:\(reason)"
        }
    }
}

/// The wake phrase and the pure decision logic around it. Kept free of any
/// framework so the tests run everywhere.
struct WakeWordGate {
    /// The spoken name, case-folded and stripped of punctuation like the intent
    /// parser does, so "Плюсик," and "плюсик" behave the same.
    static let name = "плюсик"

    /// Preserve quotations and names for the intent parser. A greeting before
    /// the name is allowed, while a mid-sentence mention is ignored.
    // A split name can provisionally lower music, never authorize an action.
    static func probableName(_ phrase: String) -> Bool {
        let words = VoiceIntentParser.normalize(phrase)
        return ["плюс ик", "эй плюс ик"].contains { words == $0 || words.hasPrefix($0 + " ") }
    }

    static func addressedCommand(_ phrase: String) -> String? {
        // BUG-007: a person often begins with a filler before the name ("ну
        // Плюсик…", "слушай Плюсик…"). Exactly one word from a small, fixed
        // whitelist is tolerated before the name; any other leading word (a
        // mid-sentence mention like "Это Плюсик…") still fails, so the gate is
        // relaxed only for genuine addresses, never turned into "any mention".
        let pattern = #"(?i)^\s*(?:(?:эй|ну|слушай|а|так|давай)[\s,!]+)?плюсик(?![\p{L}\p{N}_-])[\s,:.!?—–]*"#
        guard let prefix = phrase.range(of: pattern, options: .regularExpression) else { return nil }
        return String(phrase[prefix.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when a recognized phrase begins with the wake name.
    static func startsWithName(_ phrase: String) -> Bool {
        let text = VoiceIntentParser.normalize(phrase)
        guard text == name || text.hasPrefix(name + " ") else { return false }
        // `normalize` turns every separator (comma, hyphen, punctuation) into a
        // space, so "плюсик-друг" would look like the name followed by a word.
        // Require the character right after the name in the *original* phrase to
        // be a real separator: a letter or a hyphen glues the name into a longer
        // word and must not trigger activation ("плюсик-друг" is not the name).
        let folded = phrase
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "ru_RU"))
            .replacingOccurrences(of: "ё", with: "е")
        guard let range = folded.range(of: name) else { return false }
        guard let next = folded[range.upperBound...].first else { return true }
        return !(next.isLetter || next.isNumber || next == "-" || next == "_")
    }

    /// The command after the name, or an empty string when only the name was
    /// spoken. +ONE never acts on the name alone.
    static func command(afterNameIn phrase: String) -> String {
        let text = VoiceIntentParser.normalize(phrase)
        guard startsWithName(phrase) else { return "" }
        if text == name { return "" }
        return String(text.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces)
    }

    /// True when the recognized segment is plausibly a fragment of +ONE's own
    /// just-spoken line, not a person. A full-string match is too weak: the
    /// recognizer often returns only a piece of the synthesized sentence, so we
    /// also treat a strong word overlap as the assistant hearing itself.
    static func overlapsOwnSpeech(segment: String, ownSpeech: String) -> Bool {
        let candidate = VoiceIntentParser.normalize(segment)
        let own = VoiceIntentParser.normalize(ownSpeech)
        guard !candidate.isEmpty, !own.isEmpty else { return false }
        if candidate == own { return true }
        let candidateWords = Set(candidate.split(separator: " ").map(String.init))
        let ownWords = Set(own.split(separator: " ").map(String.init))
        guard !candidateWords.isEmpty, !ownWords.isEmpty else { return false }
        let overlap = candidateWords.intersection(ownWords).count
        // A fragment of the assistant's own line: most of the segment's words
        // appear in what +ONE just said.
        return Double(overlap) / Double(candidateWords.count) >= 0.6
    }

    /// Filters the recognizer's own or the music's text out of wake detection:
    /// +ONE must never wake on its own synthesized line or on a song/idle talk.
    static func shouldIgnore(segment: String, ownSpeech: String?, recentlyActivated: Bool) -> Bool {
        if recentlyActivated { return true }
        let candidate = VoiceIntentParser.normalize(segment)
        if candidate.isEmpty { return true }
        if let ownSpeech, !ownSpeech.isEmpty,
           overlapsOwnSpeech(segment: segment, ownSpeech: ownSpeech) {
            return true
        }
        return false
    }
}

/// A small, stateful echo guard. It is stronger than a single string comparison:
/// it keeps a suppression window around +ONE's own speech (while it speaks and
/// briefly afterwards) and a short grace period after an activation, so the
/// assistant neither wakes on its own fragment nor re-triggers on the tail of a
/// command it just handled. It is a pure value type with an injected clock.
struct WakeWordEchoGuard {
    /// Silence kept after +ONE stops speaking before the name may be detected.
    /// BUG-007: lowered from 2 s so a person speaking soon after the assistant
    /// is not ignored, while still covering the speaker's physical tail.
    var tailSeconds: Double = 1.0
    /// Re-activation grace after a command was handled.
    /// BUG-007: lowered from 1.5 s for the same reason.
    var activationGrace: Double = 0.9
    /// The last line +ONE spoke, still relevant while the window is open.
    private(set) var ownSpeech: String? = nil
    private(set) var suppressedUntil: Double = 0

    init(tailSeconds: Double = 1.0, activationGrace: Double = 0.9) {
        self.tailSeconds = tailSeconds
        self.activationGrace = activationGrace
    }

    /// Call when +ONE begins speaking `text`; opens the suppression window for
    /// the expected duration plus the tail.
    mutating func beginOwnSpeech(_ text: String, now: Double, duration: Double) {
        ownSpeech = text
        suppressedUntil = max(suppressedUntil, now + max(0, duration) + tailSeconds)
    }

    /// Call when +ONE finishes speaking; keeps the tail window open and drops
    /// the stored line so a later, unrelated sentence is not over-matched.
    mutating func endOwnSpeech(now: Double) {
        suppressedUntil = max(suppressedUntil, now + tailSeconds)
        ownSpeech = nil
    }

    /// Call right after a command was recognized and handled.
    mutating func noteActivation(now: Double) {
        suppressedUntil = max(suppressedUntil, now + activationGrace)
    }

    func isSuppressed(now: Double) -> Bool { now < suppressedUntil }

    /// True when a recognized segment must be ignored right now.
    func shouldIgnore(segment: String, now: Double) -> Bool {
        if isSuppressed(now: now) { return true }
        if let ownSpeech, WakeWordGate.overlapsOwnSpeech(segment: segment, ownSpeech: ownSpeech) {
            return true
        }
        return false
    }

    mutating func clear() {
        ownSpeech = nil
        suppressedUntil = 0
    }
}

// MARK: - Per-mechanism diagnostic model

/// The mechanisms considered for a local "Плюсик, ..." wake phrase. Each is
/// reported honestly: nothing is claimed to be proven until it is measured on
/// the physical iPad.
enum WakeWordMechanism: String, CaseIterable, Equatable {
    case speechAnalyzer = "Apple SpeechAnalyzer / DictationTranscriber"
    case onDeviceSpeech = "SFSpeechRecognizer (on-device)"
    case sherpaOnnx = "Sherpa-ONNX (KWS/streaming)"

    var summary: String {
        switch self {
        case .speechAnalyzer:
            return "iPadOS 26; ловит имя из потока речи. Русская локаль не подтверждена документацией."
        case .onDeviceSpeech:
            return "iPadOS 17+; локальная расшифровка с requiresOnDeviceRecognition. Не доказано для многочасовой работы."
        case .sherpaOnnx:
            return "Своя модель на устройстве. Готовых русских KWS-моделей нет (только CN/EN) — нужно обучение."
        }
    }
}

/// One mechanism's honest state in the technical panel. The wording never
/// promises that the wake word works: only a physical measurement can.
struct WakeWordMechanismStatus: Equatable {
    var mechanism: WakeWordMechanism
    var state: WakeWordAvailabilityState

    var label: String {
        "\(mechanism.rawValue): \(Self.stateText(state))"
    }

    static func stateText(_ state: WakeWordAvailabilityState) -> String {
        switch state {
        case .available: return "доступно (не подтверждено на устройстве)"
        case .checking: return "проверяется…"
        case .notChecked: return "не проверено"
        case .unsupportedOS: return "недоступно на этой версии iPadOS"
        case .unsupportedLocale: return "нет русской локали"
        case .assetMissing: return "русский ресурс не установлен"
        case .failed: return "ошибка проверки"
        }
    }
}

/// The whole diagnostic picture shown in the technical panel. It is a pure
/// value type so the wording is unit-tested, and it never asserts that any
/// mechanism is proven: physical evidence is the only source of that claim.
struct WakeWordDiagnostics: Equatable {
    var primary: WakeWordAvailability = WakeWordAvailability()
    /// True only after a real measurement on the physical iPad. Until then the
    /// panel keeps an explicit "not yet validated on the device" line.
    var validatedOnDevice = false
    var note = ""

    var mechanisms: [WakeWordMechanismStatus] {
        WakeWordMechanism.allCases.map { mechanism in
            switch mechanism {
            case .speechAnalyzer:
                let state: WakeWordAvailabilityState = primary.apiAvailable
                    ? primary.state : .unsupportedOS
                return WakeWordMechanismStatus(mechanism: mechanism, state: state)
            case .onDeviceSpeech:
                // On-device SFSpeechRecognizer exists from iPadOS 17, so the API
                // is available; whether it serves Russian locally is unverified.
                return WakeWordMechanismStatus(mechanism: mechanism, state: .available)
            case .sherpaOnnx:
                // No Russian KWS model ships with the project.
                return WakeWordMechanismStatus(mechanism: mechanism, state: .unsupportedLocale)
            }
        }
    }

    var statusLine: String {
        validatedOnDevice
            ? "Локальная активация по имени проверена на этом iPad"
            : "Локальная активация по имени НЕ подтверждена на устройстве"
    }

    var reportText: String {
        var lines = [primary.panelText, statusLine]
        if !note.isEmpty { lines.append("Заметка: \(note)") }
        lines.append(contentsOf: mechanisms.map { "  • \($0.label)" })
        return lines.joined(separator: "\n")
    }
}

/// An opt-in, observable holder for the local wake-word diagnostics. It is OFF
/// by default: the feature is only ever offered after the asynchronous probe
/// reports a usable Russian locale, and it is disabled again in one action.
/// Nothing here starts audio by itself; the capture stays with the accepted
/// path, which the coordinator owns.
@MainActor
final class WakeWordDiagnosticStore: ObservableObject {
    @Published private(set) var diagnostics = WakeWordDiagnostics()
    @Published private(set) var enabled = false
    @Published private(set) var lastActivation = "—"
    var onModeChange: ((Bool) -> Void)?

    private let service: WakeWordListening
    private var observeTask: Task<Void, Never>?

    init(service: WakeWordListening) {
        self.service = service
        self.diagnostics.primary = service.availability
        service.onAvailabilityChange = { [weak self] availability in
            Task { @MainActor in self?.apply(availability: availability) }
        }
        service.onActivation = { [weak self] activation in
            Task { @MainActor in self?.lastActivation = activation.label }
        }
    }

    /// Re-runs the asynchronous probe and republishes the honest result. The
    /// previous result is never carried over as a claim.
    func refresh() async {
        observeTask?.cancel()
        await service.refreshAvailability()
        apply(availability: service.availability)
    }

    /// Turns the local name wait on or off. Enabling is refused unless the probe
    /// reported a usable Russian locale; disabling stops and releases at once.
    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        if value {
            guard service.availability.isUsable else {
                diagnostics.note = "нельзя включить: русская локаль недоступна"
                return
            }
            enabled = true
            diagnostics.note = "Режим вечеринки включён. Состояние микрофона показано отдельно."
            if let onModeChange { onModeChange(true) } else { service.start() }
        } else {
            enabled = false
            diagnostics.note = "выключено"
            if let onModeChange { onModeChange(false) } else { service.stop() }
        }
    }

    private func apply(availability: WakeWordAvailability) {
        diagnostics.primary = availability
    }

    /// The service used by the app. In the simulator mock mode the deterministic
    /// mock is used; otherwise the real local service, whose asynchronous probe
    /// reports honestly whether the Russian locale is actually usable.
    static func makeService() -> WakeWordListening {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--voice-mock") {
            return MockWakeWordService()
        }
        #endif
        return SpeechAnalyzerWakeWordService()
    }
}

/// The swappable local wake-word seam. The real implementation is guarded by
/// `@available(iOS 26, *)`; the mock is used everywhere else.
@MainActor
protocol WakeWordListening: AnyObject {
    var availability: WakeWordAvailability { get }
    var onActivation: ((WakeWordActivation) -> Void)? { get set }
    /// Reports availability changes so a SwiftUI panel can update. Optional.
    var onAvailabilityChange: ((WakeWordAvailability) -> Void)? { get set }
    /// Re-runs the asynchronous, cancellation-aware runtime probe.
    func refreshAvailability() async
    /// Starts only the local name wait. It must reuse the accepted capture path
    /// and must not start a second engine.
    func start()
    /// Stops the wait and releases the microphone completely.
    func stop()
}

/// The honest, asynchronous runtime probe. It never fabricates support: on a
/// system older than iOS 26 the API is simply absent, and a failed probe reports
/// `failed` rather than claiming readiness.
@MainActor
enum WakeWordProbe {
    /// Checks both `DictationTranscriber` and `SpeechTranscriber` for a usable
    /// Russian locale. Cancellation-aware: a cancelled check yields `notChecked`
    /// so a stale result never overwrites a newer one.
    static func check(localeIdentifier: String = "ru-RU") async -> WakeWordAvailability {
        var result = WakeWordAvailability(state: .checking)
        #if canImport(Speech)
        guard #available(iOS 26.0, *) else {
            result.state = .unsupportedOS
            result.reason = "требуется iPadOS 26 (SpeechAnalyzer/DictationTranscriber)"
            return result
        }
        result.apiAvailable = true

        let dictation = await moduleStatus(for: .dictation)
        if Task.isCancelled { return WakeWordAvailability() }
        if dictation.state == .available {
            result.state = .available
            result.russianSupported = true
            result.russianInstalled = true
            result.module = .dictation
            result.reason = "ready"
            return result
        }

        let speech = await moduleStatus(for: .speech)
        if Task.isCancelled { return WakeWordAvailability() }
        if speech.state == .available {
            result.state = .available
            result.russianSupported = true
            result.russianInstalled = true
            result.module = .speech
            result.reason = "ready"
            return result
        }

        // Neither is fully usable. Report the most informative reason.
        result.russianSupported = dictation.russianSupported || speech.russianSupported
        result.russianInstalled = dictation.russianInstalled || speech.russianInstalled
        if result.russianInstalled {
            result.state = .available
            result.module = dictation.russianInstalled ? .dictation : .speech
            result.reason = "ready"
        } else if result.russianSupported {
            result.state = .assetMissing
            result.reason = "русский голосовой ресурс не установлен (можно докачать в настройках)"
        } else {
            result.state = .unsupportedLocale
            result.reason = "устройство не предлагает русскую локаль для локального распознавания"
        }
        return result
        #else
        result.state = .failed
        result.reason = "Speech framework недоступен"
        return result
        #endif
    }

    /// Per-module locale status. Uses the asynchronous locale properties; the
    /// accesses are written so they compile whether the property is sync or
    /// async in a given SDK.
    private static func moduleStatus(for module: WakeWordModule) async -> (state: WakeWordAvailabilityState, russianSupported: Bool, russianInstalled: Bool) {
        #if canImport(Speech)
        guard #available(iOS 26.0, *) else { return (.unsupportedOS, false, false) }
        switch module {
        case .dictation:
            let supported = await DictationTranscriber.supportedLocales
            let installed = await DictationTranscriber.installedLocales
            let hasSupported = supported.contains { $0.identifier.hasPrefix("ru") }
            let hasInstalled = installed.contains { $0.identifier.hasPrefix("ru") }
            return (hasInstalled ? .available : (hasSupported ? .assetMissing : .unsupportedLocale),
                    hasSupported, hasInstalled)
        case .speech:
            // `isAvailable` is a hardware/model capability check; without it a
            // device that cannot run this model would look like a missing
            // locale. It is a synchronous Bool (Apple docs).
            guard SpeechTranscriber.isAvailable else {
                return (.unsupportedOS, false, false)
            }
            let supported = await SpeechTranscriber.supportedLocales
            let installed = await SpeechTranscriber.installedLocales
            let hasSupported = supported.contains { $0.identifier.hasPrefix("ru") }
            let hasInstalled = installed.contains { $0.identifier.hasPrefix("ru") }
            return (hasInstalled ? .available : (hasSupported ? .assetMissing : .unsupportedLocale),
                    hasSupported, hasInstalled)
        case .none:
            return (.failed, false, false)
        }
        #else
        return (.failed, false, false)
        #endif
    }
}

/// The real, local implementation for iPadOS 26+. It owns the activation
/// lifecycle, the asynchronous availability state and the echo guard, while the
/// audio capture itself stays with the existing, accepted path.
@MainActor
final class SpeechAnalyzerWakeWordService: WakeWordListening {
    private(set) var availability: WakeWordAvailability
    var onActivation: ((WakeWordActivation) -> Void)?
    var onAvailabilityChange: ((WakeWordAvailability) -> Void)?
    private(set) var isRunning = false
    private var preRoll = WakeWordPreRoll()
    private var echoGuard = WakeWordEchoGuard()
    /// Owns the probe so a newer check cancels a stale one and a stale result
    /// never overwrites the newer state.
    private var probeTask: Task<WakeWordAvailability, Never>?
    private var probeGeneration = 0

    init(availability: WakeWordAvailability = WakeWordAvailability()) {
        self.availability = availability
    }

    private func setAvailability(_ value: WakeWordAvailability) {
        availability = value
        onAvailabilityChange?(value)
    }

    /// Starts (or restarts) the asynchronous probe. A previous probe is
    /// cancelled and its result is ignored.
    func refreshAvailability() async {
        probeGeneration &+= 1
        let generation = probeGeneration
        probeTask?.cancel()
        setAvailability(WakeWordAvailability(state: .checking, reason: "checking"))
        let task = Task { await WakeWordProbe.check() }
        probeTask = task
        let result = await task.value
        // A newer probe or a cancellation makes this result stale.
        guard generation == probeGeneration, !task.isCancelled else { return }
        setAvailability(result)
    }

    func start() {
        guard availability.isUsable, !isRunning else { return }
        isRunning = true
        preRoll.clear()
        echoGuard.clear()
        onActivation?(.waiting)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        preRoll.clear()
        echoGuard.clear()
        onActivation?(.ignored(reason: "stopped"))
    }

    /// Notes that +ONE began speaking its own line (opens the echo window).
    func beginOwnSpeech(_ text: String, now: Double, duration: Double) {
        echoGuard.beginOwnSpeech(text, now: now, duration: duration)
    }

    /// Notes that +ONE finished speaking (keeps the tail window open).
    func endOwnSpeech(now: Double) {
        echoGuard.endOwnSpeech(now: now)
    }

    /// Feeds one recognized segment into the gate. Only a segment that begins
    /// with the name and carries a real command produces `.recognized`.
    func ingest(segment: String, ownSpeech: String? = nil, recentlyActivated: Bool = false, now: Double = 0) {
        guard isRunning else { return }
        if echoGuard.shouldIgnore(segment: segment, now: now) ||
            WakeWordGate.shouldIgnore(segment: segment, ownSpeech: ownSpeech,
                                      recentlyActivated: recentlyActivated) {
            onActivation?(.ignored(reason: "own-speech-or-echo"))
            return
        }
        guard WakeWordGate.startsWithName(segment) else { return }
        onActivation?(.detected)
        let command = WakeWordGate.command(afterNameIn: segment)
        guard !command.isEmpty else {
            onActivation?(.ignored(reason: "name-only"))
            return
        }
        onActivation?(.listening)
        onActivation?(.recognized(command))
        echoGuard.noteActivation(now: now)
    }
}
