import AVFoundation
import Foundation
import Speech

// MARK: - Speech recognition
//
// One bounded, button-driven recognition session. +ONE never listens
// continuously: every call to `start` opens the microphone, every final result
// or `stop`/`cancel` releases it. On-device recognition is preferred and no
// audio is ever written to disk. Network (Apple) recognition is only used when
// the caller explicitly allowed it after the person agreed.

enum SpeechRecognitionError: String, Error {
    case microphoneDenied
    case speechDenied
    case recognizerUnavailable
    case onDeviceUnavailable
    case audioEngine
    case builtInInputUnavailable
    case captureRouteMismatch
    case speechRouteMismatch
    case recognition

    var category: String { rawValue }
}

/// The honest, copyable state of the speech layer. It contains no transcript.
struct SpeechDiagnostics: Equatable {
    var microphone = "—"
    var speech = "—"
    var locale = "ru-RU"
    var localeAvailable = false
    var onDeviceAvailable = false
    var mode = "—"
    var engineRunning = false
    var tapInstalled = false
    var recognitionTaskActive = false
    var endedAudio = false
    var lastError = "none"
}

@MainActor
protocol SpeechRecognizing: AnyObject {
    func setEngineCheckpoint(_ checkpoint: @escaping (String) -> Void)
    var onTranscript: ((UUID, String, Bool) -> Void)? { get set }
    var onError: ((UUID, SpeechRecognitionError) -> Void)? { get set }
    var onSound: ((UUID, TimeInterval) -> Void)? { get set }
    var diagnostics: SpeechDiagnostics { get }

    /// Requests microphone and speech permission if needed. Throws when either
    /// is denied or the recognizer is unusable.
    func prepare() async throws
    /// Opens the microphone and begins one recognition session.
    func start(sessionID: UUID) throws
    /// Asks for the final result and closes the microphone.
    func stop()
    /// Abandons the current session immediately, ignoring its result.
    func cancel()
}

extension SpeechRecognizing {
    func setEngineCheckpoint(_ checkpoint: @escaping (String) -> Void) {}
}

@MainActor
final class SpeechRecognitionService: SpeechRecognizing {

    private let locale: Locale
    private let allowsNetworkRecognition: () -> Bool

    private lazy var recognizer = SFSpeechRecognizer(locale: locale)
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var sessionID: UUID?
    private var finalized = false
    private var tapInstalled = false

    private(set) var diagnostics = SpeechDiagnostics()
    var onTranscript: ((UUID, String, Bool) -> Void)?
    var onError: ((UUID, SpeechRecognitionError) -> Void)?
    var onSound: ((UUID, TimeInterval) -> Void)?

    init(localeIdentifier: String = "ru-RU",
         allowsNetworkRecognition: @escaping () -> Bool = { false }) {
        self.locale = Locale(identifier: localeIdentifier)
        self.allowsNetworkRecognition = allowsNetworkRecognition
        diagnostics.locale = localeIdentifier
    }

    private var usesOnDevice: Bool {
        recognizer?.supportsOnDeviceRecognition == true
    }

    /// The recognition mode +ONE is allowed to use. On-device is always
    /// preferred; network (Apple) recognition is only used when the person
    /// explicitly allowed it, and never silently.
    static func recognitionMode(supportsOnDevice: Bool, allowsNetwork: Bool) -> String? {
        if supportsOnDevice { return "on-device" }
        if allowsNetwork { return "network" }
        return nil
    }

    func prepare() async throws {
        _ = try await requestMicrophone()
        let speech = await requestSpeech()
        guard speech else {
            diagnostics.speech = "denied"
            diagnostics.lastError = SpeechRecognitionError.speechDenied.rawValue
            throw SpeechRecognitionError.speechDenied
        }
        guard let recognizer, recognizer.isAvailable else {
            diagnostics.localeAvailable = false
            diagnostics.lastError = SpeechRecognitionError.recognizerUnavailable.rawValue
            throw SpeechRecognitionError.recognizerUnavailable
        }
        diagnostics.localeAvailable = true
        diagnostics.onDeviceAvailable = recognizer.supportsOnDeviceRecognition
        if !recognizer.supportsOnDeviceRecognition && !allowsNetworkRecognition() {
            diagnostics.lastError = SpeechRecognitionError.onDeviceUnavailable.rawValue
            throw SpeechRecognitionError.onDeviceUnavailable
        }
    }

