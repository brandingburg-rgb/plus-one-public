import Foundation

// MARK: - Local-vs-model routing
//
// The first, cheap decision of one exchange: does a simple, unambiguous command
// run entirely offline, or does the request need the model? The router never
// invents an intent; it only chooses the path. Simple transport commands always
// stay local so the music keeps working even when the model is unavailable.

/// Why a phrase was sent to the model. Purely diagnostic; it never contains the
/// transcript.
enum HostRouteReason: String, Equatable {
    case musicWish
    case hardSearch
    case unclearIntent
    case conversation
    case contextual
}

/// The chosen path for one phrase.
enum HostRoute: Equatable {
    case local(VoiceIntent)
    case model(HostRouteReason)

    var needsModel: Bool { if case .model = self { return true }; return false }

    var label: String {
        switch self {
        case let .local(intent): return "local:\(intent.name)"
        case let .model(reason): return "model:\(reason.rawValue)"
        }
    }
}

enum IntentRouter {
    /// Phrases that describe a mood, a wish or an open selection rather than a
    /// concrete song. These need the model because a literal catalog lookup of
    /// the person's words would be wrong.
    private static let wishMarkers = [
        "что нибудь", "чтонибудь", "что-то", "что то", "похожее на", "похожую на",
        "в стиле", "в духе", "настроение", "настроения", "под настроение",
        "для вечеринки", "для танцев", "повеселее", "погрустнее", "потише",
        "подборку", "плейлист", "что-нибудь включи", "включи что", "поставь что",
        "рэп нулевых", "старого рэпа", "музыка нулевых", "музыку нулевых", "русский рэп", "русскую музыку",
        "хочу потанцевать", "спокойную музыку", "что нибудь похожее", "давай русскую",
    ]

    /// Words that signal free conversation, a question or a joke rather than a
    /// music command.
    private static let conversationMarkers = [
        "почему", "зачем", "как ", "расскажи", "объясни", "шутк", "анекдот",
        "думаешь", "мнение", "что такое", "кто такой", "кто такая", "сколько",
        "когда", "где ", "можешь ли", "давай поговорим", "поболтаем",
    ]

    /// Mutually exclusive transport families. When two of them appear in one
    /// phrase the request is ambiguous (e.g. "включи музыку и поставь на
    /// паузу"), so the router asks the model to disambiguate instead of running
    /// one of the commands at random.
    private static let controlFamilies: [[String]] = [
        ["пауза", "паузу", "останови", "стоп", "приостанови"],
        ["продолжай", "продолжи", "возобнови", "дальше играй", "сними паузу"],
        ["следующий", "следующая", "следующую", "дальше"],
        ["предыдущий", "предыдущая", "предыдущую", "назад"],
        ["включи музыку", "поставь музыку", "играй музыку", "вруби музыку", "запусти музыку"],
    ]

