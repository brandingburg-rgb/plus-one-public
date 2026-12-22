import Foundation

// MARK: - AI host
//
// The single owner of one model exchange. It routes a phrase, calls the
// provider under a hard, real timeout, validates the plan, records usage and
// falls back to the offline provider on every *failure*. A person's explicit
// cancellation is different: it is never turned into a fresh offline action, so
// cancelling never triggers a command the person did not ask for.
//
// The host never executes a model plan itself: it returns the validated plan
// and the spoken text so the voice layer can run them through the existing typed
// `MusicCommand`/`CatalogSearch` perimeter.

/// The outcome of one exchange, honest about which path actually ran.
enum AIHostOutcome: Equatable {
    /// The offline path handled it; `plan` may still be empty for `noAction`.
    case local(intent: VoiceIntent, plan: [AIAction], text: String)
    /// A real model answered and its plan passed validation.
    case model(response: AIResponse, plan: [AIAction], text: String)
    /// The model was asked but failed; the offline fallback answered instead.
    case fallback(reason: String, plan: [AIAction], text: String)
    /// The plan was rejected; nothing is executed.
    case rejected(reason: String)
    /// The person cancelled, or a newer request superseded this one. Nothing is
    /// executed and no offline action is invented, so a cancel is never a
    /// different command.
    case cancelled

    var label: String {
        switch self {
        case let .local(intent, _, _): return "local:\(intent.name)"
        case let .model(response, _, _): return "model:\(response.modelID)"
        case let .fallback(reason, _, _): return "fallback:\(reason)"
        case let .rejected(reason): return "rejected:\(reason)"
        case .cancelled: return "cancelled"
        }
    }

    var text: String {
        switch self {
        case let .local(_, _, text), let .model(_, _, text), let .fallback(_, _, text): return text
        case .rejected: return VoiceLines.unknown
        case .cancelled: return ""
        }
    }

    var plan: [AIAction] {
        switch self {
        case let .local(_, plan, _), let .model(_, plan, _), let .fallback(_, plan, _): return plan
        case .rejected, .cancelled: return []
        }
    }

    /// True when the caller must not speak or act on anything. A cancelled
    /// exchange is silent: the person stopped it on purpose.
    var isCancelled: Bool { self == .cancelled }

    /// The follow-up window this outcome should open, if any (§13). A content
    /// answer opens a short window; a rejection asks for a clarification; a
    /// simple music action — local or a model music wish — opens nothing, so
    /// the microphone never lingers after an obvious command. A cancellation
    /// never opens a window.
    var followUpPolicy: ConversationWindowPolicy {
        switch self {
        case let .model(_, plan, _):
            return plan.contains { $0.kind == .answer } ? .followUp : .none
        case .rejected:
            return .clarify
        case let .fallback(_, plan, _):
            return plan.isEmpty ? .clarify : .none
        case .local, .cancelled:
            return .none
        }
    }
}

/// A one-shot continuation guard. Whichever of the provider result, the timeout
/// watchdog or an explicit cancel finishes first resumes the continuation; every
/// later attempt is a no-op, so the continuation is never resumed twice.
private final class TimeoutRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AIResponse, Error>?
    /// Cancelled when the race resolves, so no watchdog lingers.
    var watchdog: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<AIResponse, Error>) {
        self.continuation = continuation
    }

    /// Takes the continuation exactly once. `nil` means the race already ended.
    func take() -> CheckedContinuation<AIResponse, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let current = continuation
        continuation = nil
        return current
    }
}

@MainActor
final class AIHost {
    private let provider: AIProvider
    private let fallback: AIProvider
    private let validator: ActionValidator
    private let usage: UsageTracker
    /// How long a model call may run before it is abandoned. Bounded regardless
    /// of whether the provider honours cancellation.
    var timeout: TimeInterval = 8
    /// Whether any model call is allowed at all. Off by default: stage A spends
    /// nothing until the owner approves a provider.
    var allowsModel = false

    /// Bumped for every new request and on every explicit cancel. A result whose
    /// token no longer matches is stale and must never act.
    private var generation = 0
    private var activeTask: Task<AIResponse, Error>?
    private var activeRace: TimeoutRace?
    private(set) var lastRoute = "—"

    init(provider: AIProvider, fallback: AIProvider? = nil,
         validator: ActionValidator = ActionValidator(),
         usage: UsageTracker? = nil) {
        self.provider = provider
        // The actor-isolated defaults are built here (not as default arguments,
        // which are evaluated in a nonisolated context) so the host stays
        // @MainActor-clean.
        self.fallback = fallback ?? OfflineAIProvider()
        self.validator = validator
        self.usage = usage ?? UsageTracker()
    }

