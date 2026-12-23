import Foundation

// MARK: - Voice intent
//
// The local, offline parser that turns one recognized Russian phrase into one
// of the small, explicitly supported voice commands. It never calls a network
// service, never invents a track and never runs raw JavaScript: an unclear
// phrase stays `.unknown`, and a track request carries only the person's own
// words so the existing `CatalogSearch`/`MusicCommand` layer decides the match.

enum LegacyMusicGain {
    static func remove(from defaults: UserDefaults) {
        defaults.removeObject(forKey: "plusone.music.baseGain")
        defaults.removeObject(forKey: "plusone.music.lastAudibleGain")
    }

    static func requestsSystemVolume(_ phrase: String) -> Bool {
        guard !phrase.contains("«"), !phrase.contains("»"), !phrase.contains("\"") else { return false }
        let value = VoiceIntentParser.normalize(phrase)
        return ["громче", "сделай громче", "погромче", "музыку погромче", "вот эта нормальная погромче",
                "тише", "сделай тише", "потише", "музыку потише", "немного громче", "немного тише",
                "без звука", "верни звук"].contains(value) ||
            value.range(of: #"^громкость [0-9]{1,3}(?: процент(?:а|ов)?)?$"#, options: .regularExpression) != nil
    }
}

enum VoiceIntent: Equatable {
    case greeting
    case playMusic
    case pause
    case resume
    case next
    case previous
    case nowPlaying
    case like
    case dislike
    case openKaraoke
    case backToMusic
    case playQuery(String)
    case finishConversation
    case repeatPrompt
    /// Build 31 (P0): start a real Yandex wave. One source owns the next track;
    /// the payload names which owner.
    case wave(NextTrackOwner)
    /// P1: an era wave. The payload is the person's own words; the accepted
    /// music query is derived purely (never a fixed band discography).
    case waveEra(String)
    /// Return to +ONE's own local reserve/queue.
    case leaveWave
    case unknown

    /// A short, stable label for diagnostics. It never contains the phrasing.
    var name: String {
        switch self {
        case .greeting: return "greeting"
        case .playMusic: return "playMusic"
        case .pause: return "pause"
        case .resume: return "resume"
        case .next: return "next"
        case .previous: return "previous"
        case .nowPlaying: return "nowPlaying"
        case .like: return "like"
        case .dislike: return "dislike"
        case .openKaraoke: return "openKaraoke"
        case .backToMusic: return "backToMusic"
        case .playQuery: return "playQuery"
        case .finishConversation: return "finishConversation"
        case .repeatPrompt: return "repeatPrompt"
        case .wave: return "wave"
        case .waveEra: return "waveEra"
        case .leaveWave: return "leaveWave"
        case .unknown: return "unknown"
        }
    }

    var parameters: String {
        if case let .playQuery(query) = self { return query }
        if case let .waveEra(spoken) = self { return EraWave.query(for: spoken) ?? "—" }
        if case let .wave(owner) = self { return owner.rawValue }
        return "—"
    }
}

enum VoiceIntentParser {

    /// Verbs that ask +ONE to open a specific track. The remainder becomes the
    /// catalog query; the parser never assumes which word is the artist.
    private static let requestVerbs = ["поставь", "ставь", "вруби", "включи", "включай", "запусти", "сыграй", "найди", "поиграй"]
    private static let pauseMarkers = ["пауза", "паузу", "останови", "стоп", "приостанови"]
    private static let resumeMarkers = ["продолжить", "продолжай", "продолжи", "возобнови", "играй дальше", "дальше играй", "сними паузу", "сними с паузы"]

