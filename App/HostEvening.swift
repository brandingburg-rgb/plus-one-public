import Foundation

/// A bounded, local picture of the current evening. It carries no ids, no
/// lyrics and nothing from disk: only the recent explicit turns the person
/// actually said plus the crude app state we already know. Ending the evening discards it.
/// A short listening timeout does not revoke a refusal.
struct EveningContext: Equatable {
    /// Explicit things the person said this evening, oldest first.
    var personTurns: [String] = []
    /// Whether something is playing right now (best-effort, display only).
    var musicPlaying = false
    /// Whether a party game is active or being read out.
    var gameActive = false
    /// How many recent phrases the host may look at.
    var limit = 8

    var isEmpty: Bool { personTurns.isEmpty }

    /// Remembers one explicit phrase from the evening. Bounded and truncated, so
    /// a long evening cannot grow this without limit.
    mutating func record(person text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        personTurns.append(String(trimmed.prefix(200)))
        if personTurns.count > limit { personTurns.removeFirst(personTurns.count - limit) }
    }
}

/// A single, locally composed suggestion the host may make once in a quiet
/// moment. The invitation and the thing it leads to are both built from the
/// evening context alone — no model call, so an idle evening costs nothing.
struct HostOffer: Equatable {
    enum Kind: String, Equatable { case toast, joke, game }
    var kind: Kind
    /// The one-line invitation the host speaks first.
    var line: String
    /// What the host says or opens after the person agrees.
    var onAccept: String
}

/// AI-003: a small, local, varied reserve of short host lines. The owner asked
/// for lively toasts instead of one canned, bureaucratic sentence, so the
/// offline host and the accepted-offer path draw from several distinct
/// phrasings and rotate through them. Nothing here is presented as the only
/// possible answer — a configured model still composes freely — but the
/// fallback is never a single fixed phrase and never repeats back-to-back.
enum HostMaterial {
    /// Short toasts about the company and the evening, not about the model.
    static let toasts: [String] = [
        "За эту компанию и за то, чтобы такие вечера случались чаще!",
        "Поднимем за всех, кто сейчас рядом, и за тех, о ком мы сегодня вспомнили.",
        "За хорошую музыку, честные разговоры и людей, с которыми легко молчать.",
        "За нас: за тех, кто пришёл, и за тех, кто задержался до последней песни.",
        "За вечер без расписания и за тех, кто его делает.",
        "За тех, кто рядом, и за следующий трек — пусть будет не хуже.",
    ]

    /// Warm, dry one-liners for a quiet pause. Deliberately short and spoken,
    /// not written, and never about the host itself.
    static let jokes: [String] = [
        "Говорят, тишина — золото. Но с этим вечером она явно затянулась.",
        "У нас тут правило: кто первым встал — тот и ставит следующую песню.",
        "Я бы рассказал анекдот длиннее, но боюсь, что музыка его переиграет.",
        "За столом тихо только тогда, когда все жуют. Значит, всё идёт правильно.",
        "Наука доказала: хорошая компания лечит почти всё, кроме желания спеть.",
    ]

    enum Kind { case toast, joke, gameLead }

    /// A full spoken line for a direct request, rotated by `index` so two
    /// consecutive requests never answer with the same sentence.
    static func line(for kind: Kind, index: Int) -> (invitation: String, onAccept: String) {
        switch kind {
        case .toast:
            return ("С удовольствием. Поднимем бокал?",
                    pick(toasts, index))
        case .joke:
            return ("Есть у меня одна короткая шутка. Рассказать?",
                    pick(jokes, index))
        case .gameLead:
            return ("Сыграем в викторину, или лучше поднять тост за компанию?",
                    "Открываю викторину. Нажми Начать игру.")
        }
    }

    /// A one-shot line for a phrase that clearly asks for a toast or a joke.
    /// Returns nil for anything less specific so the model keeps ownership of
    /// free speech.
    static func directRequest(_ normalized: String) -> Kind? {
        if normalized.contains("тост") { return .toast }
        if normalized.contains("шутк") || normalized.contains("анекдот") { return .joke }
        return nil
    }

    private static func pick(_ bank: [String], _ index: Int) -> String {
        guard !bank.isEmpty else { return "" }
        return bank[((index % bank.count) + bank.count) % bank.count]
    }
}

/// P3: when the proactive host may speak during an active evening. Pure, so the
/// cadence is covered without a real clock. It never accumulates missed minutes:
/// the clock counts only active-evening time, and a new suggestion becomes due
/// only after the gap has really passed since the previous one was spoken.
enum HostCadence {
    /// The first suggestion waits for a real hour of active evening.
    static let firstDelay: Double = 60 * 60
    /// Later suggestions wait a random 20–30 minutes after the previous one.
    static let gapRange: ClosedRange<Double> = (20 * 60)...(30 * 60)

    /// Is a suggestion due right now?
    static func due(activeSeconds: Double, lastSpokenAt: Double?,
                    firstDelay: Double = HostCadence.firstDelay, gap: Double) -> Bool {
        guard let lastSpokenAt else { return activeSeconds >= firstDelay }
        return activeSeconds - lastSpokenAt >= gap
    }

