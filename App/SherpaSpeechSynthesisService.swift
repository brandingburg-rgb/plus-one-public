import AVFoundation
import Foundation

#if canImport(SherpaOnnxC)
import SherpaOnnxC
#endif

// MARK: - Local voice engine (Piper / sherpa-onnx)
//
// One `SpeechSynthesizing` conformer that speaks with the approved local
// `ru_RU-dmitri-medium` Piper model instead of AVSpeechSynthesizer. It is the
// second engine behind the same protocol, so the coordinator, the quiz and the
// settings screen need no special cases.
//
// The sherpa-onnx C API is only compiled in when its module is present:
// `#if canImport(SherpaOnnxC)`. The public build has no framework on its search
// path, so this file compiles to the factory alone and the app keeps using the
// Apple system voice. The private build adds the framework and the local voice.
//
// Rules the coordinator relies on:
//   * exactly one audio session — this class never activates or changes it;
//   * generation runs off the main thread, playback starts on the main thread;
//   * a new `speak` or a `stop` invalidates every in-flight generation so a late
//     callback can never speak stale text;
//   * `onFinish` fires once, after the last sample has been played.

enum LocalVoiceSynthesis {

    /// True when this binary was compiled with the sherpa-onnx runtime linkable.
    static var isCompiledIn: Bool {
        #if canImport(SherpaOnnxC)
        return true
        #else
        return false
        #endif
    }

    /// Why the local voice is or is not available right now, for diagnostics.
    enum Availability: Equatable {
        case ready(LocalVoiceFiles)
        /// Compiled without the runtime, or the approved model is not present.
        case unavailable(reason: String)

        var isReady: Bool { if case .ready = self { return true } else { return false } }
    }

    /// Resolves the local engine: runtime compiled in, then the approved model
    /// found and hash-verified on disk. The result is cached for the process so
    /// the 63 MB model is hashed once, not on every settings render.
    static func availability(spec: LocalVoiceSpec = .dmitri,
                             bundle: Bundle = .main,
                             applicationSupport: URL? = nil,
                             verifyHash: Bool = true) -> Availability {
        guard isCompiledIn else { return .unavailable(reason: "runtime-missing") }
        if verifyHash, applicationSupport == nil, bundle === Bundle.main,
           let cached = cachedAvailability {
            return cached
        }
        let resolved = resolve(spec: spec, bundle: bundle,
                              applicationSupport: applicationSupport, verifyHash: verifyHash)
        if verifyHash, applicationSupport == nil, bundle === Bundle.main {
            cachedAvailability = resolved
        }
        return resolved
    }

    /// Clears the cache; used by tests and after a model import.
    static func invalidateCache() { cachedAvailability = nil }

    private static var cachedAvailability: Availability?

    private static func resolve(spec: LocalVoiceSpec, bundle: Bundle,
                                applicationSupport: URL?, verifyHash: Bool) -> Availability {
        switch LocalVoiceLocator.locate(spec: spec, bundle: bundle,
                                        applicationSupport: applicationSupport,
                                        verifyHash: verifyHash) {
        case .ready(let files): return .ready(files)
        case .missing: return .unavailable(reason: "model-missing")
        case .wrongModel(let found): return .unavailable(reason: "model-mismatch:\(found)")
        }
    }
}

/// Builds the synthesizer the app should use. The local voice wins only when it
/// is compiled in, allowed by the user and has a verified model; otherwise the
/// Apple system voice is returned, so a fallback is normal and expected.
enum SpeechSynthesisFactory {
    static let localEnabledKey = "plusone.voice.localTTSEnabled"

    /// Reads the user's local-voice preference and builds the matching engine.
    /// Main-actor isolated because it constructs a `@MainActor` synthesizer.
    @MainActor
    static func makeFromDefaults(bundle: Bundle = .main,
                                 applicationSupport: URL? = nil) -> SpeechSynthesizing {
        let defaults = UserDefaults.standard
        // Default on: when the local voice is compiled in and the approved model
        // is present the person gets Дмитрий; otherwise the factory silently
        // falls back to the Apple system voice.
        let preferLocal = defaults.object(forKey: localEnabledKey) == nil
            ? true : defaults.bool(forKey: localEnabledKey)
        return make(preferLocal: preferLocal, bundle: bundle,
                    applicationSupport: applicationSupport)
    }

