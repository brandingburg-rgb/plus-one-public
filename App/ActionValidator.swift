import Foundation

// MARK: - Action validation
//
// Every model plan step crosses this gate before the app executes anything. It
// enforces the allowlist, rejects an empty or non-existent search, caps the plan
// size and never lets an id or an unknown action through. A validation failure
// is reported honestly, never silently repaired into a different action.

struct ActionValidator {
    /// The largest plan the app will ever execute in one exchange.
    var maxSteps = 3
    /// The largest search query the app will forward; longer text is refused
    /// rather than truncated into a different request.
    var maxQueryLength = 120

    enum Failure: Equatable, Error {
        case emptyPlan
        case tooManySteps(Int)
        case actionNotAllowed(AIActionKind)
        case emptyQuery
        case queryTooLong(Int)
        case emptyText
        case duplicatedSearch
        case invalidSelection

        var category: String {
            switch self {
            case .emptyPlan: return "empty-plan"
            case .tooManySteps: return "too-many-steps"
            case .actionNotAllowed: return "action-not-allowed"
            case .emptyQuery: return "empty-query"
            case .queryTooLong: return "query-too-long"
            case .emptyText: return "empty-text"
            case .duplicatedSearch: return "duplicated-search"
            case .invalidSelection: return "invalid-selection"
            }
        }
    }

    /// Validates the whole plan. A plan is never partially executed: either all
    /// steps are accepted or the exchange falls back to the offline path. Only
    /// structure and parameters are checked here; whether a track actually
    /// exists is decided later by the real catalog search, never assumed.
    func validate(_ plan: [AIAction], allowed: Set<AIActionKind>) -> Result<[AIAction], Failure> {
        guard !plan.isEmpty else { return .failure(.emptyPlan) }
        guard plan.count <= maxSteps else { return .failure(.tooManySteps(plan.count)) }
        var seenQueries = Set<String>()
        for action in plan {
            guard allowed.contains(action.kind) else { return .failure(.actionNotAllowed(action.kind)) }
            switch action {
            case let .playQuery(query), let .queueQuery(query):
                let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return .failure(.emptyQuery) }
                guard text.count <= maxQueryLength else { return .failure(.queryTooLong(text.count)) }
                guard MusicSelection.safe(text, limit: maxQueryLength) else { return .failure(.invalidSelection) }
                let key = "\(action.kind.rawValue):\(VoiceIntentParser.normalize(text))"
                guard seenQueries.insert(key).inserted else { return .failure(.duplicatedSearch) }
            case let .answer(text), let .clarify(text):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.emptyText)
                }
            case let .musicSelection(selection):
                guard selection.valid else { return .failure(.invalidSelection) }
            default:
                break
            }
        }
        return .success(plan)
    }
}