    /// Folds case and maps "ё" to "е", and keeps only letters/digits/space,
    /// so the comparison never depends on punctuation, ё/е or stray spacing.
    /// It deliberately does NOT use `.diacriticInsensitive`: that would strip
    /// the breve from a Cyrillic "й" and merge distinct words ("сейчас" would
    /// become "сеичас"), which breaks every keyword that contains "й".
    static func normalize(_ value: String) -> String {
        let folded = value.folding(options: [.caseInsensitive],
                                   locale: Locale(identifier: "ru_RU"))
        var mapped = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                mapped.unicodeScalars.append(scalar)
            } else {
                mapped.append(" ")
            }
        }
        let joined = mapped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return joined.replacingOccurrences(of: "ё", with: "е")
    }

    /// A command that was negated must never become its opposite. "Не включай
    /// музыку" must not start the music and "не ставь на паузу" must not pause,
    /// so a negated phrase stays honestly unknown. The check is deliberately
    /// narrow (a negative word directly before a command) so a song title that
    /// merely contains "не" (e.g. "не отпускай") is still a normal request.
    private static let negatedPhrases = [
        "не включай", "не включать", "не поставь", "не ставь", "не врубай",
        "не запускай", "не выключай", "не останавливай", "не переключай",
        "не играй", "не хочу", "не надо", "не нужно", "не делай", "не ищи",
        "не найди", "не открывай", "не верни", "не вернись", "не возвращай",
    ]

    static func isNegated(_ text: String) -> Bool {
        if text == "не" || text.hasPrefix("не ") || text.hasPrefix("пожалуйста не ") {
            return true
        }
        return negatedPhrases.contains { text.contains($0) }
    }

    /// Intents that *do* something. Used to decide whether a quoted phrase is a
    /// command the person is only talking about.
    static func isControlIntent(_ intent: VoiceIntent) -> Bool {
        switch intent {
        case .greeting, .playMusic, .pause, .resume, .next, .previous, .nowPlaying,
             .like, .dislike, .openKaraoke, .backToMusic, .finishConversation, .repeatPrompt,
             .wave, .waveEra, .leaveWave:
            return true
        case .playQuery, .unknown:
            return false
        }
    }

    /// The quoted fragments of a phrase ("…", «…», “…”). The person often quotes
    /// a command they are talking about rather than asking for it.
    static func quotedSegments(in phrase: String) -> [String] {
        let pattern = "«([^»]+)»|\"([^\"]+)\"|“([^”]+)”|‘([^’]+)’"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(phrase.startIndex..., in: phrase)
        return regex.matches(in: phrase, range: range).compactMap { match in
            for group in 1..<match.numberOfRanges {
                if let sub = Range(match.range(at: group), in: phrase) {
                    return String(phrase[sub])
                }
            }
            return nil
        }
    }

    /// True when the phrase quotes an *actionable* command. "Скажи «включи
    /// музыку»" must never actually start the music: the quoted verb is the
    /// person's subject, not a request.
    static func containsQuotedCommand(in phrase: String) -> Bool {
        for segment in quotedSegments(in: phrase) where isControlIntent(parse(segment)) {
            return true
        }
        return false
    }

    /// Parses a single phrase. Keyword order matters: a more specific command
    /// is always checked before the generic "put on a track" request. A quoted
    /// or negated command is refused first so +ONE never runs the opposite of
    /// what was said.
    static func parse(_ phrase: String) -> VoiceIntent {
        let text = normalize(phrase)
        guard !text.isEmpty else { return .unknown }

        // A quoted third-party command is a topic, not a request.
        if containsQuotedCommand(in: phrase) { return .unknown }

        let has = { (needle: String) in (" " + text + " ").contains(" " + needle + " ") }
        let hasAny = { (needles: [String]) in needles.contains(where: has) }
        if ["отмена", "закончи разговор", "хватит", "на этом все", "помолчи", "все спасибо", "пока не надо", "отдыхай"].contains(text) {
            return .finishConversation
        }
        if ["повтори", "повтори пожалуйста", "повтори варианты"].contains(text) { return .repeatPrompt }

        // An explicit dislike must be recognised before the generic negation
        // guard below turns "не нравится …" into an unknown phrase.
        if hasAny(["не нравится эта песня", "не нравится этот трек", "поставь дизлайк", "ставь дизлайк",
                   "больше не включай эту песню", "больше не включай этот трек"]) || text == "дизлайк" {
            return .dislike
        }

        // A negated command never becomes its opposite.
        if isNegated(text) { return .unknown }

        // Greeting / wake phrase.
        if has("привет") || text == "плюсик" || has("привет плюсик") {
            return .greeting
        }

        // Return to the music screen before "next/previous/back" are considered.
        if has("к музыке") || (hasAny(["музыке", "музыку"]) && hasAny(["вернись", "верни", "назад"])) {
            return .backToMusic
        }

        if has("караоке") {
            return .openKaraoke
        }

        if hasAny(["что играет", "что сейчас играет", "какая песня", "какой трек",
                   "что за песня", "что за трек", "что включено"]) ||
            ["а кто ее поет", "кто ее поет", "кто поет"].contains(text) {
            return .nowPlaying
        }

        if hasAny(["мне нравится", "нравится эта песня", "лайкни", "поставь лайк",
                   "добавь в избранное"]) || text == "лайк" {
            return .like
        }

        // Build 31 (P0): real Yandex wave commands. They are recognised before
        // the generic "put on a track" verb, otherwise "включи волну компании"
        // would become a catalog search for the words "волну компании".
        if hasAny(["вернись к локальной подборке", "вернись к подборке", "верни локальную подборку",
                   "выйди из волны", "выключи волну", "останови волну", "хватит волны"]) {
            return .leaveWave
        }
        if text.contains("волн") {
            if text.contains("компан") { return .wave(.yandexCompany) }
            if text.contains("мою волн") || text.contains("моя волн") ||
                text.contains("моей волн") || text.contains("персональн") {
                return .wave(.yandexPersonal)
            }
            return .wave(.yandexTrack)
        }

        // P1: an era request ("поставь музыку 90-х", "включи 90-е"). It opens
        // Yandex Music's own era station, so it is recognised before the generic
        // "put on a track" verb turns the decade into a band search.
        if EraWave.decadeName(in: text) != nil,
           hasAny(requestVerbs) || hasAny(["музыку", "музыка", "музыки", "эпоху", "эпоха", "эпохе"]) {
            return .waveEra(text)
        }

        // "Включи/поставь музыку" (no specific track) starts the music flow.
        if hasAny((requestVerbs + ["играй"]).map { $0 + " музыку" }) || text == "плей" {
            return .playMusic
        }

        if ["продолжи подборку", "продолжай подборку", "продолжи предыдущую подборку"].contains(text) { return .playMusic }
        if hasAny(resumeMarkers) {
            return .resume
        }

        if hasAny(pauseMarkers) { return .pause }

        if hasAny(["следующий трек", "следующая песня", "следующую песню", "следующую композицию"]) ||
            ["дальше", "нет дальше", "еще дальше", "следующий", "следующая"].contains(text) {
            return .next
        }

        if hasAny(["предыдущий трек", "предыдущая песня", "предыдущую песню"]) ||
            (has("назад") && hasAny(["трек", "песня", "песню"])) {
            return .previous
        }

        // A request for a named track: a leading verb plus the rest as query.
        if let verb = requestVerbs.first(where: { text == $0 || text.hasPrefix($0 + " ") }) {
            let remainder = String(text.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
            if remainder.isEmpty { return .playMusic }
            // Guard against the verb having swallowed a control phrase.
            if hasAny(pauseMarkers) { return .pause }
            return .playQuery(catalogQuery(remainder))
        }

        return .unknown
    }

    /// Picks a catalog result only when it is the single unambiguous best match
    /// for the person's words. A tie, a weak overlap or several distinct songs
    /// return nil so the host asks for a choice instead of playing at random.
    static func unambiguousMatch(query: String, in items: [CatalogTrack]) -> CatalogTrack? {
        if case let .resolved(item) = catalogMatch(query: query, in: items) { return item }
        return nil
    }

    static func catalogMatch(query: String, in items: [CatalogTrack]) -> VoiceCatalogResolution {
        let requested = comparisonTokens(query)
        guard !requested.isEmpty else { return .notFound }
        var scores: [UInt64: (track: CatalogTrack, score: Int)] = [:]
        var order: [UInt64] = []
        for item in items where item.reference != nil {
            let artistFields = item.creditedArtists + [item.artist]
            let artists = artistFields.map(comparisonTokens).filter { !$0.isEmpty }
            let decorated = item.title.range(
                of: #"(?i)\s*(?:\(|\[|\s[-–—]\s)[^\n]*(?:remix|live|cover|karaoke|instrumental|ремикс|концерт|кавер|караоке|инструментал)"#,
                options: .regularExpression)
            let title = comparisonTokens(item.title)
            let base = decorated.map { comparisonTokens(String(item.title[..<$0.lowerBound])) } ?? title
            guard !title.isEmpty else { continue }
            var score = 0
            if artists.contains(where: { (title + $0).sorted() == requested }) { score = 60 }
            else if title == requested { score = 40 }
            else if base != title, artists.contains(where: { (base + $0).sorted() == requested }) { score = 50 }
            else if base == requested { score = 30 }
            else if artists.contains(requested) { score = 10 }
            if score == 0 { continue }
            if score >= 30, decorated == nil, MusicRecommender.isLikelyVocalOriginal(item.title) { score += 2 }
            if scores[item.trackID] == nil { order.append(item.trackID) }
            if score > (scores[item.trackID]?.score ?? 0) { scores[item.trackID] = (item, score) }
        }
        guard let best = scores.values.map({ $0.score }).max() else { return .notFound }
        let matches = order.compactMap { scores[$0] }.filter { $0.score == best }.map { $0.track }
        if matches.count == 1, let match = matches.first { return .resolved(match) }
        return .choices(Array(matches.prefix(3)))
    }

    static func catalogQuery(_ raw: String) -> String {
        let text = normalize(raw)
        let aliases = ["эминема": "eminem", "эминем": "eminem", "эминэма": "eminem",
                       "эминэм": "eminem", "риану": "rihanna", "риана": "rihanna", "рианну": "rihanna", "рианна": "rihanna",
                       "имэджин дрэгонс": "imagine dragons", "имеджин драгонс": "imagine dragons",
                       "майкла джексона": "michael jackson", "майкл джексон": "michael jackson"]
        for prefix in ["альбом ", "песни ", "треки ", "исполнителя "] where text.hasPrefix(prefix) {
            let artist = String(text.dropFirst(prefix.count))
            return (prefix == "альбом " ? prefix : "") + (aliases[artist] ?? artist)
        }
        return aliases[text] ?? text
    }

    static func voicedCatalogMatch(query: String, in items: [CatalogTrack]) -> VoiceCatalogResolution {
        let value = catalogQuery(query)
        if value.hasPrefix("альбом ") {
            let target = String(value.dropFirst("альбом ".count))
            let matches = items.filter { $0.matchesArtist(target) && $0.reference != nil && $0.automaticContent.kind.isAllowed }
            return matches.isEmpty ? .notFound : .albumOptions(matches)
        }
        var variants = [value]
        if !value.contains(" "), value.count >= 4 {
            if value.hasSuffix("у") { variants.append(String(value.dropLast()) + "а") }
            if value.hasSuffix("ю") { variants.append(String(value.dropLast()) + "я") }
        }
        let artistTracks = items.filter { item in
            item.reference != nil && item.automaticContent.kind.isAllowed && item.creditedArtists.contains { variants.contains(normalize($0)) }
        }
        if let first = artistTracks.first,
           let label = first.creditedArtists.first(where: { variants.contains(normalize($0)) }) {
            return .artistSelection(label.trimmingCharacters(in: .whitespaces), artistTracks)
        }
        // Never confuse a canonical artist alias with an unrelated title.
        if ["eminem", "rihanna", "imagine dragons", "michael jackson"].contains(value) { return .notFound }
        for variant in variants {
            let exact = items.filter { normalize($0.title) == variant }
            if !exact.isEmpty { return catalogMatch(query: variant, in: exact) }
        }
        return catalogMatch(query: value, in: items)
    }

    private static func comparisonTokens(_ value: String) -> [String] {
        let text = normalize(value)
        let latin = text.applyingTransform(.toLatin, reverse: false) ?? text
        return latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).sorted()
    }

    static func clarification(_ reply: String, choices: [CatalogTrack]) -> CatalogTrack? {
        let groups = [["первая", "первый", "первую", "один", "1"],
                      ["вторая", "второй", "вторую", "два", "2"],
                      ["третья", "третий", "третью", "три", "3"]]
        let text = normalize(reply)
        let response = text.hasPrefix("вариант ") ? String(text.dropFirst("вариант ".count)) : text
        if let index = groups.firstIndex(where: { $0.contains(response) }), choices.indices.contains(index) {
            return choices[index]
        }
        return unambiguousMatch(query: response, in: choices)
    }
}