    @MainActor
    static func make(preferLocal: Bool = true,
                     spec: LocalVoiceSpec = .dmitri,
                     bundle: Bundle = .main,
                     applicationSupport: URL? = nil,
                     verifyHash: Bool = true) -> SpeechSynthesizing {
        #if canImport(SherpaOnnxC)
        if preferLocal,
           case .ready(let files) = LocalVoiceSynthesis.availability(
               spec: spec, bundle: bundle, applicationSupport: applicationSupport,
               verifyHash: verifyHash) {
            return SherpaSpeechSynthesisService(spec: spec, files: files)
        }
        #endif
        return SpeechSynthesisService()
    }
}

#if canImport(SherpaOnnxC)

/// Owns the C engine and does the blocking synthesis off the main thread. It is
/// deliberately not actor-isolated: the audio engine and its buffers never
/// touch UI state, and the service re-enters the main actor to play.
private final class SherpaTtsEngine: @unchecked Sendable {

    private let spec: LocalVoiceSpec
    private let files: LocalVoiceFiles
    /// Guards lazy engine creation and the engine pointer itself.
    private let lock = NSLock()
    private var engine: OpaquePointer?

    enum Outcome {
        case success(samples: [Float], sampleRate: Int)
        case failure(String)
    }

    init(spec: LocalVoiceSpec, files: LocalVoiceFiles) {
        self.spec = spec
        self.files = files
    }

    deinit {
        if let engine { SherpaOnnxDestroyOfflineTts(engine) }
    }

    func generate(_ text: String, speed: Float) -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        guard let engine = engine ?? makeEngine() else {
            return .failure("local-engine-unavailable")
        }
        self.engine = engine
        var config = SherpaOnnxGenerationConfig(
            silence_scale: 0.2, speed: speed, sid: 0,
            reference_audio: nil, reference_audio_len: 0, reference_sample_rate: 0,
            reference_text: nil, num_steps: 1, extra: nil)
        let audio: UnsafePointer<SherpaOnnxGeneratedAudio>? = withUnsafePointer(to: &config) { pointer in
            text.withCString { cString in
                SherpaOnnxOfflineTtsGenerateWithConfig(engine, cString, pointer, nil, nil)
            }
        }
        guard let audio else { return .failure("local-generation-failed") }
        defer { SherpaOnnxDestroyOfflineTtsGeneratedAudio(audio) }
        let count = Int(audio.pointee.n)
        let sampleRate = Int(audio.pointee.sample_rate)
        guard count > 0, let samples = audio.pointee.samples else {
            return .failure("local-generation-empty")
        }
        return .success(samples: Array(UnsafeBufferPointer(start: samples, count: count)),
                        sampleRate: sampleRate)
    }

    /// Creates the engine once, keeping every C string alive across the call.
    private func makeEngine() -> OpaquePointer? {
        let model = files.model.path
        let tokens = files.tokens.path
        let dataDir = files.dataDir.path
        return model.withCString { modelPtr in
            tokens.withCString { tokensPtr in
                dataDir.withCString { dataDirPtr in
                    "cpu".withCString { providerPtr in
                        let vits = SherpaOnnxOfflineTtsVitsModelConfig(
                            model: modelPtr, lexicon: nil, tokens: tokensPtr, data_dir: dataDirPtr,
                            noise_scale: 0.667, noise_scale_w: 0.8, length_scale: 1.0,
                            dict_dir: nil)
                        let modelConfig = SherpaOnnxOfflineTtsModelConfig(
                            vits: vits, num_threads: 2, debug: 0, provider: providerPtr,
                            matcha: SherpaOnnxOfflineTtsMatchaModelConfig(),
                            kokoro: SherpaOnnxOfflineTtsKokoroModelConfig(),
                            kitten: SherpaOnnxOfflineTtsKittenModelConfig(),
                            zipvoice: SherpaOnnxOfflineTtsZipvoiceModelConfig(),
                            pocket: SherpaOnnxOfflineTtsPocketModelConfig(),
                            supertonic: SherpaOnnxOfflineTtsSupertonicModelConfig())
                        var config = SherpaOnnxOfflineTtsConfig(
                            model: modelConfig, rule_fsts: nil, max_num_sentences: 1,
                            rule_fars: nil, silence_scale: 0.2)
                        return withUnsafePointer(to: &config) { SherpaOnnxCreateOfflineTts($0) }
                    }
                }
            }
        }
    }
}

