import Foundation

// MARK: - Yandex wave ownership (Build 31, P0)
//
// Build 31 introduces a real Yandex-owned wave on the official web player.
// From the moment +ONE starts a wave, exactly one source may choose the next
// track. While the wave is active the local reserve, the local queue recovery
// and the automatic theme refill are all suspended: Yandex Music itself
// advances the music, and +ONE only observes and confirms it. The local
// randomizer stays fully available behind an explicit return.
//
// Everything here is pure and page-independent so the single-owner policy is
// covered by unit tests without a live Yandex page or a device.

/// The one source allowed to choose the next track for the current music.
enum NextTrackOwner: String, Codable, CaseIterable {
    /// +ONE's own reserve/queue/search picks the next track.
    case local
    /// "Моя волна по треку": Yandex Music continues from a chosen seed track.
    case yandexTrack
    /// The account's personal wave, started from the home page.
    case yandexPersonal
    /// The company wave (P0.1): +ONE only chooses the seed, Yandex continues.
    case yandexCompany
    /// P1: an era wave. The person asks for a decade ("музыка 90-х") and Yandex
    /// Music's own era station continues. It is never a fixed band discography.
    case yandexEra

    var isYandex: Bool { self != .local }

    /// The label for an *evidenced* source. It is never shown when the source
    /// has not been proven — see `WaveSession.sourceLabel`.
    var requestedLabel: String {
        switch self {
        case .local: return "Локальная подборка +ONE"
        case .yandexTrack: return "Яндекс Музыка · волна по треку"
        case .yandexPersonal: return "Яндекс Музыка · моя волна"
        case .yandexCompany: return "Яндекс Музыка · волна компании"
        case .yandexEra: return "Яндекс Музыка · волна по эпохе"
        }
    }
}

/// How the current music was evidenced. A bare title change never proves a
/// wave; each step is a stronger, separate fact.
enum WaveEvidence: String, Codable {
    /// The command was sent; nothing is proven yet.
    case requested
    /// The seed track really moved: a fresh position beyond its start.
    case firstSound
    /// A later track was confirmed by position + metadata after a natural end,
    /// with no +ONE launch in between.
    case transition
    /// The player itself exposed a real own-next signal.
    case sourceConfirmed
    /// The source could not be evidenced on this build.
    case unconfirmed
}

/// The active wave. Exactly one generation is live; a late callback from an
/// older generation is ignored, so a stale page can never revive a closed wave.
struct WaveSession: Equatable {
    var owner: NextTrackOwner
    var generation: Int
    /// "manual" | "voice" | "company" | "personal"
    var initiator: String
    /// Anonymized relation to the seed track: "artist — title". Never a URL,
    /// a query string or an account identifier.
    var seedLabel: String
    var startedAt: Double
    var evidence: WaveEvidence = .requested
    var confirmedTransitions = 0
    /// How many times +ONE itself launched a local track while this wave was
    /// active. It must stay zero while Yandex owns the next track.
    var localLaunches = 0

    var isYandex: Bool { owner.isYandex }

    /// The label for display. A Yandex wave whose source is not evidenced is
    /// honestly shown as "источник не подтверждён" rather than being called a
    /// wave the app cannot prove.
    var sourceLabel: String {
        guard owner.isYandex else { return NextTrackOwner.local.requestedLabel }
        return (evidence == .sourceConfirmed || evidence == .transition)
            ? owner.requestedLabel
            : "Яндекс Музыка · источник не подтверждён"
    }
}

/// Pure policy so the single-owner rule is covered without a live page.
enum WaveGate {
    /// May +ONE refill its reserve, recover its queue or auto-start a local
    /// track right now?
    static func allowsLocalSelection(_ wave: WaveSession?) -> Bool {
        guard let wave else { return true }
        return !wave.isYandex
    }

    /// On a natural end, may +ONE request its own next track? In a Yandex wave
    /// the web player advances itself, so this must stay false.
    static func shouldRequestLocalPlayback(onNaturalEnd wave: WaveSession?) -> Bool {
        allowsLocalSelection(wave)
    }

    /// "Следующий"/"Пропусти" inside an active wave must be a transport command
    /// on the same owner, never the start of a new wave.
    static func nextKeepsWave(_ wave: WaveSession?) -> Bool {
        wave?.isYandex ?? false
    }

    /// Only the newest generation may mutate the wave.
    static func isCurrent(_ wave: WaveSession?, generation: Int) -> Bool {
        wave?.generation == generation
    }
}

/// P0.1: the pure schedule of the company wave. +ONE picks one starting song
/// that fits the active company and, after every two naturally completed songs,
/// rotates the wave to the next guest taste. The identity of a guest never
/// leaves the device and is never guessed — only a plain music query is used.
/// Kept pure so the rotation is covered on synthetic guest data.
enum CompanyWavePlan {
    /// The wave re-seeds itself after this many naturally completed songs.
    static let songsPerSeed = 2

    /// Which taste seeds the wave after `completedSongs` natural completions.
    /// `nil` means the company has no usable taste, so the wave stays personal.
    static func seedIndex(completedSongs: Int, tasteCount: Int) -> Int? {
        guard tasteCount > 0 else { return nil }
        return (max(0, completedSongs) / songsPerSeed) % tasteCount
    }

    /// True only on the second, fourth, ... completion — never on the first, so
    /// the opening seed is always the first guest's first real taste.
    static func shouldRotate(completedSongs: Int) -> Bool {
        completedSongs > 0 && completedSongs % songsPerSeed == 0
    }
}