    /// How long is left before the next suggestion may be made. Zero means due.
    static func remaining(activeSeconds: Double, lastSpokenAt: Double?,
                          firstDelay: Double = HostCadence.firstDelay, gap: Double) -> Double {
        if due(activeSeconds: activeSeconds, lastSpokenAt: lastSpokenAt, firstDelay: firstDelay, gap: gap) {
            return 0
        }
        if let lastSpokenAt { return max(0, lastSpokenAt + gap - activeSeconds) }
        return max(0, firstDelay - activeSeconds)
    }

    /// Picks the next gap from the random 20–30 minute window. `roll` is a
    /// 0...1 value (from the system RNG) so the choice is testable.
    static func nextGap(roll: Double) -> Double {
        let span = gapRange.upperBound - gapRange.lowerBound
        return gapRange.lowerBound + min(max(roll, 0), 1) * span
    }
}

/// The rules for the proactive host. Everything here is a pure function of the
/// evening context and two flags, so the whole policy is testable without a
/// timer, a microphone or a provider. It never fires during an active game, and
/// it never repeats an offer the person already turned down.
enum ProactiveHost {
    struct Topic {
        var keywords: [String]
        var game: String
        var subject: String
    }

    /// Topics the host can spot by keyword, mapped to a fitting suggestion.
    /// Order matters: the first match wins, so a specific topic beats a generic
    /// music suggestion.
    static let topics: [Topic] = [
        Topic(keywords: ["bmw", "машин", "авто", "автомобил", "тачк", "мерседес", "тойот", "двигател"],
              game: "автомобильную викторину", subject: "машины, скорость и хорошую дорогу"),
        Topic(keywords: ["космос", "космонавт", "звезд", "ракет", "планет", "лун"],
              game: "викторину про космос", subject: "космос и далёкие дороги"),
        Topic(keywords: ["музык", "песн", "групп", "альбом", "концерт", "гитар"],
              game: "музыкальную викторину", subject: "хорошую музыку и хорошую компанию"),
        Topic(keywords: ["футбол", "спорт", "матч", "команд", "хокке"],
              game: "спортивную викторину", subject: "победы и честную игру"),
    ]

    /// Chooses at most one suggestion for the moment. Returns nil while the host
    /// should stay quiet: an active game, a suggestion already made or declined,
    /// or nothing worth saying.
    static func offer(for context: EveningContext,
                      alreadyOffered: Bool,
                      declined: Bool,
                      index: Int = 0) -> HostOffer? {
        guard !alreadyOffered, !declined, !context.gameActive else { return nil }
        // AI-002: a quiet evening still has a moment worth offering. Music
        // already playing is enough to propose a toast for the company, even
        // before any explicit turn; without music the host still needs one real
        // phrase so it never speaks into a completely empty room.
        guard !context.isEmpty || context.musicPlaying else { return nil }
        let recent = context.personTurns.suffix(4).joined(separator: " ").lowercased()
        if let topic = topics.first(where: { entry in entry.keywords.contains { recent.contains($0) } }) {
            return HostOffer(kind: .game,
                             line: "К слову, у меня есть \(topic.game). Сыграем, или лучше поднять тост про \(topic.subject)?",
                             onAccept: "Открываю викторину. Нажми Начать игру.")
        }
        if context.musicPlaying {
            // AI-003: draw a varied, lively toast instead of one fixed sentence.
            let toast = HostMaterial.line(for: .toast, index: index)
            return HostOffer(kind: .toast,
                             line: "Хорошая музыка для этого вечера. Поднимем тост за компанию?",
                             onAccept: toast.onAccept)
        }
        let joke = HostMaterial.line(for: .joke, index: index)
        return HostOffer(kind: .joke,
                         line: "Есть у меня одна короткая шутка для этой паузы. Рассказать?",
                         onAccept: joke.onAccept)
    }

    /// True when the person's reply clearly turns the suggestion down, so the
    /// host stops offering for the rest of the evening.
    static func isDecline(_ text: String) -> Bool {
        ["нет", "не надо", "не хочу", "не сейчас", "не сегодня", "потом", "отстань",
         "не интересно", "неинтересно", "не буду", "спасибо не надо", "неа"].contains(text)
    }

    /// True when the person accepts the pending suggestion.
    static func isAccept(_ text: String) -> Bool {
        ["да", "давай", "давай сыграем", "а давай", "конечно", "хочу", "согласен",
         "согласна", "играем", "расскажи", "расскажи шутку", "предложи тост",
         "давай тост", "давай сыграем в викторину"].contains(text)
    }

    /// How the person answered a pending suggestion. `dismiss` means the offer
    /// lapses silently: neither accepted nor a clear refusal.
    enum Answer: Equatable { case accept, decline, dismiss }

    static func answer(to text: String) -> Answer {
        if isDecline(text) { return .decline }
        if isAccept(text) { return .accept }
        return .dismiss
    }
}
