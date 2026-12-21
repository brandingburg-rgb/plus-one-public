import Foundation

/// Hard cap per explicit activation. Silence with live buffers is healthy.
struct CaptureRecovery {
    private(set) var count = 0
    mutating func take() -> Bool {
        guard count < 2 else { return false }
        count += 1
        return true
    }
}

enum SpokenReply {
    static let retry = "Не получилось ответить. Повтори, пожалуйста."

    // A spoken answer cannot contain serialized fields, even inside a valid answer envelope.
    static func resemblesPayload(_ text: String) -> Bool {
        text.range(of: #"(?i)[{}]|^\s*\[|\b(kind|query|selection|text|tool_calls|arguments)["']?\s*:"#,
                   options: .regularExpression) != nil
    }

    static func clean(_ raw: String, brief: Bool = false) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resemblesPayload(text), !text.contains("```"),
              !["malformed-json", "invalid-response", "finish_reason", "traceback", "http error", "api_key", "routerai error"]
                .contains(where: { text.lowercased().contains($0) }) else { return retry }
        func replace(_ pattern: String, _ value: String) {
            text = text.replacingOccurrences(of: pattern, with: value, options: .regularExpression)
        }
        replace(#"\[([^\]]+)\]\([^)]+\)"#, "$1")
        replace(#"\\+(?:[nrtbf]|u[0-9A-Fa-f]{4})"#, " ")
        replace(#"(?m)^\s*(?:#{1,6}|>|[-*])\s+"#, "")
        replace(#"[\\«»“”„\"*\x60]"#, "")
        replace(#"(?<!\w)_|_(?!\w)"#, "")
        replace(#"\s+"#, " ")
        replace(#" +([,.!?:;])"#, "$1")
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return retry }
        guard brief else { return text }
        var output = ""
        var sentences = 0
        for word in text.split(separator: " ") {
            if output.count + word.count > 139 || sentences == 3 || output.split(separator: " ").count >= 23 { break }
            if !output.isEmpty { output += " " }
            output += String(word)
            if let end = word.last, ".!?…".contains(end) { sentences += 1 }
        }
        guard !output.isEmpty else { return retry }
        if output != text, let last = output.last, !".!?…".contains(last) {
            if let end = output.lastIndex(where: { "!?…".contains($0) }) { return String(output[...end]) }
            if let stop = output.range(of: ". ", options: .backwards) { return String(output[...stop.lowerBound]) }
            output += "…"
        }
        return output
    }
}

// MARK: - Bounded conversation context
//
// A short, in-memory, bounded window of the current exchange. It is never
// written to disk, never uploaded on its own and never contains lyrics, ids or
// recordings. The window closes on idle and is discarded with the turn.

enum ConversationRole: String, Equatable {
    case person
    case plusik
}

struct ConversationTurn: Equatable {
    var role: ConversationRole
    var text: String
}

/// AI-001: a compact, display-only snapshot of the evening that the voice layer
/// reads fresh before each model turn. It carries no ids, no transcript and no
/// private notes — only names, artist labels and a couple of booleans.
struct VoiceCompanyContext: Equatable {
    var names: [String] = []
    /// BUG-005: a compact name→tastes line per active guest, so the model knows
    /// the second guest's taste too and does not treat the company as one voice.
    var guestDetails: [String] = []
    var queuedArtists: [String] = []
    var likedArtists: [String] = []
    var dislikedArtists: [String] = []
    var gameActive = false
    var overrideTrack: String? = nil
}

struct ConversationContext: Equatable {
    /// Oldest first; capped at `limit`.
    var turns: [ConversationTurn] = []
    /// A human-readable "artist, title" label for the current track, if any.
    /// It is display context only and never an id.
    var currentTrack: String? = nil
    /// AI-001: the live, compact company state the model needs to reason about a
    /// request instead of guessing. Every field is display-only, bounded and
    /// carries no id, no transcript and no private data.
    var companyNames: [String] = []
    /// BUG-005: a compact name→tastes line per active guest, so the model can
    /// weigh each guest's taste rather than only the first one.
    var guestDetails: [String] = []
    var queuedArtists: [String] = []
    var likedArtists: [String] = []
    var dislikedArtists: [String] = []
    var gameActive: Bool = false
    var limit = 6

    mutating func record(_ role: ConversationRole, _ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        turns.append(ConversationTurn(role: role, text: String(trimmed.prefix(400))))
        if turns.count > limit { turns.removeFirst(turns.count - limit) }
    }

    mutating func reset() { turns = [] }

    var isEmpty: Bool { turns.isEmpty }

    /// A compact, bounded projection for a provider prompt. It carries no ids
    /// and no full lyrics.
    var summaryText: String {
        turns.map { "\($0.role.rawValue): \($0.text)" }.joined(separator: "\n")
    }

    /// AI-001: one bounded "состояние компании" line for the model. Returns nil
    /// when nothing is known, so an empty company adds no misleading context.
    /// The current track is not repeated here — the provider already sends it.
    var stateText: String? {
        var parts: [String] = []
        if !companyNames.isEmpty { parts.append("в компании: " + companyNames.joined(separator: ", ")) }
        // BUG-005: per-guest tastes, so the second guest is not ignored.
        parts.append(contentsOf: guestDetails.prefix(4).map { "вкусы \($0)" })
        if !queuedArtists.isEmpty { parts.append("дальше в очереди: " + queuedArtists.prefix(6).joined(separator: ", ")) }
        if !likedArtists.isEmpty { parts.append("нравится: " + likedArtists.prefix(8).joined(separator: ", ")) }
        if !dislikedArtists.isEmpty { parts.append("не нравится: " + dislikedArtists.prefix(8).joined(separator: ", ")) }
        if gameActive { parts.append("сейчас идёт игра") }
        guard !parts.isEmpty else { return nil }
        return "Состояние вечера: " + parts.joined(separator: "; ") + "."
    }
}

// MARK: - Continuation lifecycle (§13, defined only in stage A)
//
// After a content answer the host may keep listening briefly so the person does
// not have to repeat the name. The window is strictly bounded: a fixed number
// of extra turns and a short idle limit, never a long window after a simple
// command. This is a pure value type with an injected `now` so it is testable
// without real timers; stage A defines the lifecycle and does not wire it to a
// live audio loop yet.

/// Whether an outcome justifies opening a follow-up window. Only content
/// answers and genuine clarifications do; a simple, unambiguous music action
/// finishes silently and never opens one.
enum ConversationWindowPolicy: String, Equatable {
    case none
    case followUp
    case clarify
}

struct ConversationWindow: Equatable {
    private(set) var isOpen = false
    private(set) var turnsRemaining = 0
    private(set) var deadline: Double = 0
    /// Maximum extra turns before the window must close.
    var maxTurns = 3
    /// Seconds of inactivity after which the window closes.
    var idleSeconds: Double = 15

    /// Opens a bounded window starting at `now` (seconds). A `none` policy never
    /// opens anything, so obvious commands leave no lingering microphone hint.
    mutating func open(_ policy: ConversationWindowPolicy, now: Double) {
        guard policy != .none else { cancel(); return }
        isOpen = true
        turnsRemaining = maxTurns
        deadline = now + idleSeconds
    }

    /// True while the window is open, has turns left and has not idled out.
    func isActive(now: Double) -> Bool {
        isOpen && turnsRemaining > 0 && now < deadline
    }

    /// Consumes one turn. Returns false (and closes) when the window is inactive,
    /// so an empty or expired window is never sent to the model.
    mutating func consume(now: Double) -> Bool {
        guard isActive(now: now) else { close(); return false }
        turnsRemaining -= 1
        if turnsRemaining == 0 { close() }
        return true
    }

    mutating func close() {
        isOpen = false
        turnsRemaining = 0
        deadline = 0
    }

    /// Immediate cancel: closes a long or idle window at once.
    mutating func cancel() { close() }
}

/// Bounded, local usage accounting. It never uploads anything and never stores
/// the transcript, only token and cost counters.
@MainActor
final class UsageTracker {
    private(set) var total = AIUsage.zero
    private(set) var requests = 0
    private(set) var failures = 0
    private(set) var lastError: String?
    /// A soft ceiling on total tokens for the current session; 0 means no cap.
    var tokenBudget = 0

    var isOverBudget: Bool { tokenBudget > 0 && total.totalTokens >= tokenBudget }

    /// Records one exchange. Returns false and ignores the usage when the soft
    /// budget is already exhausted, so no call is ever counted past the cap.
    @discardableResult
    func record(_ usage: AIUsage) -> Bool {
        guard !isOverBudget else { return false }
        total = total.adding(usage)
        requests += 1
        return true
    }

    func recordFailure(_ category: String) {
        failures += 1
        lastError = category
    }

    func reset() {
        total = .zero
        requests = 0
        failures = 0
        lastError = nil
    }

    var report: String {
        "requests=\(requests) failures=\(failures) \(total.report) budget=\(tokenBudget) over=\(isOverBudget) lastError=\(lastError ?? "none")"
    }
}
