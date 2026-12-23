import AVFoundation
import Foundation
import Speech
import CoreMedia

// MARK: - Speech recognition
//
// The button-driven session and opt-in foreground wake listening share
// one microphone tap. Wake listening always uses local speech recognition.
// Audio stays in memory. Manual recognition can use Apple's network service
// when the user has explicitly allowed it.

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
/// Tap-local meter. The callback never waits on the UI or retains audio.
final class InputPulse: @unchecked Sendable {
    struct Window: Encodable {
        var backgroundRMS: Double?
        var speechWindowRMS: Double?
        var peakDBFS: Double?
    }
    private struct Bin {
        var stamp = 0.0
        var power = 0.0
        var peak = 0.0
    }
    private var bins = Array(repeating: Bin(), count: 256)
    private var index = 0

    struct Reading: Encodable {
        var window: Window?
        var sampleRate: Double?
        var channels: UInt32?
        var buffers = 0
        var lastUptime: Double?
        var meanDB: Double?
        func stalled(since start: Double, now: Double) -> Bool {
            now - max(start, lastUptime ?? start) >= 3
        }
    }
    private let lock = NSLock()
    private var reading = Reading()
    func sample(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        var peak = 0.0
        var power: Double?
        if let first = buffer.floatChannelData?[0] {
            var total = 0.0
            var count = 0
            for i in 0..<Int(buffer.frameLength) {
                let value = Double(first[i * buffer.stride])
                peak = max(peak, abs(value))
                total += value * value
                count += 1
            }
            if total.isFinite { power = 10 * log10(max(1e-10, total / Double(count))) }
        }
        guard lock.try() else { return }
        defer { lock.unlock() }
        reading.buffers += 1
        let now = ProcessInfo.processInfo.systemUptime
        reading.lastUptime = now
        reading.sampleRate = buffer.format.sampleRate
        reading.channels = buffer.format.channelCount
        if let power {
            bins[index] = Bin(stamp: now, power: pow(10, power / 10), peak: peak)
            index = (index + 1) % bins.count
        }
        if let power { reading.meanDB = (reading.meanDB ?? power) * 0.9 + power * 0.1 }
    }

    func snapshot() -> Reading {
        lock.lock()
        defer { lock.unlock() }
        var result = reading
        guard let now = reading.lastUptime else { return result }
        var recent = 0.0, baseline = 0.0, peak = 0.0
        var count = 0, prior = 0
        for bin in bins where bin.stamp > 0 && now - bin.stamp < 3 {
            if now - bin.stamp < 1.2 {
                recent += bin.power
                count += 1
                peak = max(peak, bin.peak)
            } else {
                baseline += bin.power
                prior += 1
            }
        }
        result.window = Window(backgroundRMS: prior > 0 ? 10 * log10(baseline / Double(prior)) : nil,
                               speechWindowRMS: count > 0 ? 10 * log10(recent / Double(count)) : nil,
                               peakDBFS: count > 0 ? 20 * log10(max(peak, 1e-5)) : nil)
        return result
    }
}

struct SpeechDiagnostics: Equatable {
    var microphone = "—"
    var speech = "—"
    var locale = "ru-RU"
    var localeAvailable = false
    var onDeviceAvailable = false
    var mode = "—"
    var engineRunning = false
    var tapInstalled = false
    var voiceProcessing: Bool?
    var voiceProcessingMode = "standard"
    var voiceProcessingFallback = "none"
    var contextHints = false
    var recognitionTaskActive = false
    var endedAudio = false
    var lastError = "none"
}

struct WakeSegment {
    let text: String
    let final: Bool
    var start: Double? = nil
    var end: Double? = nil
}

@MainActor
protocol SpeechRecognizing: AnyObject {
    var inputReading: InputPulse.Reading? { get }
    func startWake(module: WakeWordModule, result: @escaping (WakeSegment) -> Void,
                   failure: @escaping () -> Void) async throws
    func stopWake()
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
    func start(sessionID: UUID, requiresOnDevice: Bool) throws
    /// Asks for the final result and closes the microphone.
    func stop()
    /// Abandons the current session immediately, ignoring its result.
    func cancel()
}

