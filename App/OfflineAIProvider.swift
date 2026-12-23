import Foundation

// MARK: - Offline provider
//
// The default and the fallback. It performs no network I/O, reuses the local
// `VoiceIntentParser` and answers with the same honest, prepared lines the voice
// layer already uses. Because it is a full `AIProvider`, the app keeps working
// identically when a real model is missing, misconfigured or unreachable.

@MainActor
final class OfflineAIProvider: AIProvider {
    static let identifier = "offline"

    var identifier: String { Self.identifier }

    func respond(to request: AIRequest) async throws -> AIResponse {
        let plan = Self.plan(for: request.phrase)
        let text = Self.text(for: plan, phrase: request.phrase)
        return AIResponse(text: text, plan: plan, usage: .zero,
                          modelID: Self.identifier, fromFallback: true)
    }

    /// Maps one phrase to a plan using only the local parser. A named track
    /// request stays a `playQuery` carrying the person's own words; the real
    /// catalog still decides what exists.
    static func plan(for phrase: String) -> [AIAction] {
        switch VoiceIntentParser.parse(phrase) {
        case .playMusic: return [.startMusic]
        case .pause: return [.pause]
        case .resume: return [.resume]
        case .next: return [.next]
        case .previous: return [.previous]
        case .like: return [.like]
        case .dislike: return [.dislike]
        case let .playQuery(query): return query.isEmpty ? [.startMusic] : [.playQuery(query)]
        case .nowPlaying, .greeting, .openKaraoke, .backToMusic,
             .finishConversation, .repeatPrompt, .unknown:
            return [.noAction]
        // A wave is a live Yandex-owned session the offline provider cannot
        // start, so it honestly plans no local action.
        case .wave, .waveEra, .leaveWave:
            return [.noAction]
        }
    }

    /// A short, honest line for the plan. Obvious successful actions stay
    /// silent (an empty string); only a content answer, an ambiguity or a
    /// failure is spoken here.
    static func text(for plan: [AIAction], phrase: String) -> String {
        guard let first = plan.first else { return "" }
        switch first {
        case .answer(let text), .clarify(let text): return text
        case .noAction: return VoiceLines.unknown
        default: return ""
        }
    }
}
