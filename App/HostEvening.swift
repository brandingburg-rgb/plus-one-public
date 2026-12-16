import Foundation

/// A bounded, local picture of the current evening. It carries no ids, no
/// lyrics and nothing from disk: only the recent explicit turns the person
/// actually said plus the crude app state we already know. It is discarded with
/// the conversation window, so the host can never "remember" past an evening.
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
                      declined: Bool) -> HostOffer? {
        guard !alreadyOffered, !declined, !context.gameActive else { return nil }
        guard !context.isEmpty else { return nil }
        let recent = context.personTurns.suffix(4).joined(separator: " ").lowercased()
        if let topic = topics.first(where: { entry in entry.keywords.contains { recent.contains($0) } }) {
            return HostOffer(kind: .game,
                             line: "К слову, у меня есть \(topic.game). Сыграем, или лучше поднять тост про \(topic.subject)?",
                             onAccept: "Открываю викторину. Нажми Начать игру.")
        }
        if context.musicPlaying {
            return HostOffer(kind: .toast,
                             line: "Хорошая музыка для этого вечера. Поднимем тост за компанию?",
                             onAccept: "За этот вечер и за тех, кто рядом. Хорошо сидим!")
        }
        return HostOffer(kind: .joke,
                         line: "Есть у меня одна короткая шутка для этой паузы. Рассказать?",
                         onAccept: "Говорят, тишина — золото. Но с этим вечером она явно затянулась.")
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
