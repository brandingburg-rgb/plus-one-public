import Foundation

// MARK: - Microphone processing (Build 31, P2)
//
// Build 31 adds an explicit, opt-in choice of how the microphone is processed.
// "enhanced" uses the system Voice Processing I/O chain on the single
// AVAudioEngine input node: acoustic echo cancellation, noise suppression and
// automatic gain control. "standard" keeps the previous behaviour. "automatic"
// enables the chain only when the input is not a Bluetooth headset, so the
// speaker is never forced out of A2DP into the narrow-band hands-free profile.
//
// The decision is pure so it can be covered without a device or a live route.

enum MicrophoneProcessing: String, CaseIterable, Identifiable {
    case automatic
    case standard
    case enhanced

    static let defaultsKey = "plusone.voice.microphoneProcessing"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Автоматически"
        case .standard: return "Стандартный"
        case .enhanced: return "Усиленная обработка речи"
        }
    }

    var detail: String {
        switch self {
        case .automatic:
            return "Включает эхоподавление, шумоподавление и автоматическую громкость, когда микрофон встроенный, и не переводит Bluetooth‑колонку в режим гарнитуры."
        case .standard:
            return "Как в предыдущих сборках: без системного эхоподавления."
        case .enhanced:
            return "Максимальное эхоподавление и чистка речи. Микрофон переключается на встроенный, поэтому колонка остаётся на A2DP."
        }
    }

    /// The stored choice. An unknown or missing value falls back to "automatic",
    /// which is the safe default: it never forces a route change.
    static func restore(from defaults: UserDefaults = .standard) -> MicrophoneProcessing {
        guard let raw = defaults.string(forKey: defaultsKey) else { return .automatic }
        return MicrophoneProcessing(rawValue: raw) ?? .automatic
    }

    func store(in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// The pure route decision. It never reads the system itself, so the rule that
/// Bluetooth must not be pushed into the hands-free profile is unit-tested.
enum MicrophoneProcessingPolicy {
    /// Should the system voice-processing chain be enabled on the input node?
    static func usesVoiceProcessing(mode: MicrophoneProcessing, inputIsBluetooth: Bool) -> Bool {
        switch mode {
        case .standard: return false
        case .enhanced: return true
        case .automatic: return !inputIsBluetooth
        }
    }

    /// True when the mode accepts being applied even if enabling voice
    /// processing fails: the call is always inside a safe fallback in the
    /// service, so a failure never breaks recognition.
    static func fallsBackToStandardOnFailure(_ mode: MicrophoneProcessing) -> Bool {
        mode != .standard
    }
}
