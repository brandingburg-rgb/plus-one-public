import AVFoundation
import Foundation

// MARK: - Audio session
//
// The music WebView and the voice layer share one process-wide audio session.
// Music owns the shared configuration across voice turns. The per-turn path
// remains available for comparison and for the temporary-pause fallback.

/// The parameters +ONE remembers so it can put the session back exactly as it
/// found it. The strings mirror the AVAudioSession values for diagnostics.
struct AudioSessionSnapshot: Equatable {
    var category: String
    var mode: String
    var options: [String]
    var text: String { "\(category)/\(mode) [\(options.joined(separator: ","))] active=unobservable" }

    static let unknown = AudioSessionSnapshot(
        category: "unknown", mode: "unknown", options: [])
}

@MainActor
protocol VoiceAudioSessionControlling: AnyObject {
    /// The session configuration right now, before any voice change.
    var current: AudioSessionSnapshot { get }
    /// Switches to a record-capable configuration for the voice turn and
    /// remembers the previous one.
    func activateForVoice() throws
    func validateCaptureRoute() throws
    func activateForSpeech() throws
    func activateForSpeech(preservingCaptureCategory: Bool) throws
    /// Returns the session to the configuration captured before the voice turn.
    func restore(reactivate: Bool) -> Bool
    func restore(reactivate: Bool, checkpoint: (String) -> Void) -> Bool
    /// The real input/output route after the voice change, for the report.
    var routeReport: String { get }
    var musicSessionBefore: String { get }
    var musicSessionAfter: String { get }
    var restoreError: String { get }
    var ownsMusicSession: Bool { get }
    var lifecycleReport: String { get }
    var sampleRate: Int { get }
    func prepareMusicSession() throws
    func endMusicSession(reason: String)
    func invalidateActivation(reason: String)
    func updateRouteExpectation()
}

extension VoiceAudioSessionControlling {
    var ownsMusicSession: Bool { false }
    var lifecycleReport: String { "audioSessionStrategy=restore-per-turn" }
    var sampleRate: Int { 0 }
    func prepareMusicSession() throws {}
    func endMusicSession(reason: String) {}
    func invalidateActivation(reason: String) {}
    func updateRouteExpectation() {}

    func restore(reactivate: Bool, checkpoint: (String) -> Void) -> Bool {
        restore(reactivate: reactivate)
    }
    func activateForSpeech(preservingCaptureCategory: Bool) throws {
        try activateForSpeech()
    }
}

extension VoiceAudioSessionControlling {
    func validateCaptureRoute() throws {}
}

@MainActor
final class SystemVoiceAudioSession: VoiceAudioSessionControlling {