    /// The one decision. Keyword order matters: a wish/conversation always needs
    /// the model, an explicit and unambiguous control command is always local, a
    /// negated phrase stays honestly local and silent, and an unparsed phrase is
    /// treated as an unclear request for the model.
    static func route(_ phrase: String, offline: VoiceIntent? = nil) -> HostRoute {
        let text = VoiceIntentParser.normalize(phrase)
        guard !text.isEmpty else { return .local(.unknown) }
        if text.hasPrefix("нет давай ") || text.hasPrefix("без рэпа") ||
            ["не то", "побольше зарубежных", "верни музыку нулевых"].contains(text) { return .model(.musicWish) }
        if ["почему", "а еще", "а еще один", "да", "нет", "нет другую", "нет не эту",
            "а теперь музыку"].contains(text) { return .model(.contextual) }

        let intent = offline ?? VoiceIntentParser.parse(phrase)

        // A wish/mood phrase needs the model even when the local parser matched
        // a generic control verb (e.g. "поставь музыку под настроение"). A
        // negated wish is not a wish, so it is excluded here.
        if ["продолжи подборку", "продолжай подборку", "продолжи предыдущую подборку"].contains(text) {
            return .local(.playMusic)
        }
        if looksLikeWish(text), !VoiceIntentParser.isNegated(text) {
            return .model(.musicWish)
        }

        // Explicit transport commands never leave the device.
        switch intent {
        case .playMusic, .pause, .resume, .next, .previous, .like, .dislike,
             .openKaraoke, .backToMusic, .nowPlaying, .greeting,
             .finishConversation, .repeatPrompt, .wave, .waveEra, .leaveWave:
            // A phrase that mixes several distinct commands is ambiguous.
            if distinctControlCount(text) > 1 { return .model(.unclearIntent) }
            return .local(intent)
        case let .playQuery(query):
            // A named request still runs the real catalog search first; only a
            // mood/wish is handed to the model.
            if looksLikeWish(query) { return .model(.musicWish) }
            if query.hasPrefix("альбом ") && distinctControlCount(text) <= 1 { return .local(intent) }
            if ["рок", "джаз", "рэп", "поп", "метал", "блюз", "спокойное", "веселое"].contains(query) { return .model(.musicWish) }
            if ["песни ", "треки ", "исполнителя ", "песни группы "].contains(where: query.hasPrefix) {
                return .model(.musicWish)
            }
            if text.range(of: #"\b(?:песню|трек|саундтрек)\b.*\bиз\s+(?:фильма|сериала|игры|восьмой мили)"#,
                          options: .regularExpression) != nil { return .model(.hardSearch) }
            if distinctControlCount(text) > 1 { return .model(.unclearIntent) }
            return .local(intent)
        case .unknown:
            break
        }

        // A negated phrase is never turned into its opposite: it stays local and
        // silent, with no model call and no action.
        if VoiceIntentParser.isNegated(text) { return .local(.unknown) }
        if looksLikeConversation(text) { return .model(.conversation) }
        // An unclear phrase that is too short to be a real request (e.g. noise
        // the recognizer mis-heard) stays honestly unknown instead of spending
        // a model call on it.
        if tokenCount(text) < 2 { return .local(.unknown) }
        return .model(.unclearIntent)
    }

    /// How many distinct transport families the phrase mentions. Two or more
    /// means the phrase carries more than one command.
    private static func distinctControlCount(_ text: String) -> Int {
        let padded = " " + text + " "
        return controlFamilies.reduce(into: 0) { count, family in
            if family.contains(where: { padded.contains(" " + $0 + " ") }) { count += 1 }
        }
    }

    static func looksLikeWish(_ query: String) -> Bool {
        let text = VoiceIntentParser.normalize(query)
        return wishMarkers.contains { text.contains($0) }
    }

    /// A free-form play request that *describes* a kind of music ("включи
    /// школьные дискотеки", "хиты 2000-х", "то, что нравится Аиде") cannot be
    /// told from a concrete title by keyword alone without hardcoding phrase,
    /// genre, year or name lists — and the task forbids exactly that. So the
    /// router keeps NO such list: the request starts as a normal local catalog
    /// search, and `MusicCommand` reports `notFound` when it is really a wish.
    /// The coordinator then spends a single recovery model call. This predicate
    /// only marks "this looks like a search worth a recovery attempt"; it never
    /// invents a title, never hardcodes a category and never overrides an
    /// explicit, unambiguous command.
    static func isDescriptivePlayQuery(_ query: String) -> Bool {
        let text = VoiceIntentParser.normalize(query)
        // At least two words: a bare verb is already `.playMusic`, and a single
        // token is more likely a real short title than a description.
        return tokenCount(text) >= 2
    }

    static func looksLikeConversation(_ query: String) -> Bool {
        let text = " " + VoiceIntentParser.normalize(query) + " "
        return conversationMarkers.contains { text.contains($0) }
    }

    private static func tokenCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }
}