extension SpeechRecognizing {
    var inputReading: InputPulse.Reading? { nil }
    func startWake(module: WakeWordModule, result: @escaping (WakeSegment) -> Void,
                   failure: @escaping () -> Void) async throws { throw SpeechRecognitionError.onDeviceUnavailable }
    func stopWake() {}
    func setEngineCheckpoint(_ checkpoint: @escaping (String) -> Void) {}
    func start(sessionID: UUID, requiresOnDevice: Bool) throws { try start(sessionID: sessionID) }
}

@MainActor
final class SpeechRecognitionService: SpeechRecognizing {
    private var pulse = InputPulse()
    var inputReading: InputPulse.Reading? { pulse.snapshot() }

    private let locale: Locale
    private let allowsNetworkRecognition: () -> Bool
    private let processing: () -> MicrophoneProcessing

    private lazy var recognizer = SFSpeechRecognizer(locale: locale)
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var sessionID: UUID?
    private var finalized = false
    private var tapInstalled = false
    private var wakePipeline: AnyObject?
    private var wakeID: UUID?

    private(set) var diagnostics = SpeechDiagnostics()
    var onTranscript: ((UUID, String, Bool) -> Void)?
    var onError: ((UUID, SpeechRecognitionError) -> Void)?
    var onSound: ((UUID, TimeInterval) -> Void)?

    init(localeIdentifier: String = "ru-RU",
         allowsNetworkRecognition: @escaping () -> Bool = { false },
         processing: @escaping () -> MicrophoneProcessing = { .standard }) {
        self.locale = Locale(identifier: localeIdentifier)
        self.allowsNetworkRecognition = allowsNetworkRecognition
        self.processing = processing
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
        try start(sessionID: sessionID, requiresOnDevice: false)
    }

    func start(sessionID: UUID, requiresOnDevice: Bool) throws {
        guard self.sessionID == nil, wakeID == nil else { throw SpeechRecognitionError.audioEngine }
        guard let recognizer, recognizer.isAvailable else {
            throw SpeechRecognitionError.recognizerUnavailable
        }
        let onDevice = recognizer.supportsOnDeviceRecognition
        if !onDevice && (requiresOnDevice || !allowsNetworkRecognition()) {
            throw SpeechRecognitionError.onDeviceUnavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.contextualStrings = ["Плюсик", "Эминем", "Eminem", "караоке", "Рианну", "Rihanna"]
        diagnostics.contextHints = true
        request.requiresOnDeviceRecognition = onDevice
        if onDevice { request.taskHint = .dictation }
        self.request = request
        finalized = false
        self.sessionID = sessionID
        diagnostics.endedAudio = false
        diagnostics.mode = onDevice ? "on-device" : "network"
        diagnostics.lastError = "none"

        configureVoiceProcessing()
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            cancel()
            throw SpeechRecognitionError.audioEngine
        }
        let meter = InputPulse()
        pulse = meter
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            meter.sample(buffer)
            request.append(buffer)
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

    func startWake(module: WakeWordModule, result: @escaping (WakeSegment) -> Void,
                   failure: @escaping () -> Void) async throws {
        guard #available(iOS 26.0, *), sessionID == nil, wakeID == nil else {
            throw SpeechRecognitionError.onDeviceUnavailable
        }
        let id = UUID()
        wakeID = id
        do {
            _ = try await requestMicrophone()
            let pipeline = try await LocalWakeTranscription.make(module: module)
            guard wakeID == id, !Task.isCancelled else { pipeline.stop(); throw CancellationError() }
            wakePipeline = pipeline
            try await pipeline.run(result: { [weak self] segment in
                guard self?.wakeID == id else { return }
                result(segment)
            }, failure: { [weak self] in
                guard self?.wakeID == id else { return }
                self?.stopWake()
                failure()
            })
            guard wakeID == id, !Task.isCancelled else { pipeline.stop(); throw CancellationError() }
            configureVoiceProcessing()
            let input = audioEngine.inputNode
            diagnostics.contextHints = pipeline.contextHints
            let hardware = input.outputFormat(forBus: 0)
            guard hardware.sampleRate > 0, hardware.channelCount > 0 else { throw SpeechRecognitionError.audioEngine }
            let sink = try pipeline.sink(hardware: hardware)
            let meter = InputPulse()
            pulse = meter
            input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { buffer, _ in
                meter.sample(buffer)
                sink.append(buffer)
            }
            tapInstalled = true
            diagnostics.tapInstalled = true
            audioEngine.prepare()
            try audioEngine.start()
            diagnostics.engineRunning = true
            diagnostics.recognitionTaskActive = true
            diagnostics.mode = "wake-on-device"
            diagnostics.localeAvailable = true
            diagnostics.onDeviceAvailable = true
            diagnostics.speech = "local-analyzer"
            diagnostics.lastError = "none"
        } catch {
            if wakeID == id { stopWake() }
            throw error
        }
    }