/// Speaks through the approved local Piper model with the statically linked
/// sherpa-onnx runtime.
@MainActor
final class SherpaSpeechSynthesisService: NSObject, SpeechSynthesizing, AVAudioPlayerDelegate {

    private let spec: LocalVoiceSpec
    private let engine: SherpaTtsEngine

    /// Serialises blocking generation and keeps exactly one engine alive.
    private let queue = DispatchQueue(label: "app.plusone.tts.local", qos: .userInitiated)

    private var player: AVAudioPlayer?
    /// Bumped by every new request or stop; a generation whose id no longer
    /// matches is dropped instead of spoken.
    private var generation = 0

    private(set) var isSpeaking = false

    var onStart: (() -> Void)?
    var onFinish: (() -> Void)?
    var onFailure: ((String) -> Void)?

    var voiceDescription: String { "\(spec.identifier)/local" }

    /// Names the engine that really spoke, so diagnostics never hide a fallback.
    var engineLabel: String { spec.displayName }

    var displayLabel: String { "\(spec.displayName) · \(spec.voiceIdentifier)" }

    init(spec: LocalVoiceSpec = .dmitri, files: LocalVoiceFiles) {
        self.spec = spec
        self.engine = SherpaTtsEngine(spec: spec, files: files)
        super.init()
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { onFailure?("empty-text"); return }
        stop()
        generation += 1
        let id = generation
        let defaults = UserDefaults.standard
        let rate = defaults.object(forKey: SpeechSynthesisService.rateKey) == nil
            ? 1 : min(1.2, max(0.85, defaults.double(forKey: SpeechSynthesisService.rateKey)))
        isSpeaking = true
        let engine = self.engine
        queue.async {
            let result = engine.generate(trimmed, speed: Float(rate))
            Task { @MainActor [weak self] in
                guard let self, self.generation == id else { return }  // superseded: drop
                switch result {
                case .success(let samples, let sampleRate):
                    self.play(samples: samples, sampleRate: sampleRate, id: id)
                case .failure(let reason):
                    self.isSpeaking = false
                    self.onFailure?(reason)
                }
            }
        }
    }

    func stop() {
        generation += 1
        player?.stop()
        player = nil
        // Match AVSpeechSynthesizer, whose `isSpeaking` is false right after a
        // stop: the coordinator checks it to wait out an interrupted turn.
        isSpeaking = false
    }

    // MARK: Playback (main actor only)

    private func play(samples: [Float], sampleRate: Int, id: Int) {
        guard generation == id else { return }
        let data = WaveWriter.pcm16Mono(samples: PcmLevel.aligned(samples), sampleRate: sampleRate)
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.prepareToPlay()
            guard player.play() else {
                isSpeaking = false
                onFailure?("local-playback-failed")
                return
            }
            self.player = player
            onStart?()
        } catch {
            isSpeaking = false
            onFailure?("local-playback-error:\((error as NSError).code)")
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let identity = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == identity else { return }
            self.player = nil
            self.isSpeaking = false
            if flag { self.onFinish?() } else { self.onFailure?("local-playback-incomplete") }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let identity = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == identity else { return }
            self.player = nil
            self.isSpeaking = false
            self.onFailure?("local-playback-decode")
        }
    }
}
#endif