/// The outcome of resolving a spoken track request against the official
/// catalog. It never carries an invented id: a genuine match is a parsed
/// catalog row, otherwise +ONE asks for a choice or reports honestly.
enum VoiceCatalogResolution: Equatable {
    case resolved(CatalogTrack)
    case ambiguous
    case choices([CatalogTrack])
    case artistSelection(String, [CatalogTrack])
    case albumOptions([CatalogTrack])
    case notFound
    case failed
}

/// The prepared spoken lines. They are intentionally few and honest; +ONE only
/// announces success after the underlying action is accepted, and reports
/// waiting while it is still in progress.
enum VoiceLines {
    static let greeting = "Привет! Я Плюсик"
    static let listening = "Слушаю тебя"
    static let playingMusic = "Включаю музыку"
    static let next = "Ставлю следующую композицию"
    static let previous = "Возвращаю предыдущий трек"
    static let paused = "Хорошо, поставил музыку на паузу"
    static let resumed = "Продолжаю музыку"
    static let liked = "Поставил лайк"
    static let disliked = "Исключил песню из автоподбора"
    static let karaoke = "Открываю караоке"
    static let backToMusic = "Возвращаюсь к музыке"
    static let waveByTrack = "Включаю волну по этой песне"
    static let wavePersonal = "Включаю мою волну"
    static let waveCompany = "Включаю волну компании"
    static let waveEra = "Включаю волну по эпохе"
    static let waveReturn = "Возвращаюсь к локальной подборке"
    static let ambiguous = "Нашёл несколько песен. Уточни название или исполнителя."
    static let notFound = "Не получилось найти песню"
    static let unknown = "Не понял команду. Повтори, пожалуйста."
    static let routeUnavailable = "Встроенный микрофон и выбранный вывод сейчас недоступны вместе. Проверь подключение колонки."
    static let nothingPlaying = "Сейчас ничего не играет"
    static let permissionDenied = "Нужен доступ к микрофону и распознаванию речи."
    static let networkConsent = "Распознавание на устройстве недоступно. Нужно разрешение на сетевую обработку."
    static let unavailable = "Распознавание речи недоступно на этом устройстве."
    static let cancelled = "Отменено"
}
