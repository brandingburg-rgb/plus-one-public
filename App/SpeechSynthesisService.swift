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
    func speak(_ text: String)
    func stop()
}

@MainActor
final class SpeechSynthesisService: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate {

    private let synthesizer = AVSpeechSynthesizer()
    private let preferredLanguage: String
    private(set) var voice: AVSpeechSynthesisVoice?
    private var activeUtterance: ObjectIdentifier?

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
        return (exact.isEmpty ? candidates : exact)
            .sorted { rank($0) > rank($1) }
            .first
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { onFailure?("empty-text"); return }
        guard let voice else { onFailure?("russian-voice-unavailable"); return }
        stop()
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.pitchMultiplier = 1.0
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
