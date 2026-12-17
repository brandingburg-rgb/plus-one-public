import AVFoundation
import Foundation

// MARK: - Speech synthesis
//
// A thin, honest wrapper over AVSpeechSynthesizer. It picks one real installed
// Russian voice (best available quality), speaks one prepared line at a time,
// and reports when it truly finished. It makes no claim that any voice is the
// final "Plusik" voice.

@MainActor
protocol SpeechSynthesizing: AnyObject {
    var onStart: (() -> Void)? { get set }
    var onFinish: (() -> Void)? { get set }
    var onFailure: ((String) -> Void)? { get set }
    var isSpeaking: Bool { get }
    var voiceDescription: String { get }
    /// Short engine name for diagnostics and the health report, for example
    /// "Apple", "Дмитрий" or "mock". It must name the engine that really spoke
    /// so an Apple-TTS fallback is never hidden behind a local-voice label.
    var engineLabel: String { get }
    /// Human-readable engine + voice label for the settings screen, shown once
    /// a turn has actually spoken.
    var displayLabel: String { get }
    func speak(_ text: String)
    func stop()
}

extension SpeechSynthesizing {
    var engineLabel: String { "engine" }
    var displayLabel: String { voiceDescription }
}

@MainActor
final class SpeechSynthesisService: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate {

    private let synthesizer = AVSpeechSynthesizer()
    private let preferredLanguage: String
    private(set) var voice: AVSpeechSynthesisVoice?
    private var activeUtterance: ObjectIdentifier?
    static let voiceKey = "plusone.voice.identifier"
    static let rateKey = "plusone.voice.rate"
    static let pitchKey = "plusone.voice.pitch"

    var onStart: (() -> Void)?
    var onFinish: (() -> Void)?
    var onFailure: ((String) -> Void)?

    var isSpeaking: Bool { synthesizer.isSpeaking }

    var voiceDescription: String {
        guard let voice else { return "none" }
        let quality: String
        switch voice.quality {
        case .premium: quality = "premium"
        case .enhanced: quality = "enhanced"
        default: quality = "default"
        }
        return "\(voice.language)/\(quality)"
    }

    var hasRussianVoice: Bool { voice != nil }

    /// The Apple system engine names itself so a local voice label can never
    /// mask a fallback to AVSpeechSynthesizer.
    var engineLabel: String { "Apple" }

    var displayLabel: String {
        guard let voice else { return "Apple · нет русского голоса" }
        return "Apple · " + Self.voiceLabel(voice)
    }

    init(language: String = "ru-RU") {
        self.preferredLanguage = language
        super.init()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
        voice = Self.bestVoice(for: language)
    }

    /// The best installed voice for the language: an on-device premium/enhanced
    /// voice when the person installed one, otherwise the system default that
    /// exactly matches the language, otherwise any voice of that language.
    static func bestVoice(for language: String) -> AVSpeechSynthesisVoice? {
        let prefix = String(language.prefix(2)).lowercased()
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix(prefix)
        }
        guard !candidates.isEmpty else {
            return AVSpeechSynthesisVoice(language: language)
        }
        let rank: (AVSpeechSynthesisVoice) -> Int = { voice in
            switch voice.quality {
            case .premium: return 3
            case .enhanced: return 2
            default: return 1
            }
        }
        let exact = candidates.filter { $0.language.caseInsensitiveCompare(language) == .orderedSame }
        let preferred = candidates.filter { $0.gender == .male && $0.quality != .default }
        let pool = preferred.isEmpty ? (exact.isEmpty ? candidates : exact) : preferred
        return pool
            .sorted { rank($0) > rank($1) }
            .first
    }

    static var russianVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.lowercased().hasPrefix("ru") }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    static func voiceLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        let gender = voice.gender == .male ? "мужской" : (voice.gender == .female ? "женский" : "пол не указан")
        let quality = voice.quality == .premium ? "Premium" : (voice.quality == .enhanced ? "Enhanced" : "стандартный")
        return "\(voice.name) · \(voice.language) · \(gender) · \(quality)"
    }

    static func chosenVoice(_ identifier: String, language: String) -> AVSpeechSynthesisVoice? {
        russianVoices.first { $0.identifier == identifier } ?? bestVoice(for: language)
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { onFailure?("empty-text"); return }
        let defaults = UserDefaults.standard
        voice = Self.chosenVoice(defaults.string(forKey: Self.voiceKey) ?? "", language: preferredLanguage)
        guard let voice else { onFailure?("russian-voice-unavailable"); return }
        stop()
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = voice
        let rate = defaults.object(forKey: Self.rateKey) == nil ? 1 : min(1.2, max(0.85, defaults.double(forKey: Self.rateKey)))
        let pitch = defaults.object(forKey: Self.pitchKey) == nil ? 1 : min(1.15, max(0.9, defaults.double(forKey: Self.pitchKey)))
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * Float(rate)
        utterance.pitchMultiplier = Float(pitch)
        utterance.volume = 1.0
        activeUtterance = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
    }

    func stop() {
        activeUtterance = nil
        guard synthesizer.isSpeaking else { return }
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtterance == id else { return }
            self.activeUtterance = nil
            self.onFinish?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtterance == id else { return }
            self.onStart?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.activeUtterance == id else { return }
            self.activeUtterance = nil
            self.onFailure?("synthesis-cancelled")
        }
    }
}