    func start(sessionID: UUID) throws {
        guard self.sessionID == nil else { throw SpeechRecognitionError.audioEngine }
        guard let recognizer, recognizer.isAvailable else {
            throw SpeechRecognitionError.recognizerUnavailable
        }
        let onDevice = recognizer.supportsOnDeviceRecognition
        if !onDevice && !allowsNetworkRecognition() {
            throw SpeechRecognitionError.onDeviceUnavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice
        if onDevice { request.taskHint = .dictation }
        self.request = request
        finalized = false
        self.sessionID = sessionID
        diagnostics.endedAudio = false
        diagnostics.mode = onDevice ? "on-device" : "network"
        diagnostics.lastError = "none"

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            cancel()
            throw SpeechRecognitionError.audioEngine
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request.append(buffer)
            // Only a timestamp crosses the audio callback boundary. No sample
            // buffers or sound levels are retained.
            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let count = Int(buffer.frameLength)
            var power: Float = 0
            var samples: Float = 0
            for index in stride(from: 0, to: count, by: 4) {
                let value = channel[index * buffer.stride]
                power += value * value
                samples += 1
            }
            guard power > samples * 0.000144 else { return }
            let instant = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self, self.sessionID == sessionID, !self.finalized else { return }
                self.onSound?(sessionID, instant)
            }
        }
        tapInstalled = true
        diagnostics.tapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            cancel()
            diagnostics.lastError = SpeechRecognitionError.audioEngine.rawValue
            throw SpeechRecognitionError.audioEngine
        }
        diagnostics.engineRunning = true

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let failed = error != nil
            Task { @MainActor in
                self?.handle(sessionID: sessionID, text: text, final: final, failed: failed)
            }
        }
        diagnostics.recognitionTaskActive = true
    }

    func stop() {
        guard sessionID != nil, !finalized else { return }
        finalized = true
        resetEngine()
        request?.endAudio()
        diagnostics.endedAudio = true
    }

    func cancel() {
        stop()
        sessionID = nil
        task?.cancel()
        task = nil
        diagnostics.recognitionTaskActive = false
        request = nil
        resetEngine()
    }

    private var engineCheckpoint: ((String) -> Void)?

    func setEngineCheckpoint(_ checkpoint: @escaping (String) -> Void) {
        engineCheckpoint = checkpoint
    }

    private func resetEngine() {
        let active = audioEngine.isRunning || tapInstalled
        if active { engineCheckpoint?("recognition-stop:before") }
        if audioEngine.isRunning { audioEngine.stop() }
        // A tap can only be removed once it was installed.
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        diagnostics.engineRunning = false
        diagnostics.tapInstalled = false
        if active { engineCheckpoint?("recognition-stop:after") }
    }

    private func handle(sessionID: UUID, text: String?, final: Bool, failed: Bool) {
        guard self.sessionID == sessionID else { return }
        if final, let text {
            stop()
            self.sessionID = nil
            task = nil
            diagnostics.recognitionTaskActive = false
            request = nil
            onTranscript?(sessionID, text, true)
            return
        }
        if failed {
            cancel()
            diagnostics.lastError = SpeechRecognitionError.recognition.rawValue
            onError?(sessionID, .recognition)
        } else if let text, !finalized {
            onTranscript?(sessionID, text, false)
        }
    }

    private func requestMicrophone() async throws -> Bool {
        let granted = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
        diagnostics.microphone = granted ? "granted" : "denied"
        guard granted else {
            diagnostics.lastError = SpeechRecognitionError.microphoneDenied.rawValue
            throw SpeechRecognitionError.microphoneDenied
        }
        return granted
    }

    private func requestSpeech() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        switch status {
        case .authorized: diagnostics.speech = "granted"; return true
        case .denied: diagnostics.speech = "denied"; return false
        case .restricted: diagnostics.speech = "restricted"; return false
        case .notDetermined: diagnostics.speech = "notDetermined"; return false
        @unknown default: diagnostics.speech = "unknown"; return false
        }
    }
}