    func stopWake() {
        guard wakeID != nil else { return }
        wakeID = nil
        resetEngine()
        if #available(iOS 26.0, *), let pipeline = wakePipeline as? LocalWakeTranscription { pipeline.stop() }
        wakePipeline = nil
        diagnostics.recognitionTaskActive = false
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

    /// Build 31 (P2): applies the person's microphone mode to the single input
    /// node. The system Voice Processing I/O chain (acoustic echo cancellation,
    /// noise suppression, automatic gain control) must be enabled before any tap
    /// or format is read. It always runs inside a safe fallback: a failure never
    /// breaks recognition, it only records why and returns to the standard path.
    private func configureVoiceProcessing() {
        let mode = processing()
        let input = audioEngine.inputNode
        diagnostics.voiceProcessingMode = mode.rawValue
        let wanted = MicrophoneProcessingPolicy.usesVoiceProcessing(
            mode: mode, inputIsBluetooth: Self.inputIsBluetooth)
        guard wanted else {
            if input.isVoiceProcessingEnabled { try? input.setVoiceProcessingEnabled(false) }
            diagnostics.voiceProcessing = input.isVoiceProcessingEnabled
            diagnostics.voiceProcessingFallback = "none"
            return
        }
        do {
            try input.setVoiceProcessingEnabled(true)
            if #available(iOS 17.0, *), mode == .enhanced {
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                    enableAdvancedDucking: true, duckingLevel: .mid)
            }
            diagnostics.voiceProcessingFallback = "none"
        } catch {
            // Return to the familiar path instead of leaving the engine in a
            // half-configured voice state.
            try? input.setVoiceProcessingEnabled(false)
            diagnostics.voiceProcessingFallback = MicrophoneProcessingPolicy
                .fallsBackToStandardOnFailure(mode) ? "standard" : "none"
        }
        diagnostics.voiceProcessing = input.isVoiceProcessingEnabled
    }

    /// The capture route can be a Bluetooth headset only when the system selected
    /// it; +ONE itself always asks for the built-in input, so a Bluetooth
    /// speaker stays on A2DP and is never forced into the hands-free profile.
    private static var inputIsBluetooth: Bool {
        AVAudioSession.sharedInstance().currentRoute.inputs.contains {
            $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE
        }
    }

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

@available(iOS 26.0, *)
private final class WakePCMSink: @unchecked Sendable {
    private let format: AVAudioFormat
    private let converter: AVAudioConverter
    private let output: AsyncStream<AnalyzerInput>.Continuation

    init(hardware: AVAudioFormat, format: AVAudioFormat,
         output: AsyncStream<AnalyzerInput>.Continuation) throws {
        guard let converter = AVAudioConverter(from: hardware, to: format) else {
            throw SpeechRecognitionError.audioEngine
        }
        self.format = format
        self.converter = converter
        self.output = output
    }

    // Only the serial input tap uses the converter. Each yielded buffer
    // belongs to a bounded stream and never aliases the hardware buffer.
    func append(_ input: AVAudioPCMBuffer) {
        guard input.frameLength > 0 else { return }
        let count = ceil(Double(input.frameLength) * format.sampleRate / input.format.sampleRate) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        var fed = false
        let status = converter.convert(to: converted, error: nil) { _, state in
            state.pointee = fed ? .noDataNow : .haveData
            if fed { return nil }
            fed = true
            return input
        }
        guard status != .error, converted.frameLength > 0 else { return }
        if case .dropped = output.yield(AnalyzerInput(buffer: converted)) {
            // A missing PCM span could splice unrelated words into a command.
            // Fail closed on backlog and release the microphone.
            output.finish()
        }
    }
}

