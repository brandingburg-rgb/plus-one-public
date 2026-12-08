import Foundation

// MARK: - AI provider perimeter
//
// The single, swappable seam between +ONE and any language model. In stage A
// nothing here performs network I/O: the offline provider and the tests
// exercise the interfaces only. The model never drives the WebView, never
// invents a track id, and always answers with a small, typed plan that the app
// validates before anything reaches the music layer.

/// The bounded, explicit set of actions a model may ever ask for. Anything
/// outside this list is rejected by `ActionValidator` before execution.
enum AIActionKind: String, CaseIterable {
    case startMusic
    case playQuery
    case queueQuery
    case next
    case previous
    case pause
    case resume
    case like
    case dislike
    case answer
    case clarify
    case noAction
}

/// One step of a model plan. A search step carries only the person's own words;
/// it never carries an album or track id, so the existing catalog search still
/// decides what actually exists.
enum AIAction: Equatable {
    case startMusic
    case playQuery(String)
    case queueQuery(String)
    case next
    case previous
    case pause
    case resume
    case like
    case dislike
    case answer(String)
    case clarify(String)
    case noAction

    var kind: AIActionKind {
        switch self {
        case .startMusic: return .startMusic
        case .playQuery: return .playQuery
        case .queueQuery: return .queueQuery
        case .next: return .next
        case .previous: return .previous
        case .pause: return .pause
        case .resume: return .resume
        case .like: return .like
        case .dislike: return .dislike
        case .answer: return .answer
        case .clarify: return .clarify
        case .noAction: return .noAction
        }
    }

    /// A short, transcript-free label for diagnostics.
    var name: String { kind.rawValue }

    /// The search text when this action is a search; never an id.
    var query: String? {
        switch self {
        case let .playQuery(query), let .queueQuery(query): return query
        default: return nil
        }
    }
}

/// Honest token accounting for one exchange. A cost is only ever filled from a
/// documented price table; a missing price stays unknown, never guessed.
struct AIUsage: Equatable {
    var promptTokens = 0
    var completionTokens = 0
    var costMicros: Int? = nil

    var totalTokens: Int { promptTokens + completionTokens }

    static let zero = AIUsage()

    func adding(_ other: AIUsage) -> AIUsage {
        let cost: Int?
        switch (costMicros, other.costMicros) {
        case let (a?, b?): cost = a + b
        case let (a?, nil): cost = a
        case let (nil, b?): cost = b
        case (nil, nil): cost = nil
        }
        return AIUsage(promptTokens: promptTokens + other.promptTokens,
                       completionTokens: completionTokens + other.completionTokens,
                       costMicros: cost)
    }

    var report: String {
        "prompt=\(promptTokens) completion=\(completionTokens) total=\(totalTokens) costMicros=\(costMicros.map(String.init) ?? "—")"
    }
}

/// One model call. It carries the person's words, a bounded context projection
/// and the allowed-action set; it never carries an id or a private recording.
struct AIRequest: Equatable {
    var id = UUID()
    var phrase: String
    var context: ConversationContext
    var allowedActions: Set<AIActionKind>
    var maxCompletionTokens = 256
    var locale = "ru-RU"

    static func host(_ phrase: String,
                     context: ConversationContext = ConversationContext(),
                     allowedActions: Set<AIActionKind> = Set(AIActionKind.allCases)) -> AIRequest {
        AIRequest(phrase: phrase, context: context, allowedActions: allowedActions)
    }
}

/// The model's raw answer: a short spoken text plus one typed plan. `usage` and
/// `latencyMilliseconds` are recorded for the bench and diagnostics.
struct AIResponse: Equatable {
    var text: String
    var plan: [AIAction]
    var usage: AIUsage
    var modelID: String
    var latencyMilliseconds: Int = 0
    var fromFallback = false

    static func empty(modelID: String) -> AIResponse {
        AIResponse(text: "", plan: [.noAction], usage: .zero, modelID: modelID)
    }
}

/// The honest failure taxonomy of a model call. The coordinator falls back to
/// the offline path for every case; no failure ever buys an expensive retry.
enum AIProviderError: Error, Equatable {
    case notConfigured
    case timeout
    case cancelled
    case transport(String)
    case invalidResponse
    case rateLimited(retryAfter: TimeInterval?)
    case quotaExceeded
    case contentFiltered

    var category: String {
        switch self {
        case .notConfigured: return "not-configured"
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        case .transport: return "transport"
        case .invalidResponse: return "invalid-response"
        case .rateLimited: return "rate-limited"
        case .quotaExceeded: return "quota-exceeded"
        case .contentFiltered: return "content-filtered"
        }
    }

    /// A request may be retried only for transient transport problems. A quota
    /// or filter failure is terminal: +ONE never spends on an automatic retry.
    var isRetryable: Bool {
        switch self {
        case .timeout, .transport: return true
        default: return false
        }
    }
}

/// The swappable model seam. A real provider (RouterAI, GigaChat, Yandex) is
/// added only after the comparison bench and the owner's explicit choice; the
/// app always keeps the offline provider as its default and its fallback.
@MainActor
protocol AIProvider: AnyObject {
    /// A stable, non-secret label used in diagnostics and bench results.
    var identifier: String { get }
    func respond(to request: AIRequest) async throws -> AIResponse
}