    var usageReport: String { usage.report }

    /// The one entry point. It never throws: every failure becomes a fallback
    /// or a rejection so the caller always has a plan to act on — except a
    /// cancellation, which honestly returns no plan at all.
    func handle(_ phrase: String, context: ConversationContext, allowed: Set<AIActionKind> = Set(AIActionKind.allCases), forceModel: Bool = false) async -> AIHostOutcome {
        let route = forceModel ? HostRoute.model(.musicWish) : IntentRouter.route(phrase)
        lastRoute = route.label
        switch route {
        case let .local(intent):
            let plan = OfflineAIProvider.plan(for: phrase)
            let text = OfflineAIProvider.text(for: plan, phrase: phrase)
            return .local(intent: intent, plan: plan, text: text)
        case let .model(reason):
            guard allowsModel else {
                return await offlineFallback(phrase, reason: "model-disabled")
            }
            generation &+= 1
            let token = generation
            var request = AIRequest.host(phrase, context: context, allowedActions: allowed)
            if allowed.contains(.musicSelection) {
                // A selection carries 8–12 concrete candidates, so it needs the
                // larger budget regardless of which other kinds are allowed.
                request.maxCompletionTokens = 768
            } else if reason == .conversation || reason == .contextual {
                request.maxCompletionTokens = 384
            }
            do {
                let response = try await callWithTimeout(request, token: token)
                // A newer request or a cancel superseded this result. Drop it and
                // take no action; never leak a stale plan.
                guard token == generation else { return .cancelled }
                usage.record(response.usage)
                switch validator.validate(response.plan, allowed: request.allowedActions) {
                case let .success(plan):
                    return .model(response: response, plan: plan, text: response.text)
                case let .failure(failure):
                    usage.recordFailure("validator:\(failure.category)")
                    return .rejected(reason: "validator:\(failure.category)")
                }
            } catch let error as AIProviderError {
                guard token == generation else { return .cancelled }
                usage.recordFailure(error.category)
                // A cancellation is a person's choice: do not invent an offline
                // action. Every other failure falls back to the offline path.
                if error == .cancelled { return .cancelled }
                return await offlineFallback(phrase, reason: error.category)
            } catch is CancellationError {
                guard token == generation else { return .cancelled }
                usage.recordFailure(AIProviderError.cancelled.category)
                return .cancelled
            } catch {
                guard token == generation else { return .cancelled }
                usage.recordFailure("unknown")
                return await offlineFallback(phrase, reason: "unknown")
            }
        }
    }

    /// Runs the provider under a hard timeout that does not depend on the
    /// provider honouring cancellation. The continuation is resumed exactly once
    /// by whichever of these happens first:
    ///   * the provider answers,
    ///   * the watchdog fires (`timeout`),
    ///   * `cancel()` is called (`cancelled`).
    /// The provider task is always cancelled afterwards so no call is left
    /// running in the background.
    private func callWithTimeout(_ request: AIRequest, token: Int) async throws -> AIResponse {
        let provider = self.provider
        let timeout = self.timeout
        activeTask?.cancel()
        let call = Task<AIResponse, Error> { try await provider.respond(to: request) }
        activeTask = call

        defer {
            // Only the current owner clears the shared slots; a superseding call
            // must not have its own task/nil-ed by a stale one.
            if token == generation {
                activeTask = nil
                activeRace?.watchdog?.cancel()
                activeRace = nil
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let race = TimeoutRace(continuation)
                activeRace = race
                let watchdog = Task {
                    try? await Task.sleep(for: .seconds(timeout))
                    guard !Task.isCancelled else { return }
                    if let pending = race.take() {
                        pending.resume(throwing: AIProviderError.timeout)
                        call.cancel()
                    }
                }
                race.watchdog = watchdog
                Task {
                    do {
                        let response = try await call.value
                        if let pending = race.take() { pending.resume(returning: response) }
                    } catch {
                        if let pending = race.take() { pending.resume(throwing: error) }
                    }
                }
            }
        } onCancel: {
            call.cancel()
        }
    }

    /// Explicit cancellation by the person. It invalidates the current request,
    /// cancels the provider call and wakes any pending wait immediately — even a
    /// provider that ignores cancellation cannot keep the exchange alive.
    func cancel() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        if let race = activeRace {
            activeRace = nil
            if let pending = race.take() { pending.resume(throwing: AIProviderError.cancelled) }
        }
    }

    private func offlineFallback(_ phrase: String, reason: String) async -> AIHostOutcome {
        let plan = OfflineAIProvider.plan(for: phrase)
        let text = OfflineAIProvider.text(for: plan, phrase: phrase)
        return .fallback(reason: reason, plan: plan, text: text)
    }
}