// MARK: - Era wave (Build 31, P1)
//
// "Поставь музыку 90-х" must open Yandex Music's own era station, never a
// fixed discography of one band (Hi-Fi, "Отпетые мошенники" and the like). The
// helper only turns the person's words into a plain music query — it never
// names an artist — so the direction stays Yandex's. Kept pure so the mapping
// is covered without a live page.

/// The pure mapping from a spoken era request to a plain Yandex Music query.
enum EraWave {
    /// A plain query for the person's era request, or `nil` when the words do
    /// not name an era (then the request is handled as an ordinary search).
    /// A qualifier the person added ("танцевальное") is kept, so the query stays
    /// close to what they said while always naming the era.
    static func query(for spoken: String) -> String? {
        let text = spoken.lowercased()
        guard let decade = decadeName(in: text) else { return nil }
        if let mood = moodAdjective(in: text) { return "\(mood) музыка \(decade)" }
        return "музыка \(decade)"
    }

    /// True when one token is exactly the decade ("90", "90-х" → "90 х") or the
    /// decade plus a short, non-numeric suffix ("90ые", "2000х"). A longer or
    /// numeric tail ("90210", "900") is a title, not an era, so it never maps.
    private static func matchesDecade(_ token: Substring, _ digits: String) -> Bool {
        guard token.hasPrefix(digits) else { return false }
        let suffix = token.dropFirst(digits.count)
        return suffix.count <= 2 && suffix.allSatisfy { !$0.isNumber }
    }

    /// The decade name exactly as Yandex Music writes it ("90-х"), or `nil`.
    /// Punctuation is already stripped by the parser, so "90-е" arrives as the
    /// tokens "90" and "е"; a leading decade token is therefore enough.
    static func decadeName(in text: String) -> String? {
        for token in text.split(separator: " ") {
            if matchesDecade(token, "2000") { return "2000-х" }
            if matchesDecade(token, "90") { return "90-х" }
            if matchesDecade(token, "80") { return "80-х" }
        }
        if text.contains("девяност") { return "90-х" }
        if text.contains("восьмидесят") { return "80-х" }
        if text.contains("двухтысячн") || text.contains("нулевых") { return "2000-х" }
        return nil
    }

    /// A neutral, gender-matched adjective for a mood the person named, or
    /// `nil`. Only a small fixed set is mapped; nothing is invented.
    static func moodAdjective(in text: String) -> String? {
        let table: [(String, String)] = [
            ("танцевальн", "танцевальная"),
            ("спокойн", "спокойная"),
            ("весёл", "весёлая"),
            ("весел", "весёлая"),
            ("грустн", "грустная"),
            ("романтичн", "романтичная"),
            ("быстр", "быстрая"),
        ]
        return table.first { text.contains($0.0) }?.1
    }

    /// The full-page address that opens the era station. Built through the same
    /// music.yandex.ru search URL the app already trusts, so no new host or
    /// parameter is introduced.
    static func searchURL(for spoken: String) -> String? {
        guard let query = query(for: spoken) else { return nil }
        return YandexTrackReference.searchURL(query)?.absoluteString
    }
}

// MARK: - One deferred manual order (Build 31, P1)
//
// Inside an active Yandex wave the person may put a single track "to play next"
// ("Играть следующим"). It never interrupts the current song: it starts once on
// the next natural end or explicit skip and then hands the music back to the
// wave it came from. A second order replaces the first, and "Включить сейчас"
// cancels it. B never becomes a new base for the music. The rules are pure so
// they are covered without a live player.

/// A single deferred manual order and the wave it must return to.
struct DeferredOrder: Equatable {
    var track: YandexTrackReference
    var title: String
    var artist: String
    /// The wave the music returns to once the order has played. Captured when
    /// the order is placed, so replacing B never changes the direction.
    var returnOwner: NextTrackOwner
    var returnSeedLabel: String
    /// The full-page address that restores the original wave. Kept only for the
    /// in-app return and never written to diagnostics.
    var returnURL: String
    /// How many times the order has started. It is a single interruption, so it
    /// must never exceed one.
    var launches = 0
    /// True while the order plays and the original wave is still owed. It stops
    /// a second natural end from relaunching the same order.
    var awaitingReturn = false

    var isSpent: Bool { launches >= 1 }
}

/// The pure rules of the one deferred order.
enum DeferredOrderPlan {
    /// Puts `next` in place. A second order replaces the first but keeps the
    /// original return target, so B can never become the new direction.
    static func place(_ current: DeferredOrder?, with next: DeferredOrder) -> DeferredOrder {
        DeferredOrder(track: next.track, title: next.title, artist: next.artist,
                      returnOwner: current?.returnOwner ?? next.returnOwner,
                      returnSeedLabel: current?.returnSeedLabel ?? next.returnSeedLabel,
                      returnURL: current?.returnURL ?? next.returnURL)
    }

    /// May the order start right now? A pause, a lost network or active speech
    /// ducking all leave it waiting — it is never started into a dead player.
    /// A spent or already-playing order never starts twice.
    static func canStart(_ order: DeferredOrder?, paused: Bool, networkDown: Bool,
                         ducked: Bool) -> Bool {
        guard let order, !order.isSpent, !order.awaitingReturn else { return false }
        return !paused && !networkDown && !ducked
    }

    /// The order has started: record it and mark the wave as owed a return.
    static func started(_ order: DeferredOrder) -> DeferredOrder {
        var order = order
        order.launches += 1
        order.awaitingReturn = true
        return order
    }

    /// Is there a return to make — an order that played and still owes the
    /// original wave? Only then is the wave re-entered.
    static func needsReturn(_ order: DeferredOrder?) -> Bool {
        order?.awaitingReturn ?? false
    }
}