@available(iOS 26.0, *)
@MainActor
private final class LocalWakeTranscription {
    private let analyzer: SpeechAnalyzer
    private let format: AVAudioFormat
    private let stream = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(24))
    private let consume: (@escaping (WakeSegment) -> Void) async throws -> Void
    private var results: Task<Void, Never>?

    private init(analyzer: SpeechAnalyzer, format: AVAudioFormat,
                 consume: @escaping (@escaping (WakeSegment) -> Void) async throws -> Void) {
        self.analyzer = analyzer
        self.format = format
        self.consume = consume
    }

    private(set) var contextHints = false

    static func make(module: WakeWordModule) async throws -> LocalWakeTranscription {
        let modules: [any SpeechModule]
        let consume: (@escaping (WakeSegment) -> Void) async throws -> Void
        if module == .dictation {
            guard let installed = await DictationTranscriber.installedLocales.first(where: {
                $0.identifier.hasPrefix("ru")
            }) else { throw SpeechRecognitionError.onDeviceUnavailable }
            // Use the long form for party listening. Frequent finalization
            // lets the wake gate act on a phrase without stopping the stream.
            let preset = DictationTranscriber.Preset.progressiveLongDictation
            let transcriber = DictationTranscriber(locale: installed, contentHints: preset.contentHints,
                transcriptionOptions: preset.transcriptionOptions,
                reportingOptions: preset.reportingOptions.union([.frequentFinalization]),
                attributeOptions: preset.attributeOptions)
            modules = [transcriber]
            consume = { emit in
                for try await item in transcriber.results { emit(WakeSegment(text: String(item.text.characters), final: item.isFinal, start: item.range.start.seconds, end: item.range.end.seconds)) }
            }
        } else {
            guard SpeechTranscriber.isAvailable,
                  let installed = await SpeechTranscriber.installedLocales.first(where: {
                      $0.identifier.hasPrefix("ru")
                  }) else { throw SpeechRecognitionError.onDeviceUnavailable }
            let transcriber = SpeechTranscriber(locale: installed, preset: .progressiveTranscription)
            modules = [transcriber]
            consume = { emit in
                for try await item in transcriber.results { emit(WakeSegment(text: String(item.text.characters), final: item.isFinal, start: item.range.start.seconds, end: item.range.end.seconds)) }
            }
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
            throw SpeechRecognitionError.audioEngine
        }
        let analyzer = SpeechAnalyzer(modules: modules)
        let pipeline = LocalWakeTranscription(analyzer: analyzer, format: format, consume: consume)
        if module == .dictation {
            let context = AnalysisContext()
            context.contextualStrings[.general] = ["Плюсик", "Эй Плюсик", "Рианну", "Rihanna", "Эминем", "караоке"]
            do {
                try await analyzer.setContext(context)
                pipeline.contextHints = true
            } catch { try Task.checkCancellation() }
        }
        try await analyzer.prepareToAnalyze(in: format)
        return pipeline
    }

    func sink(hardware: AVAudioFormat) throws -> WakePCMSink {
        try WakePCMSink(hardware: hardware, format: format, output: stream.continuation)
    }

    func run(result: @escaping (WakeSegment) -> Void, failure: @escaping @MainActor () -> Void) async throws {
        try await analyzer.start(inputSequence: stream.stream)
        try Task.checkCancellation()
        let consume = self.consume
        results = Task {
            do { try await consume(result) } catch {}
            if !Task.isCancelled { failure() }
        }
        stream.continuation.onTermination = { @Sendable reason in
            if case .finished = reason {
                Task { @MainActor in failure() }
            }
        }
    }

    func stop() {
        results?.cancel()
        stream.continuation.onTermination = nil
        stream.continuation.finish()
        let analyzer = self.analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }
}