    private let session = AVAudioSession.sharedInstance()
    private var saved: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions, AVAudioSessionPortDescription?)?
    private(set) var musicSessionBefore = "—"
    private(set) var musicSessionAfter = "—"
    private(set) var restoreError = "none"
    private var expectsBluetooth = false
    private let sharedOptions: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .mixWithOthers]
    private(set) var ownsMusicSession = false
    // AVAudioSession has no public active getter. This models our last request.
    private var activationRequested = false
    private var generation = 0
    private var categoryTransitions = 0
    private var activations = 0
    private var deactivations = 0
    private var inputTransitions = 0
    private var releaseReason = "none"
    private var musicRateBefore = 0
    var sampleRate: Int { Int(session.sampleRate) }

    var lifecycleReport: String {
        "audioSessionStrategy=\(ownsMusicSession ? "persistent" : "restore-per-turn") audioSessionOwner=\(ownsMusicSession ? "music" : (saved != nil ? "voice" : "none")) audioSessionGeneration=\(generation) audioSessionPrepared=\(ownsMusicSession && activationRequested && hasSharedConfiguration) activationRequested=\(activationRequested) categoryTransitionCount=\(categoryTransitions) activationCount=\(activations) deactivationCount=\(deactivations) inputTransitionCount=\(inputTransitions) sampleRateBefore=\(musicRateBefore) currentSampleRate=\(Int(session.sampleRate)) sessionReleaseReason=\(releaseReason)"
    }

    private var hasSharedConfiguration: Bool {
        session.category == .playAndRecord && session.mode == .default && session.categoryOptions == sharedOptions
    }

    var current: AudioSessionSnapshot {
        Self.snapshot(of: session)
    }

    var routeReport: String {
        let inputs = session.currentRoute.inputs.map { $0.portType.rawValue }
        let outputs = session.currentRoute.outputs.map { $0.portType.rawValue }
        let a2dp = session.currentRoute.outputs.contains { $0.portType == .bluetoothA2DP }
        let available = session.availableInputs?.map { $0.portType.rawValue }.joined(separator: "|") ?? "—"
        let preferred = session.preferredInput?.portType.rawValue ?? "—"
        return "in=\(inputs.joined(separator: "|")) out=\(outputs.joined(separator: "|")) requested=\(AVAudioSession.Port.builtInMic.rawValue) preferred=\(preferred) available=\(available) a2dp=\(a2dp) sampleRate=\(Int(session.sampleRate))"
    }

    func activateForVoice() throws {
        if ownsMusicSession {
            try prepareMusicSession()
            try selectBuiltInInput()
            return
        }
        saveIfNeeded()
        try configureSharedSession()
        try requestActive(true)
        try selectBuiltInInput()
    }

    func prepareMusicSession() throws {
        let hadOwner = ownsMusicSession
        saveIfNeeded()
        do {
            if !hasSharedConfiguration {
                try configureSharedSession()
                try requestActive(true)
            } else if !activationRequested || !hadOwner {
                try requestActive(true)
            }
            try validateOutput()
            if !hadOwner {
                generation += 1
                releaseReason = "none"
            }
            ownsMusicSession = true
        } catch {
            if !hadOwner { _ = restore(reactivate: false) }
            throw error
        }
    }

    func endMusicSession(reason: String) {
        guard ownsMusicSession else { return }
        releaseReason = reason
        ownsMusicSession = false
        _ = restore(reactivate: false)
    }

    func invalidateActivation(reason: String) {
        guard ownsMusicSession else { return }
        activationRequested = false
        releaseReason = reason
    }

    func updateRouteExpectation() {
        guard ownsMusicSession else { return }
        expectsBluetooth = session.currentRoute.outputs.contains { $0.portType == .bluetoothA2DP }
    }

    private func configureSharedSession() throws {
        guard !hasSharedConfiguration else { return }
        try configureCategory(.playAndRecord, mode: .default, options: sharedOptions)
    }

    private func configureCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                                   options: AVAudioSession.CategoryOptions) throws {
        try session.setCategory(category, mode: mode, options: options)
        categoryTransitions += 1
    }

    private func requestActive(_ active: Bool) throws {
        if active {
            try session.setActive(true)
            activations += 1
        } else {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            deactivations += 1
        }
        activationRequested = active
    }

    private func selectBuiltInInput() throws {
        if ownsMusicSession, session.currentRoute.inputs.map(\.portType) == [.builtInMic] { return }
        guard let microphone = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
            throw SpeechRecognitionError.builtInInputUnavailable
        }
        if session.preferredInput?.uid != microphone.uid { try selectInput(microphone) }
    }

    private func selectInput(_ input: AVAudioSessionPortDescription?) throws {
        try session.setPreferredInput(input)
        inputTransitions += 1
    }

    static func supportsCapture(inputs: [AVAudioSession.Port], outputs: [AVAudioSession.Port],
                                expectsBluetooth: Bool) -> Bool {
        inputs == [.builtInMic] && !outputs.contains(.bluetoothHFP) &&
            (!expectsBluetooth || outputs.contains(.bluetoothA2DP))
    }

    func validateCaptureRoute() throws {
        guard Self.supportsCapture(inputs: session.currentRoute.inputs.map(\.portType),
                                   outputs: session.currentRoute.outputs.map(\.portType),
                                   expectsBluetooth: expectsBluetooth) else {
            throw SpeechRecognitionError.captureRouteMismatch
        }
    }

    func activateForSpeech() throws {
        try activateForSpeech(preservingCaptureCategory: false)
    }

    func activateForSpeech(preservingCaptureCategory: Bool) throws {
        if ownsMusicSession {
            try prepareMusicSession()
            return
        }
        saveIfNeeded()
        if !preservingCaptureCategory || session.category != .playAndRecord {
            try configureCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try requestActive(true)
        try validateOutput()
    }

    private func validateOutput() throws {
        let outputs = session.currentRoute.outputs.map(\.portType)
        if outputs.isEmpty || outputs.contains(.bluetoothHFP) || (expectsBluetooth && !outputs.contains(.bluetoothA2DP)) {
            throw SpeechRecognitionError.speechRouteMismatch
        }
    }

    private func saveIfNeeded() {
        guard saved == nil else { return }
        expectsBluetooth = session.currentRoute.outputs.contains {
            [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType)
        }
        saved = (session.category, session.mode, session.categoryOptions, session.preferredInput)
        musicRateBefore = Int(session.sampleRate)
        musicSessionBefore = current.text
        musicSessionAfter = "—"
        restoreError = "none"
    }

    func restore(reactivate: Bool) -> Bool {
        restore(reactivate: reactivate) { _ in }
    }

    func restore(reactivate: Bool, checkpoint: (String) -> Void) -> Bool {
        guard let saved else { return true }
        var errors: [String] = []
        if session.category == .playAndRecord, session.preferredInput?.uid != saved.3?.uid {
            checkpoint("preferredInput:before")
            do { try selectInput(saved.3) }
            catch { errors.append("input:\((error as NSError).code)") }
            checkpoint("preferredInput:after")
        }
        // Keep the shared session active when returning it to WebKit. Apple's
        // deactivation contract can stop audio objects in the process.
        if !reactivate {
            checkpoint("setActive(false):before")
            do { try requestActive(false) }
            catch { errors.append("deactivate:\((error as NSError).code)") }
            checkpoint("setActive(false):after")
        }
        var restoredCategory = session.category == saved.0 && session.mode == saved.1 && session.categoryOptions == saved.2
        var activated = !reactivate
        if !restoredCategory {
            checkpoint("setCategory:before")
            do {
                try configureCategory(saved.0, mode: saved.1, options: saved.2)
                restoredCategory = true
            } catch {
                errors.append("category:\((error as NSError).code)")
            }
            checkpoint("setCategory:after")
        }
        if reactivate && restoredCategory {
            checkpoint("setActive(true):before")
            do { try requestActive(true); activated = true }
            catch { errors.append("activate:\((error as NSError).code)") }
            checkpoint("setActive(true):after")
        }
        musicSessionAfter = current.text
        restoreError = errors.isEmpty ? "none" : errors.joined(separator: ",")
        let restored = restoredCategory && activated && errors.isEmpty
        if restored { self.saved = nil }
        return restored
    }

    private static func snapshot(of session: AVAudioSession) -> AudioSessionSnapshot {
        AudioSessionSnapshot(
            category: session.category.rawValue,
            mode: session.mode.rawValue,
            options: ["raw=\(session.categoryOptions.rawValue)"] + optionNames(session.categoryOptions)
        )
    }

    private static func optionNames(_ options: AVAudioSession.CategoryOptions) -> [String] {
        var names: [String] = []
        if options.contains(.mixWithOthers) { names.append("mixWithOthers") }
        if options.contains(.duckOthers) { names.append("duckOthers") }
        if options.contains(.allowBluetoothA2DP) { names.append("allowBluetoothA2DP") }
        if options.contains(.defaultToSpeaker) { names.append("defaultToSpeaker") }
        if options.contains(.interruptSpokenAudioAndMixWithOthers) { names.append("interruptSpokenAudioAndMixWithOthers") }
        return names.sorted()
    }

}

