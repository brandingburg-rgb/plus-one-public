import SwiftUI
import WebKit
import Combine
import Foundation
import AVFoundation
import MediaPlayer
import NaturalLanguage
import Translation
import UIKit
import UniformTypeIdentifiers

// MARK: - Track identity

struct SongKey: Codable, Hashable {
    let title: String
    let artist: String
    let durationSeconds: Int
}

struct YandexTrackReference: Hashable {
    let albumID: UInt64
    let trackID: UInt64

    init?(_ link: String) {
        guard let url = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "music.yandex.ru",
              url.user == nil, url.password == nil, url.port == nil else { return nil }

        let path = url.percentEncodedPath.split(separator: "/")
        let ids: (Substring, Substring)
        if path.count == 4, path[0] == "album", path[2] == "track" {
            ids = (path[1], path[3])
        } else if path.count == 5, path[0] == "iframe", path[1] == "album", path[3] == "track" {
            ids = (path[2], path[4])
        } else if path.count == 4, path[0] == "iframe", path[1] == "track" {
            ids = (path[3], path[2])
        } else if path == ["iframe"], let fragment = url.percentEncodedFragment {
            let parts = fragment.split(separator: "/")
            guard parts.count == 3, parts[0] == "track" else { return nil }
            ids = (parts[2], parts[1])
        } else {
            return nil
        }

        guard ids.0.allSatisfy({ $0.isASCII && $0.isNumber }),
              ids.1.allSatisfy({ $0.isASCII && $0.isNumber }),
              let album = UInt64(ids.0), album > 0,
              let track = UInt64(ids.1), track > 0 else { return nil }
        albumID = album
        trackID = track
    }

    var shareLink: String { "https://music.yandex.ru/album/\(albumID)/track/\(trackID)" }
    var widgetLink: String { "https://music.yandex.ru/iframe/album/\(albumID)/track/\(trackID)" }

    static func searchURL(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "music.yandex.ru"
        components.path = "/search"
        components.queryItems = [
            URLQueryItem(name: "text", value: text),
            URLQueryItem(name: "type", value: "tracks"),
        ]
        let query = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components.percentEncodedQuery = query
        return components.url
    }
}

struct MusicQueue {
    private(set) var tracks: [YandexTrackReference] = []

    init(links: String) {
        for link in links.split(separator: "\n") {
            if let track = YandexTrackReference(String(link)) { add(track) }
        }
    }

    var links: String { tracks.map(\.shareLink).joined(separator: "\n") }

    mutating func add(_ track: YandexTrackReference) {
        if !tracks.contains(track) { tracks.append(track) }
    }

    mutating func remove(_ track: YandexTrackReference) {
        tracks.removeAll { $0 == track }
    }

    mutating func prepend(_ track: YandexTrackReference) {
        remove(track)
        tracks.insert(track, at: 0)
    }

    mutating func move(from: IndexSet, to: Int) {
        guard to >= 0, to <= tracks.count, from.allSatisfy(tracks.indices.contains) else { return }
        tracks.move(fromOffsets: from, toOffset: to)
    }
}

struct QueueNavigation {
    private(set) var current: YandexTrackReference?
    private(set) var history: [YandexTrackReference] = []
    private(set) var pending: YandexTrackReference?
    private var goingBack = false
    private var explicitSelection = false
    func shouldSeed(_ track: YandexTrackReference) -> Bool { explicitSelection && pending == track }
    var awaitingSeed: Bool { explicitSelection && pending != nil }

    mutating func request(_ track: YandexTrackReference, previous: Bool, explicit: Bool = false) {
        explicitSelection = explicit
        pending = track
        goingBack = previous
    }

    mutating func confirm(_ track: YandexTrackReference, queue: inout MusicQueue) {
        guard track == pending else { return }
        if goingBack, track == history.last {
            history.removeLast()
            if let current, current != track { queue.prepend(current) }
        } else if let current, current != track {
            history.append(current)
        }
        queue.remove(track)
        current = track
        pending = nil
    }

    mutating func leaveWidget() {
        pending = nil
        current = nil
    }

    mutating func cancelPending() {
        pending = nil
        goingBack = false
    }
}

extension QueueNavigation {
    /// The track a manual "Previous" returns to, if the history has one.
    /// History never contains duplicates of the current track.
    var previousTrack: YandexTrackReference? { history.last }
}

extension MusicQueue {
    /// The track a manual "Next" opens, if the queue still has one.
    /// An empty queue must not look like a successful Next.
    var nextUp: YandexTrackReference? { tracks.first }
}

// MARK: - Smart Music Flow

/// Whether a playable slot was chosen by the person or by +ONE.
enum QueueOrigin: String {
    case manual
    case automatic
}

/// One playable slot in the Smart Music Flow plan. Manual slots come from the
/// person's queue; automatic slots are the local reserve built ahead of time.
struct QueueItem: Hashable {
    let track: YandexTrackReference
    var origin: QueueOrigin
    var title: String?
    var artist: String?
    var catalogType: String? = nil
}

enum CatalogContent: String {
    case music, audiobook, podcast, lecture, other, unknown

    var isAllowed: Bool { self == .music || self == .unknown }

    static func spokenSeries(in candidates: [CatalogTrack]) -> Set<UInt64> {
        let number = try! NSRegularExpression(pattern: #"(?i)(?:\bчасть|\bpart|\bглава|\bвыпуск)\s+(\d{1,3})\s*[.!]?\s*$"#)
        var groups: [String: [(UInt64, String)]] = [:]
        for entry in candidates where entry.automaticContent.kind == .unknown {
            let title = entry.title
            let range = NSRange(title.startIndex..., in: title)
            guard title.count >= 60, let match = number.firstMatch(in: title, range: range),
                  let suffix = Range(match.range, in: title),
                  let ordinal = Range(match.range(at: 1), in: title) else { continue }
            let prefix = String(title[..<suffix.lowerBound])
            let normalized = VoiceIntentParser.normalize(prefix)
            let knownFormat = normalized.contains("это было в россии музыка") && prefix.contains("«") && prefix.contains("»")
            let explicitSpeech = ["лекция", "лекторий", "аудиокнига", "подкаст", "интервью"]
                .contains { (" " + normalized + " ").contains(" " + $0 + " ") }
            let authors = entry.artist.split(separator: ",").map { VoiceIntentParser.normalize(String($0)) }.sorted()
            guard knownFormat || (explicitSpeech && authors.count >= 2) else { continue }
            groups[normalized + "|" + authors.joined(separator: ",") + (knownFormat ? "|known" : ""), default: []]
                .append((entry.trackID, String(title[ordinal])))
        }
        return Set(groups.flatMap { key, items in
            Set(items.map { $0.1 }).count >= (key.hasSuffix("|known") ? 2 : 3) ? items.map { $0.0 } : []
        })
    }

    static func classify(type: String?, title: String?, artist: String?) -> (kind: Self, source: String) {
        if let type, type.hasPrefix("category:"),
           let category = Self(rawValue: String(type.dropFirst("category:".count))) {
            return (category, "public-category")
        }
        switch type {
        case "music": return (.music, "catalog")
        case "audiobook": return (.audiobook, "catalog")
        case "podcast": return (.podcast, "catalog")
        case "lecture": return (.lecture, "catalog")
        case "other": return (.other, "catalog")
        default: break
        }
        let title = title ?? ""
        let artist = artist ?? ""
        func contains(_ value: String, _ pattern: String) -> Bool {
            value.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        if contains(title, #"^\s*(глава\s+\d+|chapter\s+\d+)(\b|\s|[.:])"#),
           contains(artist, #"\b(аудиокниги|аудиокнига|audiobooks?|читает|narrated by)\b"#) {
            return (.audiobook, "heuristic")
        }
        if contains(title, #"^\s*(выпуск|эпизод|episode)\s*[№#]?\s*\d+"#),
           contains(artist, #"\b(подкаст|podcast)\b"#) {
            return (.podcast, "heuristic")
        }
        if contains(title, #"^\s*(?:(лекция|lecture)\s*(№\s*)?\d+|лекци[яи]\s+(?:по|об?|из)\s+\S|lecture\s+on\s+\S)"#),
           contains(artist, #"\b(лекторий|курс лекций|лекционный курс|lecture series)\b"#) {
            return (.lecture, "heuristic")
        }
        if contains(title, #"^\s*(интервью с|interview with)\s+\S"#),
           contains(artist, #"\b(радиопередача|разговорное шоу|talk show)\b"#) {
            return (.other, "heuristic")
        }
        return (.unknown, "none")
    }
}

/// Which search produced a result: the person's own query or the background
/// Smart Music Flow refill. The person's search always takes priority.
enum SearchOrigin: String {
    case manual
    case automatic
}

/// A small, honest, fully local recommender. It never calls a recommendation
/// API, never extracts tokens and never invents metadata: it only reorders the
/// public catalog search results that +ONE already receives from the same
/// search it uses for manual queries.
struct MusicRecommender {
    /// BUG-011: a neutral, varied set of fallback artists for a brand-new party
    /// when no guest taste is known yet. The owner's explicitly disliked
    /// Imagine Dragons seed was removed from production: no artist is hardcoded
    /// as a permanent starter, and the previous starter placeholder was the
    /// cause of "постоянно стартует Imagine Dragons".
    static let starterArtists = ["Баста", "Miyagi", "Eminem", "Кино"]
    static let starterQueries = starterArtists
    static let discoveryQueries = ["поп хиты 2000-х", "рэп хиты 2010-х", "рок 90-х", "инди поп хиты"]
    static let otherArtists = ["Земфира", "Linkin Park", "Daft Punk", "Adele", "Oxxxymiron", "Сплин"]

    /// BUG-011: the owner's own default block-list for automatic recommendations
    /// only. It is a preference, not a global ban — a manual search or a direct
    /// artist request still finds these artists. Normalized for comparison.
    static let defaultBlockedArtists: Set<String> = ["imagine dragons"]

    /// P3: the fewest positions between two tracks by the same primary artist in
    /// an automatic reserve. Six means at least five other tracks in between. It
    /// relaxes step by step when the pool is too small, so it never stalls.
    static let minArtistGap = 6

    /// Titles that usually mean an instrumental, a karaoke track or a cover.
    private static let unwantedTitleMarkers = [
        "инструментал", "instrumental", "караоке", "karaoke", "минус",
        "backing track", "кавер", "cover version", "tribute",
    ]

    /// A transparent heuristic: no original vocal is expected when the title
    /// names an instrumental, karaoke or cover version. Nothing is invented —
    /// the title is used exactly as the public catalog returned it.
    static func isLikelyVocalOriginal(_ title: String) -> Bool {
        let lowered = title.lowercased()
        return !unwantedTitleMarkers.contains { lowered.contains($0) }
    }

    static func normalize(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func matchesArtist(_ query: String, credits: String) -> Bool {
        let expected = VoiceIntentParser.normalize(query)
        return !expected.isEmpty && VoiceIntentParser.normalize(credits) == expected
    }

    static func artistHint(for query: String) -> String? {
        let normalized = VoiceIntentParser.normalize(query)
        return starterArtists.first {
            let artist = VoiceIntentParser.normalize($0)
            return normalized == artist || normalized.hasSuffix(" " + artist)
        }
    }

    /// Orders the candidates from one search page. Excludes the current track
    /// and everything already queued or recently played, drops obvious
    /// karaoke/instrumental/cover titles, and steers away from the artists
    /// heard most recently. Returns nil when nothing acceptable is left.
    ///
    /// P0-3, a compact local recommendation pipeline over exactly the public
    /// catalog rows +ONE already receives (no API, no server, no invented id):
    ///   1. candidate generation/filter — non-music, block-list, dislikes, the
    ///      current queue/recent and obvious version titles are removed;
    ///   2. scoring — theme/kind, the person's own likes, the company's own
    ///      tastes and a novelty term for a fresh artist;
    ///   3. re-ranking — artists are spread out so a reserve never plays one
    ///      artist back-to-back while a workable alternative exists, targeting
    ///      4+ distinct artists per 10 automatic tracks.
    /// Theme and exclusions are constraints, never traded away for a score.
    static func recommend(
        from candidates: [CatalogTrack],
        excluding excluded: Set<YandexTrackReference>,
        recentArtists: [String],
        favoriteArtists: Set<String>,
        limit: Int,
        queryArtist: String? = nil,
        dislikedIDs: Set<UInt64> = [],
        guestArtists: Set<String> = [],
        blockedArtists blocked: Set<String> = MusicRecommender.defaultBlockedArtists
    ) -> [CatalogTrack] {

        guard limit > 0 else { return [] }

        // BUG-011: the owner's own block-list applies to automatic
        // recommendations only. An explicit artist request (queryArtist) is a
        // manual choice, so the block-list never hides an artist the person
        // asked for by name. Entries are compared normalized.
        let blockedByOwner = queryArtist == nil ? Set(blocked.map(normalize)) : []
        let blockedArtists = Set(recentArtists.prefix(2).map(normalize))
        let spoken = CatalogContent.spokenSeries(in: candidates)
        let excludedIDs = Set(excluded.map(\.trackID))
        let likes = Set(favoriteArtists.map(normalize))
        let guests = Set(guestArtists.map(normalize))
        let recent = Set(recentArtists.map(normalize))
        var seenKeys = Set<UInt64>()
        var ranked: [(CatalogTrack, Int)] = []

        // A row matches a preference when *any* of its credits does, so a
        // co-credited track ("Гость, Баста") still honours a guest who likes one
        // of its artists. Nothing is invented: only the catalog's own credits.
        func credited(_ track: CatalogTrack, matches set: Set<String>) -> Bool {
            if set.contains(normalize(track.artist)) { return true }
            return track.creditedArtists.contains { set.contains(normalize($0)) }
        }

        func accept(_ candidate: CatalogTrack, respectArtistGuard: Bool) -> Bool {
            guard let reference = candidate.reference,
                  !excludedIDs.contains(reference.trackID),
                  !dislikedIDs.contains(reference.trackID),
                  !seenKeys.contains(reference.trackID),
                  !spoken.contains(candidate.trackID),
                  candidate.automaticContent.kind.isAllowed,
                  isLikelyVocalOriginal(candidate.title) else { return false }
            if let queryArtist, !candidate.matchesArtist(queryArtist) { return false }
            let artist = normalize(candidate.artist)
            if blockedByOwner.contains(artist) { return false }
            if respectArtistGuard, blockedArtists.contains(artist) { return false }
            // Only a genuinely accepted candidate is remembered, so the relaxed
            // second pass can still admit a skipped artist.
            seenKeys.insert(reference.trackID)
            // Stage 2: a small, normalized score. Kind is the base; the person's
            // own like and a guest's declared taste both lift an artist; nothing
            // invents metadata.
            var score = candidate.automaticContent.kind == .music ? 8 : 0
            if credited(candidate, matches: likes) { score += 3 }
            if credited(candidate, matches: guests) { score += 2 }
            ranked.append((candidate, score))
            return true
        }

        for candidate in candidates { _ = accept(candidate, respectArtistGuard: true) }

        // If the artist guard removed everything workable, relax it once so the
        // reserve can still be filled instead of stalling forever.
        if ranked.count < limit {
            for candidate in candidates { _ = accept(candidate, respectArtistGuard: false) }
        }

        // Deterministic order: higher score first; among equal scores a fresh
        // artist (not one of the person's own likes and not just heard) ranks a
        // little above a familiar one (the exploration term), then the original
        // catalog order breaks ties so a result is reproducible.
        func primaryArtist(_ track: CatalogTrack) -> String {
            normalize(track.creditedArtists.first ?? track.artist)
        }
        func isFresh(_ track: CatalogTrack) -> Bool {
            !credited(track, matches: likes) && !credited(track, matches: recent)
        }
        var remaining = ranked.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            if isFresh($0.0) != isFresh($1.0) { return isFresh($0.0) }
            return $0.0.trackID < $1.0.trackID
        }.map(\.0)

        // An explicit artist request is a manual choice: keep the catalog's own
        // order without the diversity pass, so every track of that artist stays.
        if queryArtist != nil { return Array(remaining.prefix(limit)) }

        // Stage 3: re-rank by primary credited artist.
        //   * never repeat the artist that just played while an alternative exists;
        //   * spread artists so at least `minArtistGap - 1` other tracks separate
        //     two tracks by the same artist (target 5 in between) when the pool
        //     allows it;
        //   * if the pool is too small the spacing relaxes step by step — the
        //     queue is never left empty and the loop always terminates.
        var selected: [CatalogTrack] = []
        var counts: [String: Int] = [:]
        var lastUsed: [String: Int] = [:]
        var lastArtist = recentArtists.first.map(normalize)
        func spaced(_ artist: String) -> Bool {
            guard let used = lastUsed[artist] else { return true }
            return selected.count - used >= MusicRecommender.minArtistGap
        }
        while !remaining.isEmpty && selected.count < limit {
            let position = selected.count
            let alternatives = remaining.indices.filter { primaryArtist(remaining[$0]) != lastArtist }
            // Relax in stages: prefer artists that respect the spacing, then any
            // non-consecutive artist, and only then the artist that just played
            // when it is the only one left.
            var indices = alternatives.isEmpty ? Array(remaining.indices) : alternatives
            let spacedIndices = indices.filter { spaced(primaryArtist(remaining[$0])) }
            if !spacedIndices.isEmpty { indices = spacedIndices }
            let index = indices.min { lhs, rhs in
                let left = primaryArtist(remaining[lhs])
                let right = primaryArtist(remaining[rhs])
                if counts[left, default: 0] != counts[right, default: 0] {
                    return counts[left, default: 0] < counts[right, default: 0]
                }
                if lastUsed[left, default: -1] != lastUsed[right, default: -1] {
                    return lastUsed[left, default: -1] < lastUsed[right, default: -1]
                }
                return lhs < rhs
            } ?? 0
            let next = remaining.remove(at: index)
            let artist = primaryArtist(next)
            counts[artist, default: 0] += 1
            lastUsed[artist] = position
            lastArtist = artist
            selected.append(next)
        }
        return selected
    }
}

/// Local +ONE music preferences. They are honest and minimal: the person's
/// own likes and the metadata of tracks +ONE has already seen. A track that was
/// merely auto-played is not a favourite until the person likes it. Nothing is
/// synced with Yandex Music and no separate favourites screen exists.
enum TrackPreference: Equatable { case neutral, liked, disliked }

final class MusicPreferences: ObservableObject {

    static let shared = MusicPreferences()

    private let defaults: UserDefaults
    private let key = "plusone.smartflow.v1"

    @Published private var favoriteKeys: Set<String> = []
    private var meta: [String: QueueMetadata] = [:]
    @Published private(set) var exclusions: [String: QueueMetadata] = [:]

    private struct Store: Codable {
        var favorites: [String] = []
        var meta: [String: QueueMetadata] = [:]
        var exclusions: [String: QueueMetadata]?
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let store = try? JSONDecoder().decode(Store.self, from: data) {
            favoriteKeys = Set(store.favorites)
            meta = store.meta
            exclusions = store.exclusions ?? [:]
        }
    }

    static func id(_ track: YandexTrackReference) -> String { "\(track.albumID):\(track.trackID)" }

    func remember(_ track: YandexTrackReference, title: String, artist: String) {
        meta[Self.id(track)] = QueueMetadata(title: title, artist: artist)
        save()
    }

    func isFavorite(_ track: YandexTrackReference) -> Bool {
        favoriteKeys.contains { $0.split(separator: ":").last.flatMap { UInt64($0) } == track.trackID }
    }

    func setFavorite(_ track: YandexTrackReference, liked: Bool) {
        favoriteKeys = favoriteKeys.filter { $0.split(separator: ":").last.flatMap { UInt64($0) } != track.trackID }
        if liked {
            favoriteKeys.insert(Self.id(track))
            exclusions.removeValue(forKey: String(track.trackID))
        }
        save()
    }

    static func exclusionKey(track: YandexTrackReference?, song: SongKey) -> String {
        track.map { String($0.trackID) } ?? "metadata:\(metadataKey(title: song.title, artist: song.artist))"
    }

    private static func metadataKey(title: String, artist: String) -> String {
        VoiceIntentParser.normalize(title) + "|" + VoiceIntentParser.normalize(artist)
    }

    func preference(track: YandexTrackReference?, song: SongKey, legacyLiked: Bool) -> TrackPreference {
        if exclusions[Self.exclusionKey(track: track, song: song)] != nil ||
            exclusions["metadata:\(Self.metadataKey(title: song.title, artist: song.artist))"] != nil { return .disliked }
        return legacyLiked || track.map(isFavorite) == true ? .liked : .neutral
    }

    func setDisliked(track: YandexTrackReference?, song: SongKey) {
        if let track { setFavorite(track, liked: false) }
        exclusions[Self.exclusionKey(track: track, song: song)] = QueueMetadata(title: song.title, artist: song.artist)
        save()
    }

    func removeExclusion(_ key: String) {
        exclusions.removeValue(forKey: key)
        save()
    }

    func clearExclusion(track: YandexTrackReference?, song: SongKey) {
        let fallback = Self.exclusionKey(track: nil, song: song)
        exclusions.removeValue(forKey: fallback)
        exclusions.removeValue(forKey: Self.exclusionKey(track: track, song: song))
        save()
    }

    var dislikedIDs: Set<UInt64> { Set(exclusions.keys.compactMap { UInt64($0) }) }

    func isExcluded(_ track: YandexTrackReference, title: String?, artist: String?) -> Bool {
        exclusions[String(track.trackID)] != nil ||
            exclusions["metadata:\(Self.metadataKey(title: title ?? "", artist: artist ?? ""))"] != nil
    }

    func artist(for track: YandexTrackReference) -> String {
        meta[Self.id(track)]?.artist ?? ""
    }

    func title(for track: YandexTrackReference) -> String {
        meta[Self.id(track)]?.title ?? ""
    }

    var favoriteArtists: Set<String> {
        Set(favoriteKeys.compactMap { meta[$0]?.artist }.map(MusicRecommender.normalize).filter { !$0.isEmpty })
    }

    var backupFavorites: [String] {
        favoriteKeys.sorted().compactMap { entry in
            let parts = entry.split(separator: ":")
            guard parts.count == 2, let album = UInt64(parts[0]), let id = UInt64(parts[1]), album > 0, id > 0 else { return nil }
            return "https://music.yandex.ru/album/\(album)/track/\(id)"
        }
    }

    func mergeBackup(favorites: [String], dislikes: [UInt64]) {
        for item in favorites.compactMap(YandexTrackReference.init) where exclusions[String(item.trackID)] == nil {
            favoriteKeys.insert(Self.id(item))
        }
        let likedIDs = Set(favoriteKeys.compactMap { $0.split(separator: ":").last.flatMap { UInt64($0) } })
        for id in dislikes where !likedIDs.contains(id) && exclusions[String(id)] == nil {
            exclusions[String(id)] = QueueMetadata(title: "Трек \(id)", artist: "")
        }
        save()
    }

    private func save() {
        let store = Store(favorites: Array(favoriteKeys), meta: meta, exclusions: exclusions)
        if let data = try? JSONEncoder().encode(store) {
            defaults.set(data, forKey: key)
        }
    }
}

/// The Smart Music Flow state machine. Pure logic keeps the continuous-playback
/// decisions testable without SwiftUI or WebKit.
struct SmartFlow {

    struct Query {
        let text: String
        let artist: String?
        let group: String
    }

    enum Intent: String { case start, advance, naturalEnd }

    enum State: String {
        case idle
        case discovering
        case ready
        case exhausted
        case failed
    }

    /// Aim for this many automatic tracks; top up when the reserve runs low.
    static let reserveTarget = 6
    static let reserveLow = 3
    /// Bounded automatic search attempts before +ONE reports an honest stop.
    static let attemptLimit = 4

    private(set) var state: State = .idle
    private(set) var attempts = 0
    private(set) var queryIndex = 0
    private(set) var lastQuery: String?
    private(set) var queryDetail: Query?
    private(set) var intent: Intent?
    private(set) var launchFailures = 0

    var isDiscovering: Bool { state == .discovering }
    var canAttempt: Bool { state != .exhausted && attempts < Self.attemptLimit }

    /// Rotates through the starter queries so repeated refills vary. BUG-011:
    /// when the company has known favourites, the first automatic query starts
    /// from that real taste instead of a fixed placeholder artist, so a new
    /// party begins from the first active guest's taste rather than always from
    /// the same hardcoded artist.
    mutating func nextQuery(favorites: Set<String> = [], history: [String] = [], tastes: [String] = []) -> String {
        let index = queryIndex
        queryIndex += 1
        let slot = index % Self.attemptLimit
        let rotation = index / Self.attemptLimit
        let query: Query
        let companyFavorites = favorites.sorted()
        switch slot {
        case 0, 1:
            // BUG-005: when the active company has known tastes, rotate through
            // *each guest's own* ordered taste instead of a fixed placeholder
            // artist, so the second guest is honoured too and not ignored. A
            // guest's excluded artists are already removed in `tastes`.
            if !tastes.isEmpty {
                let artist = tastes[index % tastes.count]
                query = Query(text: artist, artist: artist, group: "guest-taste")
            } else if slot == 0, index == 0, let taste = companyFavorites.first {
                query = Query(text: taste, artist: taste, group: "guest-taste")
            } else {
                let artists = MusicRecommender.starterArtists
                let artist = artists[(slot + rotation * 2) % artists.count]
                query = Query(text: artist, artist: artist, group: "starter")
            }
        case 2:
            let seeds = MusicRecommender.discoveryQueries
            query = Query(text: seeds[rotation % seeds.count], artist: nil, group: "discovery")
        default:
            var seen = Set<String>()
            let artists = (companyFavorites + history + MusicRecommender.otherArtists).filter {
                !$0.isEmpty && seen.insert(MusicRecommender.normalize($0)).inserted
            }
            let artist = artists[rotation % artists.count]
            query = Query(text: artist, artist: artist, group: "preferences-history")
        }
        queryDetail = query
        lastQuery = query.text
        return query.text
    }

    mutating func beginAttempt() {
        state = .discovering
        attempts += 1
    }

    mutating func requestPlayback(_ intent: Intent, explicit: Bool) {
        if explicit { reopen() }
        launchFailures = 0
        self.intent = intent
    }

    mutating func reopen() {
        guard !canAttempt else { return }
        state = .idle
        attempts = 0
        launchFailures = 0
    }

    mutating func cancelPlayback() { intent = nil }

    mutating func retryAfterLaunchFailure(_ intent: Intent) -> Bool {
        launchFailures += 1
        guard launchFailures < Self.attemptLimit else {
            exhaust()
            return false
        }
        self.intent = intent
        return true
    }

    mutating func cancelAttempt() {
        guard isDiscovering else { return }
        attempts = max(0, attempts - 1)
        state = .idle
    }

    mutating func takeLaunch(
        manual: YandexTrackReference?, automatic: YandexTrackReference?, opening: Bool
    ) -> YandexTrackReference? {
        guard intent != nil, !opening, let next = manual ?? automatic else { return nil }
        cancelPlayback()
        return next
    }

    mutating func succeed() {
        state = .ready
        attempts = 0
    }

    /// An honest stop: no more automatic searches are attempted until the
    /// person explicitly starts the flow again.
    mutating func exhaust() {
        state = .exhausted
        cancelPlayback()
    }

    mutating func fail() {
        state = attempts >= Self.attemptLimit ? .exhausted : .idle
    }

    mutating func reset() {
        self = SmartFlow()
    }

    /// True when the automatic reserve should be topped up.
    static func needsRefill(reserveCount: Int) -> Bool {
        reserveCount <= reserveLow
    }
}

struct KnownMusicCatalog {
    private var tracks: [YandexTrackReference: SongKey] = [:]

    mutating func remember(_ track: YandexTrackReference, song: SongKey) {
        tracks[track] = song
    }

    func exactMatch(title: String, artist: String?) -> YandexTrackReference? {
        let title = normalize(title)
        let artist = artist.map(normalize) ?? ""
        guard !title.isEmpty else { return nil }
        let matches = tracks.filter { _, song in
            normalize(song.title) == title && (artist.isEmpty || normalize(song.artist) == artist)
        }
        return matches.count == 1 ? matches.first?.key : nil
    }

    private func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

// MARK: - Yandex catalog search

/// A track parsed from the official Yandex Music search page.
struct CatalogTrack: Hashable, Identifiable {
    let albumID: UInt64
    let trackID: UInt64
    let title: String
    let artist: String
    var catalogType: String? = nil
    var artistCredits: [String]? = nil

    var creditedArtists: [String] {
        if let artistCredits, !artistCredits.isEmpty { return artistCredits }
        // Legacy rows carried comma-and-space separated credits without
        // structure. New WebKit rows preserve individual caption nodes.
        return artist.components(separatedBy: ", ")
    }

    func matchesArtist(_ value: String) -> Bool {
        MusicRecommender.matchesArtist(value, credits: artist) ||
            creditedArtists.contains { MusicRecommender.matchesArtist(value, credits: $0) }
    }

    var automaticContent: (kind: CatalogContent, source: String) {
        CatalogContent.classify(type: catalogType, title: title, artist: artist)
    }

    var id: String { "\(albumID):\(trackID)" }
    var shareLink: String { "https://music.yandex.ru/album/\(albumID)/track/\(trackID)" }
    var reference: YandexTrackReference? { YandexTrackReference(shareLink) }
}

/// Metadata cached locally so the +ONE queue can show real names.
struct QueueMetadata: Codable, Hashable {
    let title: String
    let artist: String
}

enum CatalogSearchState: Equatable {
    case idle
    case loading
    case results([CatalogTrack])
    case empty
    case needsLogin
    case failed(CatalogSearchFailure)
}


enum CatalogSearchFailure: String, Equatable {
    case network, http, javascript, parser, layout, viewport, timeout, redirected

    var message: String {
        switch self {
        case .network: "Нет связи с Яндекс Музыкой."
        case .http: "Яндекс Музыка вернула ошибку доступа или сервера."
        case .javascript: "WebKit не смог проверить страницу поиска."
        case .parser: "Поиск получил данные, которые +ONE не смог разобрать."
        case .layout: "Структура выдачи Яндекс Музыки изменилась."
        case .viewport: "Область поиска Яндекс Музыки не готова."
        case .timeout: "Яндекс Музыка не успела показать выдачу. Повтори поиск."
        case .redirected: "Яндекс Музыка открыла другую страницу вместо поиска."
        }
    }
}

struct CatalogPageSample: Decodable {
    struct Row: Decodable {
        let albumID: String
        let trackID: String
        let title: String
        let artist: String
        let catalogType: String?
        let artistCredits: [String]?

        var track: CatalogTrack? {
            guard let album = UInt64(albumID), album > 0,
                  let id = UInt64(trackID), id > 0,
                  !title.isEmpty, !artist.isEmpty else { return nil }
            return CatalogTrack(albumID: album, trackID: id, title: title, artist: artist, catalogType: catalogType,
                                artistCredits: artistCredits.map { Array($0.prefix(12)) })
        }
    }
    let width: Int
    let height: Int
    let readyState: String
    let parserAvailable: Bool
    let parserError: Bool
    let linkCount: Int
    let empty: Bool
    let needsLogin: Bool
    let httpStatus: Int?
    let tracks: [Row]

    var outcome: CatalogSearchState? {
        if needsLogin || httpStatus == 401 { return .needsLogin }
        if let httpStatus, httpStatus >= 400 { return .failed(.http) }
        if !parserAvailable || parserError { return .failed(.parser) }
        let playable = tracks.compactMap(\.track)
        if !playable.isEmpty { return .results(playable) }
        if empty && linkCount == 0 && readyState == "complete" { return .empty }
        return nil
    }
}

struct CatalogSearchReport {
    var id: UUID?
    var stage = "idle"
    var address: String?
    var sample: CatalogPageSample?
    var code: Int?
    var failure: CatalogSearchFailure?
    var elapsed: TimeInterval = 0
    var origin: SearchOrigin = .manual

    var text: String {
        let viewport = sample.map { "\($0.width) × \($0.height)" } ?? "—"
        return [
            "+ONE v11.0.1 · поиск",
            "request=\(id?.uuidString ?? "—")",
            "stage=\(stage)",
            "origin=\(origin.rawValue)",
            "url=\(address ?? "—")",
            "http=\(sample?.httpStatus.map(String.init) ?? "—")",
            "viewport=\(viewport)",
            "readyState=\(sample?.readyState ?? "—")",
            "parser=\(sample?.parserAvailable.description ?? "—")",
            "trackLinks=\(sample.map { String($0.linkCount) } ?? "—")",
            "results=\(sample.map { String($0.tracks.compactMap(\.track).count) } ?? "—")",
            "category=\(failure?.rawValue ?? (["empty", "needsLogin", "cancelled"].contains(stage) ? stage : "—"))",
            "code=\(code.map(String.init) ?? "—")",
            "elapsedMs=\(Int(elapsed * 1_000))",
        ].joined(separator: "\n")
    }
}

enum CatalogProbe {
    // Read the rendered public catalog. Keep each title and its artists inside
    // the same DOM row. The bridge never returns HTML or page text.
    static let script = #"""
    (() => {
      const clean = value => (value || '').replace(/\s+/g, ' ').trim();

      function publicCategory(row) {
        const group = row.closest?.('section[aria-labelledby], [role="region"][aria-labelledby]');
        const label = group?.getAttribute('aria-labelledby');
        if (!label || /\s/.test(label)) return null;
        const title = clean(document.getElementById(label)?.textContent).toLowerCase();
        const types = new Map([
          ['аудиокниги', 'audiobook'], ['audiobooks', 'audiobook'],
          ['подкасты', 'podcast'], ['podcasts', 'podcast'],
          ['музыка', 'music'], ['music', 'music'],
          ['лекции', 'lecture'], ['lectures', 'lecture']
        ]);
        const type = types.get(title);
        return type ? 'category:' + type : null;
      }

      function parseSearch() {
        const tracks = [];
        const seen = new Set();
        let linkCount = 0;

        for (const link of document.querySelectorAll('a[href*="/track/"]')) {
          let url;
          try { url = new URL(link.getAttribute('href'), location.href); }
          catch (_) { continue; }
          if (url.origin !== 'https://music.yandex.ru') continue;
          const match = /^\/album\/([1-9]\d*)\/track\/([1-9]\d*)\/?$/.exec(url.pathname);
          if (!match) continue;

          linkCount++;
          const [, albumID, trackID] = match;
          const key = albumID + ':' + trackID;
          if (tracks.length >= 40 || seen.has(key)) continue;

          const row = link.closest('[class*="Meta_root__"]');
          if (!row) continue;
          const title = clean(link.querySelector('[class*="Meta_title__"]')?.textContent)
            || clean(link.getAttribute('aria-label')?.replace(/^\s*(?:Трек|Track)\s+/i, ''));
          const captions = row.querySelectorAll('[class*="Meta_artistCaption__"]');
          const artists = captions.length
            ? Array.from(captions, node => clean(node.textContent))
            : Array.from(row.querySelectorAll('a[href*="/artist/"][aria-label]'), node =>
                clean(node.getAttribute('aria-label')?.replace(/^\s*(?:Артист|Artist)\s+/i, '')));
          const artist = [...new Set(artists.filter(Boolean))].join(', ');
          if (!title || !artist) continue;

          seen.add(key);
          const container = row.closest?.('[itemtype]');
          const schema = (container?.getAttribute('itemtype') || '').split(/\s+/);
          const types = {
            Audiobook: 'audiobook', PodcastEpisode: 'podcast', PodcastSeries: 'podcast',
            MusicRecording: 'music', RadioEpisode: 'other', RadioSeries: 'other'
          };
          const supported = schema.map(value => /^https?:\/\/schema\.org\/(\w+)$/.exec(value)?.[1])
            .map(value => Object.hasOwn(types, value) ? types[value] : null).filter(Boolean);
          const category = publicCategory(row);
          const catalogType = supported.find(value => value !== 'music') ||
            (category && category !== 'category:music' ? category : null) || supported[0] || category;
          const artistCredits = [...new Set(artists.filter(Boolean))];
          tracks.push({ albumID, trackID, title, artist, ...(artistCredits.length > 1 || artist.includes(',') ? { artistCredits } : {}),
                        ...(catalogType ? { catalogType } : {}) });
        }
        return { tracks, linkCount };
      }

      const responseStatus = performance.getEntriesByType('navigation')[0]?.responseStatus;
      const headings = Array.from(document.querySelectorAll('h1, h2, h3, [role="heading"], [class*="Empty"]'),
                                  node => clean(node.textContent));
      const readyState = ['loading', 'interactive', 'complete'].includes(document.readyState)
        ? document.readyState : 'unknown';
      const probe = {
        width: window.innerWidth, height: window.innerHeight, readyState,
        httpStatus: Number.isInteger(responseStatus) && responseStatus > 0 ? responseStatus : null,
        parserAvailable: typeof parseSearch === 'function',
        parserError: false, tracks: [], linkCount: 0,
        empty: headings.some(text => /^(?:ничего не нашли|ничего не нашлось|ничего не найдено|по вашему запросу ничего не найдено|no results(?: found)?|nothing found)[.!]?$/i.test(text)),
        needsLogin: /^(?:passport\.yandex\.(?:ru|com)|id\.yandex\.ru)$/.test(location.hostname)
          || headings.some(text => /^(?:войдите, чтобы (?:искать|пользоваться поиском)|sign in to search)[.!]?$/i.test(text))
      };
      try {
        Object.assign(probe, parseSearch());
        if (!probe.linkCount && !probe.empty && !probe.needsLogin && readyState === 'complete'
            && location.origin === 'https://music.yandex.ru' && location.pathname === '/search') {
          // Direct links can render the Top tab even with type=tracks. Activate
          // the site's own Tracks tab once to query that view when Top has no tracks.
          const tab = Array.from(document.querySelectorAll('button[role="tab"]'))
            .find(node => /^(?:треки|tracks)$/i.test(clean(node.textContent)));
          const clicked = window.__plusOneTracksTabClicked;
          if (tab && tab.getAttribute('aria-selected') === 'false' && !clicked) {
            window.__plusOneTracksTabClicked = true;
            tab.click();
          }
        }
      }
      catch (_) { probe.parserError = true; }
      return JSON.stringify(probe);
    })()
    """#
}

/// The catalog shares the player's login store, but its audio stays suspended.
@MainActor

final class CatalogSearch: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var state: CatalogSearchState = .idle
    @Published private(set) var report = CatalogSearchReport()
    @Published private(set) var automaticReport = CatalogSearchReport(origin: .automatic)
    @Published private(set) var pageOrigin: SearchOrigin?

    let web: WKWebView

    private struct Request {
        let id = UUID()
        let start = ProcessInfo.processInfo.systemUptime
        let navigation: WKNavigation
        let origin: SearchOrigin
        let onResults: (([CatalogTrack]) -> Void)?
        let onFailure: (() -> Void)?
    }

    private var request: Request?
    var busy: Bool { request?.origin == .manual }
    var isBusy: Bool { request != nil }
    private let timeout: TimeInterval
    private let probeScript: String

    init(timeout: TimeInterval = 18, probeScript: String = CatalogProbe.script) {
        self.timeout = timeout
        self.probeScript = probeScript
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        config.mediaTypesRequiringUserActionForPlayback = .all
        web = WKWebView(frame: .zero, configuration: config)
        super.init()
        web.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        web.navigationDelegate = self
    }

    @discardableResult
    func run(
        _ query: String,
        origin: SearchOrigin = .manual,
        onResults: (([CatalogTrack]) -> Void)? = nil,
        onFailure: (() -> Void)? = nil,
        load: ((WKWebView, URL) -> WKNavigation?)? = nil
    ) -> UUID? {
        if origin == .automatic && isBusy { return nil }
        if let previous = request { cancel(previous) }
        guard let url = YandexTrackReference.searchURL(query) else {
            if origin == .manual { reset() } else { onFailure?() }
            return nil
        }
        var progress = CatalogSearchReport(stage: "loading", address: Self.safeAddress(url), origin: origin)
        if origin == .manual { state = .loading }
        pageOrigin = origin
        let navigation = if let load { load(web, url) } else { web.load(URLRequest(url: url)) }
        guard let navigation else {
            progress.stage = "failed"
            progress.failure = .network
            publish(progress)
            if origin == .manual { state = .failed(.network) } else { onFailure?() }
            return nil
        }
        let active = Request(navigation: navigation, origin: origin, onResults: onResults, onFailure: onFailure)
        request = active
        progress.id = active.id
        publish(progress)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.expire(active.id)
        }
        return active.id
    }

    func cancelAutomatic(ownedBy id: UUID) {
        guard request?.id == id else { return }
        cancelAutomatic()
    }

    func reset() {
        if let active = request, active.origin == .manual {
            cancel(active)
        } else {
            report = CatalogSearchReport()
        }
        if pageOrigin == .manual {
            pageOrigin = nil
            web.loadHTMLString("", baseURL: nil)
        }
        state = .idle
    }

    func cancelAutomatic() {
        guard let active = request, active.origin == .automatic else { return }
        cancel(active)
    }

    private func cancel(_ active: Request) {
        finish(.idle, active: active, stage: "cancelled")
        web.stopLoading()
    }

    private func progress(for active: Request) -> CatalogSearchReport {
        active.origin == .manual ? report : automaticReport
    }

    private func publish(_ progress: CatalogSearchReport) {
        if progress.origin == .manual { report = progress } else { automaticReport = progress }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        startProbing(navigation)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigation: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = navigation.targetFrame?.isMainFrame == false ||
            OneMusicLoginTest.permitsMusicNavigation(navigation.request.url)
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        startProbing(navigation)
    }

    private func startProbing(_ navigation: WKNavigation?) {
        guard let active = request, navigation === active.navigation,
              progress(for: active).stage == "loading" else { return }
        var current = progress(for: active)
        current.stage = "probing"
        publish(current)
        extract(active.id)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(navigation, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(navigation, error: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let active = request else { return }
        finish(.failed(.javascript), active: active, code: WKError.Code.webContentProcessTerminated.rawValue)
    }

    private func navigationFailed(_ navigation: WKNavigation?, error: Error) {
        guard let active = request, navigation === active.navigation else { return }
        let code = (error as NSError).code
        finish(.failed(code == NSURLErrorTimedOut ? .timeout : .network), active: active, code: code)
    }

    private func extract(_ id: UUID) {
        guard let active = request, active.id == id else { return }
        var current = progress(for: active)
        current.address = Self.safeAddress(web.url)
        publish(current)
        if let address = current.address, address.hasPrefix("https://passport.yandex.") || address == "https://id.yandex.ru/" {
            finish(.needsLogin, active: active)
            return
        }
        guard current.address == "https://music.yandex.ru/search" else {
            finish(.failed(.redirected), active: active)
            return
        }
        web.evaluateJavaScript(probeScript, in: nil, in: .defaultClient) { [weak self] result in
            guard let self, let active = self.request, active.id == id else { return }
            switch result {
            case let .failure(error):
                self.finish(.failed(.javascript), active: active, code: (error as NSError).code)
            case let .success(value):
                guard let json = value as? String,
                      let sample = try? JSONDecoder().decode(CatalogPageSample.self, from: Data(json.utf8)) else {
                    self.finish(.failed(.parser), active: active, code: 1)
                    return
                }
                var progress = self.progress(for: active)
                progress.sample = sample
                progress.elapsed = ProcessInfo.processInfo.systemUptime - active.start
                progress.address = Self.safeAddress(self.web.url)
                self.publish(progress)
                if sample.outcome == .needsLogin {
                    self.finish(.needsLogin, active: active, code: sample.httpStatus == 401 ? 401 : nil)
                } else if progress.address != "https://music.yandex.ru/search" {
                    self.finish(.failed(.redirected), active: active)
                } else if let outcome = sample.outcome {
                    self.finish(outcome, active: active, code: sample.httpStatus.flatMap { $0 >= 400 ? $0 : nil })
                } else {
                    progress.stage = "waitingForResults"
                    self.publish(progress)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.extract(id) }
                }
            }
        }
    }

    private func expire(_ id: UUID) {
        guard let active = request, active.id == id else { return }
        let sample = progress(for: active).sample
        let failure: CatalogSearchFailure
        if active.origin == .automatic, let sample, sample.width < 100 || sample.height < 80 {
            failure = .viewport
        } else {
            failure = (sample?.linkCount ?? 0) > 0 ? .layout : .timeout
        }
        web.stopLoading()
        finish(.failed(failure), active: active, code: failure == .timeout ? NSURLErrorTimedOut : nil)
    }

    private func finish(_ outcome: CatalogSearchState, active: Request, stage: String? = nil, code: Int? = nil) {
        guard request?.id == active.id else { return }
        request = nil
        var progress = progress(for: active)
        progress.elapsed = ProcessInfo.processInfo.systemUptime - active.start
        progress.code = code
        switch outcome {
        case .idle: progress.stage = stage ?? "idle"
        case .loading: progress.stage = "loading"
        case .results: progress.stage = "results"
        case .empty: progress.stage = "empty"
        case .needsLogin: progress.stage = "needsLogin"
        case let .failed(failure):
            progress.stage = "failed"
            progress.failure = failure
        }
        publish(progress)
        if active.origin == .manual {
            state = outcome
        } else if case let .results(tracks) = outcome {
            active.onResults?(tracks)
        } else if outcome != .idle {
            active.onFailure?()
        }
    }

    // The only logged URL paths are the public catalog route and the service origin.
    static func safeAddress(_ url: URL?) -> String? {
        guard let url, url.scheme == "https", let host = url.host?.lowercased() else { return nil }
        switch host {
        case "music.yandex.ru":
            return url.path == "/search" ? "https://music.yandex.ru/search" : "https://music.yandex.ru/"
        case "passport.yandex.ru", "passport.yandex.com", "id.yandex.ru":
            return "https://\(host)/"
        default:
            return nil
        }
    }
}

struct SeekCommand: Encodable {
    let id: String
    let track: String
    let artist: String
    let time: Double
}

struct SeekReply: Decodable {
    let seekIssued: Bool?
    let seekTarget: Double?
    let beforeSerial: Int?
}

struct SeekOutcome: Decodable {
    let id: String
    let status: String
    let error: String?
}

private struct WidgetStartReply: Decodable {
    let startStatus: String
    let route: String?
    let trackPlayCandidates: Int?
    let albumPlayCandidates: Int?
}

// MARK: - Music metadata

/// A navigation owns one start. A moving clock is not evidence of physical sound.
struct PlayerAttempt: Equatable {
    enum Result: String, Codable { case moving, denied, handlerError, navigationError, timeout, cancelled }
    enum Kind: String, Codable { case manual, automatic, previous, resume }
    let id: Int
    let track: YandexTrackReference
    let kind: Kind
    let deadline: Double
    private(set) var result: Result?
    private(set) var completed = false

    mutating func resolve(_ outcome: Result, id: Int, now: Double) -> Bool {
        guard self.id == id, result == nil else { return false }
        result = now >= deadline && outcome != .cancelled ? .timeout : outcome
        return true
    }

    mutating func consumeEnd(id: Int) -> Bool {
        guard self.id == id, result == .moving, !completed else { return false }
        completed = true
        return true
    }

    func voiceOutcome(_ sample: MusicSnapshot?, systemVolume: Float, playing: Bool) -> VoiceCommandOutcome {
        guard let result else { return .pending }
        guard result == .moving, !completed else { return .failed }
        guard let sample, playing else { return .pending }
        return sample.mediaMuted == true || sample.mediaVolume == 0 || systemVolume == 0 ? .failed : .confirmed
    }
}

struct MusicSnapshot: Decodable {

    struct Position: Decodable {
        let duration: Double
        let position: Double
        let playbackRate: Double
        let reportedAt: Double
        let serial: Int
    }

    let track: String?
    let artist: String?
    let album: String?
    let state: String?
    let actions: [String]

    let lastReportedPosition: Position?
    let positionTrack: String?
    let positionArtist: String?

    let visualProgressPercent: Double?
    let albumPlayCandidates: Int?
    let lastSeekOutcome: SeekOutcome?
    var naturalEnd: MusicEndSignal? = nil
    var endedEvents: Int? = nil
    var endStatus: String? = nil
    var trackPlayCandidates: Int? = nil
    var actionHook: Bool? = nil
    var playHook: Bool? = nil
    var mediaPlayOutcome: String? = nil
    var mediaMuted: Bool? = nil
    var mediaVolume: Double? = nil
    var dispatchFailure: String? = nil
    var mediaSeconds: Double? = nil
    var mediaDuration: Double? = nil
    var mediaPaused: Bool? = nil
    var documentID: String? = nil
    var mediaCount: Int? = nil
    var activeBase: Double? = nil
    var mediaIdentity: Int? = nil
    var mediaReadyState: Int? = nil
    var mediaSeeking: Bool? = nil
    var mediaEnded: Bool? = nil
    var ducking: MediaDuckingReport? = nil
    /// "iframe" for the embedded widget, "page" for the full web player. The
    /// full page is the only shape in which a real Yandex-owned wave can run.
    var pageMode: String? = nil

    var observedPosition: Double? {
        if mediaIdentity != nil, let mediaSeconds, mediaSeconds.isFinite { return mediaSeconds }
        return matchingPosition?.position
    }

    var matchingPosition: Position? {

        guard let track,
              track == positionTrack,
              artist == positionArtist,
              let p = lastReportedPosition,
              p.duration.isFinite,
              p.duration > 0,
              p.position.isFinite,
              p.playbackRate.isFinite,
              p.playbackRate > 0 else {
            return nil
        }

        return p
    }

    var songKey: SongKey? {

        guard let track,
              !track.isEmpty,
              let artist,
              !artist.isEmpty else {
            return nil
        }

        // The embedded widget always publishes a Media Session position, so its
        // duration is authoritative. The full web player page may confirm real
        // metadata without calling setPositionState; there the live media
        // element duration is the honest fallback, and it is only accepted when
        // it is a plausible song length.
        let duration = matchingPosition.map(\.duration) ?? mediaDuration
        guard let duration, duration.isFinite, duration > 0, duration < 864000 else {
            return nil
        }

        return SongKey(
            title: track,
            artist: artist,
            durationSeconds: Int(duration.rounded())
        )
    }
}

struct MediaDuckingReport: Decodable {
    let status: String
    var lease: Int?
    var factor: Double?
    var base: Double?
    var requested: Double?
    var readback: Double?
    var media: Int?
    var paused: Bool?
    var transfer: Bool?
    var fade: String?
    var restore: String?
    var previousRestore: String?
    var sourceChanged: Bool?

    var description: String {
        func number(_ value: Double?) -> String { value.map { String(format: "%.3f", $0) } ?? "—" }
        return "duckingSupported=\(status == "ducked" || status == "fading-down") status=\(status) lease=\(lease ?? 0) duckingFactor=\(number(factor)) media=\(media ?? 0) base=\(number(base)) requested=\(number(requested)) readback=\(number(readback)) paused=\(paused?.description ?? "—") fade=\(fade ?? "—") transfer=\(transfer == true) restore=\(restore ?? previousRestore ?? "—") sourceChanged=\(sourceChanged == true) audible=physical-check"
    }
}

struct VoiceMediaCheckpoint: Decodable {
    let document: String
    let media: Int?
    let seconds: Double?
    let paused: Bool?
    let ended: Bool?
    let seeking: Bool?
    let pausedAt: Int64?
    let at: Int64
    let requested: Bool?

    var text: String {
        "atMs=\(at) media=\(media ?? 0) mediaSeconds=\(seconds ?? -1) mediaPaused=\(paused?.description ?? "unknown") pauseAtMs=\(pausedAt ?? 0) ended=\(ended ?? false) seeking=\(seeking ?? false)"
    }
}

struct MusicEndSignal: Decodable {
    let serial: Int
    let title: String
    let artist: String
    let reportedAt: Double
    let duration: Double
    let position: Double
}

struct MusicEndGate {
    enum Decision: String {
        case absent, duplicate, notPlaying, seeking, stale, wrongTrack, invalidPosition, accepted
    }

    private var consumed = 0

    mutating func decision(_ sample: MusicSnapshot, playedSong: SongKey?, seeking: Bool, nowMS: Double) -> Decision {
        guard let end = sample.naturalEnd else { return .absent }
        guard end.serial > consumed else { return .duplicate }
        consumed = end.serial
        guard let song = playedSong else { return .notPlaying }
        guard !seeking else { return .seeking }
        guard (0...3500).contains(nowMS - end.reportedAt) else { return .stale }
        guard song.title == end.title, song.artist == end.artist,
              sample.track == nil || sample.track == end.title,
              sample.artist == nil || sample.artist == end.artist else { return .wrongTrack }
        guard end.duration.isFinite, end.duration > 0, end.position.isFinite,
              abs(Double(song.durationSeconds) - end.duration) <= 2.5,
              abs(end.duration - end.position) <= 1 else { return .invalidPosition }
        return .accepted
    }
}

// MARK: - Playback clock

enum PlaybackObservation: String {
    case idle, opening, playing, paused, buffering, seeking, ended, recovering, uncertain, failed

    static func reconcile(_ sample: MusicSnapshot, previous: MusicSnapshot?,
                          native: WKMediaPlaybackState, age: TimeInterval = 0) -> Self {
        guard (0...2.5).contains(age), sample.songKey != nil else { return .uncertain }
        guard let previous, previous.songKey == sample.songKey else {
            return sample.mediaIdentity != nil && sample.mediaPaused == true ? .paused : .uncertain
        }
        if let identity = sample.mediaIdentity {
            if sample.mediaEnded == true { return .ended }
            if sample.mediaSeeking == true { return .seeking }
            if sample.mediaPaused == true { return .paused }
            if (sample.mediaReadyState ?? 0) < 3 { return .buffering }
            guard sample.mediaPaused == false, previous.mediaIdentity == identity,
                  let position = sample.mediaSeconds, let earlier = previous.mediaSeconds else { return .uncertain }
            return position > earlier + 0.02 ? .playing : .buffering
        }
        if native == .paused, sample.state == "paused" { return .paused }
        if native == .playing, sample.state == "playing", let position = sample.matchingPosition,
           let earlier = previous.matchingPosition, position.serial > earlier.serial,
           position.position > earlier.position + 0.02 { return .playing }
        return .uncertain
    }
}

struct PlaybackClock {

    private var key: String?
    private var serial: Int?
    private var base: Double?
    private var anchor: Double = 0
    private var rate: Double = 1
    private var running = false

    private(set) var duration: Double?

    func current(
        at now: Double = ProcessInfo.processInfo.systemUptime
    ) -> Double? {

        guard let base, let duration else {
            return nil
        }

        // BUG-009: interpolate continuously from the last confirmed anchor
        // instead of clamping the advance to 3 seconds. The old clamp made the
        // clock stall whenever a snapshot read took longer than 3 s (a busy
        // WebContent process, a slow poll) and then lurch forward when the next
        // anchor arrived — the "hangs on a line then jumps" karaoke defect.
        // Extrapolation stays correct because it only runs while the audio is
        // confirmed playing; when the observation goes stale the player freezes
        // the clock (see `refreshSnapshot`), so a stopped track never keeps an
        // independent clock running.
        let delta = running
            ? max(0, now - anchor) * rate
            : 0

        return min(
            duration,
            max(0, base + delta)
        )
    }

    mutating func freeze(
        at now: Double = ProcessInfo.processInfo.systemUptime
    ) {

        base = current(at: now)
        anchor = now
        running = false
    }

    mutating func update(
        _ sample: MusicSnapshot,
        playing: Bool,
        at now: Double = ProcessInfo.processInfo.systemUptime,
        wallMS: Double = Date().timeIntervalSince1970 * 1000
    ) {

        guard let title = sample.track else {
            self = PlaybackClock()
            return
        }

        let newKey =
            (sample.artist ?? "") + " | " + title

        if key != newKey {
            self = PlaybackClock()
            key = newKey
        }

        let prior = current(at: now)
        let wasRunning = running

        if sample.mediaIdentity != nil, let position = sample.observedPosition,
           let reported = sample.matchingPosition {
            serial = reported.serial
            duration = reported.duration
            rate = reported.playbackRate
            base = min(reported.duration, max(0, position))
        } else if let p = sample.matchingPosition,
           p.serial != serial {

            serial = p.serial
            duration = p.duration
            rate = p.playbackRate

            let age = (wallMS - p.reportedAt) / 1000

            let extra = playing &&
                        wasRunning &&
                        age >= 0 &&
                        age <= 2
                ? age * rate
                : 0

            base = min(
                p.duration,
                max(0, p.position + extra)
            )

        } else {

            base = prior
        }

        anchor = now
        running = playing && base != nil
    }
}

// MARK: - Music engine v9.1

@MainActor
final class OneMusicLoginTest:
    NSObject,
    ObservableObject,
    WKNavigationDelegate,
    WKUIDelegate {

    let web: WKWebView

    @Published var report = "Загрузка тестового альбома…"
    @Published var host = "music.yandex.ru"
    @Published var canGoBack = false
    @Published var showOriginal = false
    @Published var snapshot: MusicSnapshot?
    private(set) var snapshotSequence = 0
    private var duckingSerial = 0
    private(set) var duckingLease: Int?
    private var duckingPercent: Int?
    private(set) var quizPercent: Int?
    private var quizLease: Int?

    func updateQuizLevel(_ percent: Int?) {
        guard quizPercent != percent else { return }
        quizPercent = percent
        volumeReason = percent == nil ? "quiz-end" : "quiz-start"
        if let percent {
            let lease = reserveDuckingLease(percent: percent)
            quizLease = lease
            Task { [weak self] in
                guard let self, self.duckingLease == lease else { return }
                _ = await self.ducking("begin", lease: lease)
            }
        } else if let lease = quizLease {
            quizLease = nil
            guard duckingLease == lease else { return }
            releaseDuckingLease(lease)
            Task { [weak self] in _ = await self?.ducking("end", lease: lease) }
        }
    }

    func reserveDuckingLease(percent: Int) -> Int {
        if let quizLease, quizPercent != nil { return quizLease }
        if quizPercent == nil { volumeReason = "speech-start" }
        duckingSerial += 1
        duckingLease = duckingSerial
        duckingPercent = percent
        return duckingSerial
    }

    func releaseDuckingLease(_ lease: Int) {
        if quizLease == lease && quizPercent != nil { return }
        if duckingLease == lease {
            if volumeReason != "quiz-end" { volumeReason = "speech-end" }
            duckingLease = nil
            duckingPercent = nil
        }
    }

    private var duckingSeed: String {
        if let duckingLease, let duckingPercent { return "[\(duckingLease),\(duckingPercent)]" }
        return "null"
    }

    func ducking(_ command: String, lease: Int) async -> MediaDuckingReport? {
        guard isMusicOrigin else { return nil }
        let token = generation
        if quizLease != nil && ["clear","end"].contains(command) { return nil }
        let argument = command == "begin" ? duckingSeed : String(lease)
        let script = "JSON.stringify(window.__plusOneMediaProbe?.run('duck-\(command)', \(argument)) ?? null)"
        let result = try? await web.evaluateJavaScript(script)
        guard token == generation, let raw = result as? String else { return nil }
        let response = try? JSONDecoder().decode(MediaDuckingReport.self, from: Data(raw.utf8))
        trace(.duck, report: response)
        return response
    }

    var preparePlaybackAudio: (() -> Void)?

    func voiceMediaCheckpoint(resumeFrom checkpoint: VoiceMediaCheckpoint? = nil) async -> VoiceMediaCheckpoint? {
        guard isMusicOrigin, ready else { return nil }
        let token = generation
        var argument = "null"
        if let checkpoint, let media = checkpoint.media {
            let values: [Any] = [media, checkpoint.document, checkpoint.pausedAt.map { $0 as Any } ?? NSNull()]
            guard let data = try? JSONSerialization.data(withJSONObject: values),
                  let json = String(data: data, encoding: .utf8) else { return nil }
            argument = json
        }
        let action = checkpoint == nil ? "voice-sample" : "voice-resume"
        let script = "JSON.stringify(window.__plusOneMediaProbe?.run('\(action)', \(argument)) ?? null)"
        let result = try? await web.evaluateJavaScript(script)
        guard token == generation, let raw = result as? String else { return nil }
        return try? JSONDecoder().decode(VoiceMediaCheckpoint.self, from: Data(raw.utf8))
    }
    private(set) var snapshotReadError = "none"
    @Published private(set) var observedPlayback: PlaybackObservation = .idle
    private var lastObservationAt: TimeInterval?
    private var observationRevision: Int?
    var hasFreshMetadata: Bool {
        guard observationRevision == revision, let lastObservationAt,
              ProcessInfo.processInfo.systemUptime - lastObservationAt <= 2.5 else { return false }
        return snapshot?.songKey != nil && ![.opening, .ended, .failed].contains(observedPlayback)
    }
    var playbackObservation: PlaybackObservation {
        if let lastObservationAt, ProcessInfo.processInfo.systemUptime - lastObservationAt > 2.5 {
            return .uncertain
        }
        return observedPlayback
    }
    @Published var ready = false
    @Published var busy = false
    @Published var webState: WKMediaPlaybackState = .none
    @Published private(set) var completedSongs = 0
    @Published private(set) var startAttempts: [String] = []
    @Published private(set) var attempt: PlayerAttempt?
    private var sequence = 0
    private var transportPaused = false
    private var expectedNavigation: WKNavigation?
    private(set) var sessionTrace: [PlayerTrace] = []
    private(set) var sessionStarts = 0
    private(set) var sessionFailures = 0
    private(set) var failureReason: String?
    private(set) var volumeReason = "initial"
    private var priorPoint: (Double, Double?)?
    private var observationPoint: (Double, Double?)?
    private var dispatchPath: PlayerTrace.Path?
    var routeType: () -> DiagnosticTimeline.Route = { .other }

    func trace(_ event: PlayerTrace.Event, report: MediaDuckingReport? = nil) {
        let sample = snapshot
        let duck = report ?? sample?.ducking
        let base = sample?.activeBase ?? duck?.base
        let fade = duck.flatMap { PlayerTrace.Fade(rawValue: $0.status) }
        let returning = fade != .down && fade != .ducked
        let row = PlayerTrace(event: event, attempt: attempt?.id ?? 0, generation: generation, revision: revision,
            kind: attempt?.kind, result: attempt?.result, path: dispatchPath,
            at: ProcessInfo.processInfo.systemUptime, previousAt: priorPoint?.0,
            previousPosition: priorPoint?.1, position: sample?.observedPosition,
            media: sample?.mediaIdentity, ready: sample?.mediaReadyState,
            paused: sample?.mediaPaused, seeking: sample?.mediaSeeking, ended: sample?.mediaEnded,
            muted: sample?.mediaMuted, volume: sample?.mediaVolume, base: base,
            target: base.map { returning ? $0 : $0 * (duck?.factor ?? 0.1) },
            readback: sample?.mediaVolume, lease: duckingLease, fade: fade,
            route: routeType(), systemVolume: AVAudioSession.sharedInstance().outputVolume,
            webState: Int(webState.rawValue), mediaCount: sample?.mediaCount,
            duckReason: quizLease != nil ? "quiz" : (duckingLease != nil ? "speech" : "none"))
        if sessionTrace.count == 64 { sessionTrace.removeFirst() }
        sessionTrace.append(row)
    }

    private func traceChange(previous: MusicSnapshot?) {
        priorPoint = observationPoint
        observationPoint = (ProcessInfo.processInfo.systemUptime, snapshot?.observedPosition)
        if previous?.mediaIdentity != snapshot?.mediaIdentity { trace(.source) }
        else if previous?.mediaMuted != snapshot?.mediaMuted || (previous?.mediaVolume == 0) != (snapshot?.mediaVolume == 0) {
            trace(.level)
        }
    }

    func routeChanged() {
        observationRevision = nil
        observedPlayback = .uncertain
        trace(.route)
    }
    var failedWidgetStart: YandexTrackReference? {
        guard let attempt, let result = attempt.result, result != .moving, result != .cancelled else { return nil }
        return attempt.track
    }

    private func finishStart(_ result: PlayerAttempt.Result) {
        guard var value = attempt, value.resolve(result, id: sequence, now: ProcessInfo.processInfo.systemUptime) else { return }
        autoStartTrack = nil
        autoStartNavigation = nil
        attempt = value
        if value.result == .moving { sessionStarts += 1 }
        else if value.result != .cancelled { sessionFailures += 1; failureReason = value.result?.rawValue }
        trace(.outcome)
        if value.result != .moving {
            revision += 1
            busy = false
            reading = false
            startDispatched = false
            if value.result == .timeout {
                web.stopLoading()
                web.pauseAllMediaPlayback(completionHandler: nil)
            }
        }
    }

    private func beginAttempt(_ track: YandexTrackReference, kind: PlayerAttempt.Kind, deadline: Double) {
        finishStart(.cancelled)
        sequence += 1
        dispatchPath = nil
        transportPaused = false
        attempt = PlayerAttempt(id: sequence, track: track, kind: kind, deadline: deadline)
        let id = sequence
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime)) { [weak self] in
            guard let self, self.sequence == id else { return }
            self.finishStart(.timeout)
        }
    }
    @Published private(set) var requestedTrack: YandexTrackReference?
    @Published private(set) var endReport = "ended=not-seen"
    private var endGate = MusicEndGate()
    private(set) var playedSong: SongKey?
    private var observedEndCount = 0
    private var autoStartTrack: YandexTrackReference?
    private var autoStartNavigation: WKNavigation?
    private var startDispatched = false

    @Published private(set) var clock = PlaybackClock()
    @Published private(set) var favorites = Set<SongKey>()
    @Published private(set) var pendingPosition: Double?

    private let favoritesKey = "plusone.favorites.v1"

    private var reading = false
    private(set) var generation = 0
    private(set) var revision = 0
    private var started = false
    private var hasPlayed = false

    private struct PendingSeek {
        let id: String
        let song: SongKey
        let target: Double
        let serial: Int
        let sentAt: Double
    }

    private var pendingSeek: PendingSeek?

    #if DEBUG && targetEnvironment(simulator)
    private static let mockTracks = ["Тестовый трек A", "Тестовый трек B", "Тестовый трек C"]
    static let usesMockPlayback = ProcessInfo.processInfo.arguments.contains("--mock-playback")
    private var mockTrackIndex = 0
    private var mockSerial = 0

    private func publishMockSample(position: Double, playing: Bool) {
        mockSerial += 1
        let title = Self.mockTracks[mockTrackIndex]
        let artist = "Тестовый исполнитель"
        let sample = MusicSnapshot(
            track: title, artist: artist, album: "Тестовый альбом",
            state: playing ? "playing" : "paused",
            actions: ["play", "pause", "seekto", "nexttrack", "previoustrack"],
            lastReportedPosition: .init(duration: 30, position: min(30, max(0, position)),
                                        playbackRate: 1, reportedAt: Date().timeIntervalSince1970 * 1000,
                                        serial: mockSerial),
            positionTrack: title, positionArtist: artist,
            visualProgressPercent: nil, albumPlayCandidates: nil, lastSeekOutcome: nil
        )
        // UI tests control the fixture position explicitly. PlaybackClock interpolation is unit-tested.
        clock.update(sample, playing: false)
        snapshot = sample
        observedPlayback = playing ? .playing : .paused
        // Fixture parity with the real snapshot path in `refreshSnapshot`: a real
        // playing sample records the confirmed track, which the Play button uses
        // to resume after a pause. Without this the mock never set `playedSong`,
        // so a resume decision could not be exercised against the honest
        // transport label.
        if playing {
            hasPlayed = true
            if let song = sample.songKey { playedSong = song }
        }
    }

    static func makeMockKaraoke() -> KaraokeStore {
        var pendingError = true
        return KaraokeStore(debounceNanoseconds: 0) { song, _ in
            switch song.title {
            case Self.mockTracks[0]:
                return KaraokeDocument(recordID: 1, mode: .lines, lines: LyricsParser.parseLRC(
                    "[00:00] Строка A1\n[00:15] Строка A2\n[00:25] Строка A3"
                ), plain: "", matchedDuration: 30)
            case Self.mockTracks[1]:
                if pendingError {
                    pendingError = false
                    throw LyricsRequestError.http(500)
                }
                return KaraokeDocument(recordID: 2, mode: .lines, lines: LyricsParser.parseLRC(
                    "[00:00] Строка B1\n[00:15] Строка B2"
                ), plain: "", matchedDuration: 30)
            default:
                return .unavailable
            }
        }
    }
    #endif

    var isWidget: Bool {

        #if DEBUG && targetEnvironment(simulator)
        if Self.usesMockPlayback { return true }
        #endif

        guard let url = web.url else {
            return false
        }

        return url.scheme == "https" &&
            url.host == "music.yandex.ru" &&
            (
                url.path == "/iframe" ||
                url.path.hasPrefix("/iframe/")
            )
    }

    /// Any document served by the official Yandex Music host. Observation (the
    /// read-only probe polling) is safe on all of them.
    var isMusicOrigin: Bool {
        guard let url = web.url else { return false }
        return url.scheme == "https" && url.host == "music.yandex.ru"
    }

    /// The full web player page (`music.yandex.ru/…`, never `/iframe/…`). This
    /// is the only shape in which Yandex Music itself can own the next track.
    var isFullPage: Bool { isMusicOrigin && !isWidget }

    /// The player can be controlled when it is the embedded widget, or the full
    /// web player page that has already confirmed real metadata.
    var isWebPlayer: Bool {
        isWidget || (isFullPage && snapshot?.songKey != nil)
    }

    /// A transport affordance (Play/Pause/Next) is meaningful when the embedded
    /// widget or the full web player page is open, even before metadata arrives.
    var isPlaybackReady: Bool { isWidget || isFullPage }

    var isPlaying: Bool {

        playbackObservation == .playing
    }

    var canSeek: Bool {

        isWebPlayer &&
        ready &&
        !busy &&
        snapshot?.songKey != nil &&
        snapshot?.actions.contains("seekto") == true
    }

    var liked: Bool {

        guard let song = snapshot?.songKey else {
            return false
        }

        return favorites.contains(song)
    }

    func toggleLike() {

        guard let song = snapshot?.songKey else {
            return
        }

        var next = favorites

        if next.contains(song) {
            next.remove(song)
        } else {
            next.insert(song)
        }

        do {

            let data = try JSONEncoder().encode(next)

            UserDefaults.standard.set(
                data,
                forKey: favoritesKey
            )

            favorites = next

            report = """
            Избранное +ONE: \(next.count).
            Лайки Яндекс Музыки не изменялись.
            """

        } catch {

            report = "Ошибка сохранения избранного."
        }
    }

    // MARK: - Media Session bridge

    private static let mediaProbe = #"""
    (() => {

      // The bridge installs on the official Yandex Music player in its two
      // documented shapes only: the embedded widget page ("iframe") and the
      // full web player page ("page"). The full page is what makes a real
      // Yandex-owned wave possible — +ONE observes it and never injects its own
      // next track there. A login or checkout page is never touched: the bridge
      // never reads or writes a form field.
      if (location.origin !== 'https://music.yandex.ru') return;

      const embedded = /^\/iframe(?:\/|$)/.test(location.pathname);
      const pageMode = embedded ? 'iframe' : 'page';

      if (window.__plusOneMediaProbe) return;

      const ms = navigator.mediaSession;
      const handlers = new Map();

      const allowed = new Set([
        'play',
        'pause',
        'nexttrack',
        'previoustrack',
        'seekto',
        'seekforward',
        'seekbackward'
      ]);

      let position = null;
      let positionTrack = null;
      let positionArtist = null;
      let serial = 0;
      let actionHook = false;
      let positionHook = false;
      let lastSeekOutcome = null;
      let naturalEnd = null;
      let endSerial = 0;
      let lastRequestedSeek = 0;
      let activeMedia = null;
      let activeMetadata = null;
      let activeMediaIDs = new WeakMap();
      let activeMediaSerial = 0;
      const levels = new WeakMap();
      const candidates = new Set();
      const positions = new WeakMap();
      function remember(media) {
        if (!activeMediaIDs.has(media)) activeMediaIDs.set(media, ++activeMediaSerial);
        candidates.add(media);
        if (candidates.size > 8) candidates.delete(candidates.values().next().value);
      }
      function selectMedia(media, meta) {
        if (activeMedia !== media && duckEntry) {
          clearTimeout(duckTimer);
          duckTimer = null;
          restoreDuckEntry();
        }
        activeMedia = media;
        activeMetadata = meta?.title && meta?.artist ? {title:meta.title, artist:meta.artist} : null;
        if (media.volume > 0 && !duckEntry) levels.set(media,media.volume);
        attachDucking(media, duckEnabled && duckReport.status !== 'idle');
      }
      function reconcile(meta) {
        const moving = [];
        for (const item of candidates) {
          const old = positions.get(item);
          positions.set(item,item.currentTime);
          if (item.paused || item.ended || item.seeking || item.muted || item.readyState < 2) continue;
          const start = mediaStarted.get(item);
          if (start?.title === meta?.title && start?.artist === meta?.artist &&
              item.currentTime > old && item.volume > 0) moving.push(item);
        }
        if (moving.length === 1 && moving[0] !== activeMedia &&
            (activeMedia?.paused || activeMedia?.ended || activeMedia?.muted || activeMedia?.volume === 0))
          selectMedia(moving[0],meta);
      }
      let endStatus = 'not-seen';
      let endedEvents = 0;
      let startRoute = null, startID = 0, dispatchFailure = null;
      let playHook = false;
      let mediaPlayOutcome = 'not-called';
      let playCall = 0;
      const lastMediaSeek = new WeakMap();
      const mediaStarted = new WeakMap();
      const observedMedia = new WeakSet();
      const observedEndEvents = new WeakSet();

      // A lease covers the entire voice interaction. Only this element's gain
      // is changed. The bridge never pauses, plays, seeks, or changes its source.
      let duckingFactor = null;
      let duckLease = 0;
      let duckEnabled = false;
      let duckTimer = null;
      let duckEntry = null;
      let duckReport = { status: 'idle' };
      const lastMediaPause = new WeakMap();
      const voiceDocument = Date.now().toString(36) + Math.random().toString(36).slice(2);

      function paused(event) {
        if (event.isTrusted && event.target instanceof HTMLMediaElement)
          lastMediaPause.set(event.target, Date.now());
      }

      function volumeMatches(value, expected) {
        return Number.isFinite(value) && Math.abs(value - expected) < 0.00001;
      }

      function writeDuckVolume(entry, value) {
        duckReport.requested = value;
        try {
          entry.media.volume = value;
          duckReport.readback = Number.isFinite(entry.media.volume) ? entry.media.volume : null;
          if (duckReport.readback !== null) entry.last = duckReport.readback;
          return volumeMatches(duckReport.readback, value);
        } catch (_) { return false; }
      }

      function restoreDuckEntry() {
        const entry = duckEntry;
        duckEntry = null;
        if (!entry) return 'no-element';
        if (!volumeMatches(entry.media.volume, entry.last)) return 'source-changed';
        return writeDuckVolume(entry, entry.base) ? 'restored' : 'restore-rejected';
      }

      function attachDucking(media, transfer) {
        if (!duckEnabled || duckEntry?.media === media) return;
        const previousRestore = restoreDuckEntry();
        const base = media.volume === 0 ? levels.get(media) : media.volume;
        duckReport = { status: 'unsupported', factor: duckingFactor, base: Number.isFinite(base) ? base : null,
                       media: activeMediaIDs.get(media), transfer, previousRestore,
                       fade: transfer ? 'applied-on-switch' : 'down-started' };
        if (!Number.isFinite(base) || base <= 0 || base > 1 || media.muted) return;
        const now = Date.now();
        const entry = { media, base, last: base, from: base, target: base * duckingFactor,
                        start: now, duration: 300 };
        duckEntry = entry;
        // An immediate, small write distinguishes a no-op setter from a
        // supported one without imposing an abrupt initial 60% reduction.
        if (!writeDuckVolume(entry, transfer ? entry.target : base * 0.94)) {
          restoreDuckEntry();
          return;
        }
        entry.from = entry.last;
        duckReport.status = transfer ? 'ducked' : 'fading-down';
        tickDucking();
      }

      function tickDucking() {
        if (duckTimer !== null) clearTimeout(duckTimer);
        duckTimer = null;
        const entry = duckEntry;
        if (!entry || entry.media !== activeMedia) return;
        const current = entry.media.volume;
        if (!volumeMatches(current, entry.last)) {
          if (!duckEnabled && current !== 0) {
            duckReport.status = 'source-changed';
            duckEntry = null;
            return;
          }
          if (!Number.isFinite(current) || current < 0 || current > 1) {
            duckReport.status = 'unsupported';
            duckEntry = null;
            return;
          }
          if (current === 0) {
            if (entry.media !== activeMedia || entry.media.muted || entry.media.paused || entry.media.ended) {
              duckEntry = null;
              duckReport.status = 'source-changed';
              return;
            }
            entry.last = 0;
          } else {
            levels.set(entry.media,current);
            entry.base = current;
            entry.from = current;
            entry.last = current;
            entry.target = current * duckingFactor;
            entry.start = Date.now();
            duckReport.base = current;
            duckReport.sourceChanged = true;
          }
        }
        const progress = Math.min(1, (Date.now() - entry.start) / entry.duration);
        const value = entry.from + (entry.target - entry.from) * progress;
        if (!volumeMatches(value, entry.last) && !writeDuckVolume(entry, value)) {
          duckReport.restore = restoreDuckEntry();
          duckReport.status = 'unsupported';
          return;
        }
        if (progress === 1) {
          duckReport.status = duckEnabled ? 'ducked' : 'restored';
          duckReport.fade = duckEnabled ? 'down-finished' : 'up-finished';
          if (!duckEnabled) {
            duckEntry = null;
            return;
          }
        }
        duckTimer = setTimeout(() => { if (duckEntry === entry) tickDucking(); }, progress === 1 ? 100 : 25);
      }

      function musicDucking(action, argument) {
        if (action === 'begin' && (!Array.isArray(argument) || argument.length !== 2 ||
            !Number.isInteger(argument[1]) || argument[1] < 5 || argument[1] > 40 ||
            argument[1] % 5 !== 0)) return { status: 'invalid-factor' };
        const lease = action === 'begin' ? argument[0] : argument;
        if (!Number.isSafeInteger(lease) || lease < duckLease ||
            (action !== 'begin' && lease !== duckLease)) return { status: 'stale' };
        if (action === 'begin' && lease > duckLease) {
          duckLease = lease;
          duckingFactor = argument[1] / 100;
          duckReport.factor = duckingFactor;
          duckEnabled = true;
          if (duckEntry && duckEntry.media !== activeMedia) restoreDuckEntry();
          // A new interaction can begin before a previous fade-up completes.
          // Keep the source baseline rather than multiplying the faded value.
          if (duckEntry) {
            const entry = duckEntry;
            if (!volumeMatches(entry.media.volume, entry.last)) {
              if (entry.media.volume > 0) entry.base = entry.media.volume;
              duckReport.base = entry.base;
            }
            entry.from = entry.last = entry.media.volume;
            entry.target = entry.base * duckingFactor;
            entry.duration = 300;
            entry.start = Date.now();
            duckReport.status = 'fading-down';
            tickDucking();
          } else {
            duckReport = { status: 'no-element' };
            const meta = ms?.metadata;
            if (activeMedia && !activeMedia.ended && activeMetadata?.title === meta?.title &&
                activeMetadata?.artist === meta?.artist) attachDucking(activeMedia, false);
          }
        } else if (action === 'end' && duckEnabled) {
          duckEnabled = false;
          if (duckEntry) {
            const entry = duckEntry;
            entry.from = entry.last;
            entry.target = entry.base;
            entry.start = Date.now();
            entry.duration = 500;
            duckReport.status = 'fading-up';
            duckReport.fade = 'up-started';
            tickDucking();
          } else duckReport.status = 'no-element';
        } else if (action === 'clear') {
          duckEnabled = false;
          if (duckTimer !== null) clearTimeout(duckTimer);
          duckTimer = null;
          duckReport.restore = restoreDuckEntry();
          duckReport.status = duckReport.restore;
        }
        return { ...duckReport, lease, paused: activeMedia?.paused ?? null,
                 media: activeMediaIDs.get(activeMedia),
                 readback: activeMedia?.volume ?? null,
                 base: duckEntry?.base ?? (activeMedia?.volume > 0 ? activeMedia.volume : levels.get(activeMedia)) ?? null };
      }

      function playing(event) {
        const media = event.target;
        if (!event.isTrusted || !(media instanceof HTMLMediaElement)) return;
        const meta = ms?.metadata;
        if (media !== activeMedia || !mediaStarted.has(media)) {
          mediaStarted.set(media, { time: Date.now(), title: meta?.title, artist: meta?.artist });
        }
        remember(media);
        positions.set(media,media.currentTime);
        if (media.volume === 0 && activeMedia && !activeMedia.paused && !activeMedia.ended &&
            activeMedia.volume > 0 && activeMetadata?.title === meta?.title && activeMetadata?.artist === meta?.artist) return;
        selectMedia(media,meta);
      }
      function seeking(event) {
        if (event.isTrusted && event.target instanceof HTMLMediaElement) {
          lastMediaSeek.set(event.target, Date.now());
        }
      }
      function ended(event) {
        const media = event.target;
        if (!event.isTrusted || !(media instanceof HTMLMediaElement) || observedEndEvents.has(event)) return;
        observedEndEvents.add(event);
        endedEvents++;
        if (media !== activeMedia) { endStatus = 'different-media'; return; }
        const started = mediaStarted.get(media);
        mediaStarted.delete(media);
        const now = Date.now();
        const meta = ms?.metadata;
        if (!started) { endStatus = 'no-matching-start'; return; }
        if (!media.ended || !Number.isFinite(media.duration) || media.duration <= 0 ||
            !Number.isFinite(media.currentTime) || Math.abs(media.duration - media.currentTime) > 1) {
          endStatus = 'position-not-at-end';
          return;
        }
        if (!started.title || !started.artist || started.title !== meta?.title ||
            started.artist !== meta?.artist || positionTrack !== started.title ||
            positionArtist !== started.artist || !position || Math.abs(position.duration - media.duration) > 2) {
          endStatus = 'metadata-mismatch';
          return;
        }
        if (now - Math.max(started.time, lastRequestedSeek, lastMediaSeek.get(media) || 0) < 5000) {
          endStatus = 'recent-start-or-seek';
          return;
        }
        endStatus = 'accepted';
        naturalEnd = { serial: ++endSerial, title: started.title, artist: started.artist,
                       reportedAt: now, duration: media.duration, position: media.currentTime };
      }

      document.addEventListener('playing', playing, true);
      document.addEventListener('pause', paused, true);
      document.addEventListener('seeking', seeking, true);
      document.addEventListener('ended', ended, true);
      // The provider can use an unattached Audio element. Its native events
      // never bubble through document, so observe that same element on play().
      try {
        const prototype = HTMLMediaElement.prototype;
        const play = prototype.play;
        prototype.play = function(...args) {
          if (this instanceof HTMLMediaElement && !observedMedia.has(this)) {
            observedMedia.add(this);
            this.addEventListener('playing', playing);
            this.addEventListener('pause', paused);
            this.addEventListener('seeking', seeking);
            this.addEventListener('ended', ended);
            this.addEventListener('emptied', event => {
              if (event.isTrusted) mediaStarted.delete(this);
            });
          }
          const owner = startID;
          const id = ++playCall;
          mediaPlayOutcome = 'called';
          const result = play.apply(this, args);
          if (result && typeof result.then === 'function') {
            result.then(() => {
              if (id === playCall) mediaPlayOutcome = 'resolved';
            }, error => {
              if (id === playCall && owner === startID) {
                const kind = error?.name;
                mediaPlayOutcome = ['NotAllowedError', 'NotSupportedError', 'AbortError'].includes(kind)
                  ? kind : 'rejected';
              }
            });
          }
          return result;
        };
        playHook = prototype.play !== play;
      } catch (_) {}

      if (ms && typeof ms.setActionHandler === 'function') {

        try {

          const original = ms.setActionHandler;

          const wrapped = function(action, callback) {

            const result = original.apply(this, arguments);

            if (this === ms && allowed.has(action)) {

              if (typeof callback === 'function') {
                handlers.set(action, callback);
              } else {
                handlers.delete(action);
              }
            }

            return result;
          };

          Object.defineProperty(ms, 'setActionHandler', {
            value: wrapped,
            writable: true,
            configurable: true
          });

          actionHook = ms.setActionHandler === wrapped;

        } catch (_) {}
      }

      if (ms && typeof ms.setPositionState === 'function') {

        try {

          const original = ms.setPositionState;

          const wrapped = function(state) {

            const result = original.apply(this, arguments);

            if (this === ms) {

              position = state &&
                Number.isFinite(state.duration) ? {

                  duration: state.duration,

                  position: Number.isFinite(state.position)
                    ? state.position : 0,

                  playbackRate:
                    Number.isFinite(state.playbackRate)
                      ? state.playbackRate : 1,

                  reportedAt: Date.now(),
                  serial: ++serial

                } : null;

              positionTrack = ms.metadata?.title || null;
              positionArtist = ms.metadata?.artist || null;
              const started = activeMedia && mediaStarted.get(activeMedia);
              if (started && (!started.title || !started.artist) &&
                  positionTrack && positionArtist && position &&
                  Math.abs(position.duration - activeMedia.duration) <= 2) {
                started.title = positionTrack;
                started.artist = positionArtist;
                activeMetadata = { title: positionTrack, artist: positionArtist };
              }
              // Some album widgets reuse one media element and publish new
              // metadata after its playing event. Bind the replacement only
              // when its live position and duration agree with this report.
              if (activeMedia && !activeMedia.paused && !activeMedia.ended &&
                  positionTrack && positionArtist && position &&
                  (activeMetadata?.title !== positionTrack || activeMetadata?.artist !== positionArtist) &&
                  Math.abs(position.duration - activeMedia.duration) <= 2 &&
                  Math.abs(position.position - activeMedia.currentTime) <= 1) {
                activeMetadata = { title: positionTrack, artist: positionArtist };
                mediaStarted.set(activeMedia, { ...activeMetadata, time: Date.now() });
              }
            }

            return result;
          };

          Object.defineProperty(ms, 'setPositionState', {
            value: wrapped,
            writable: true,
            configurable: true
          });

          positionHook = ms.setPositionState === wrapped;

        } catch (_) {}
      }

      function albumButtons() {
        return playButtons('button[class*="_iframe-play_"]');
      }

      function playButtons(selector) {
        return [...document.querySelectorAll(selector)].filter(b => {

          const r = b.getBoundingClientRect();
          const s = getComputedStyle(b);

          return !b.disabled &&
            b.getAttribute('aria-disabled') !== 'true' &&
            r.width > 0 &&
            r.height > 0 &&
            s.visibility !== 'hidden' &&
            s.display !== 'none';
        });
      }

      function snapshot() {

        const meta = ms?.metadata;
        reconcile(meta);
        const identity = activeMetadata;
        const currentMedia = identity?.title && identity.title === meta?.title &&
            identity.artist && identity.artist === meta?.artist ? activeMedia : null;

        const bar = document.querySelector(
          '[class*="_progressBar_"]'
        );

        const fill = document.querySelector(
          '[class*="_progressTrack_"]'
        );

        let progress = null;

        if (bar && fill) {

          const a = bar.getBoundingClientRect();
          const b = fill.getBoundingClientRect();

          if (
            a.width > 0 &&
            Math.abs(a.width - b.width) < 3
          ) {

            progress = Math.round(
              Math.max(
                0,
                Math.min(1, (b.right-a.left)/a.width)
              ) * 1000
            ) / 10;
          }
        }

        return {

          track: meta?.title || null,
          artist: meta?.artist || null,
          album: meta?.album?.trim() || null,
          state: ms?.playbackState || null,
          pageMode, documentID: voiceDocument, mediaCount: candidates.size,
          activeBase: currentMedia ? (duckEntry?.base ?? (currentMedia.volume > 0 ? currentMedia.volume : levels.get(currentMedia))) : null,

          actionHook,
          positionHook,

          actions: [...handlers.keys()],

          lastReportedPosition: position,
          positionTrack,
          positionArtist,

          visualProgressPercent: progress,
          albumPlayCandidates: albumButtons().length,
          trackPlayCandidates: playButtons('button[class*="_iframe-play-track_"]').length,
          playHook,
          mediaPlayOutcome,
          dispatchFailure,
          mediaMuted: typeof currentMedia?.muted === "boolean" ? currentMedia.muted : null,
          mediaVolume: Number.isFinite(currentMedia?.volume) ? currentMedia.volume : null,
          mediaSeconds: Number.isFinite(currentMedia?.currentTime) ? currentMedia.currentTime : null,
          mediaDuration: Number.isFinite(currentMedia?.duration) ? currentMedia.duration : null,
          mediaPaused: currentMedia?.paused ?? null,
          mediaIdentity: currentMedia ? activeMediaIDs.get(currentMedia) : null,
          mediaReadyState: currentMedia?.readyState ?? null,
          mediaSeeking: currentMedia?.seeking ?? null,
          mediaEnded: currentMedia?.ended ?? null,
          ducking: duckLease ? musicDucking('report', duckLease) : null,
          endedEvents,
          endStatus,
          lastSeekOutcome,
          naturalEnd,

          note:
            'Position is the last value reported by the site.'
        };
      }

      function run(action, seek) {

        if (action === 'wave-play') {
          const meta = ms?.metadata;
          if (embedded || !Array.isArray(seek) || seek[0] !== voiceDocument ||
              !meta?.title || !meta.artist || meta.title !== seek[1] || meta.artist !== seek[2] ||
              !handlers.has('play') || ms.playbackState === 'playing' ||
              (activeMedia && !activeMedia.paused && !activeMedia.ended)) return 'blocked';
          try {
            const task = handlers.get('play')({action:'play'});
            Promise.resolve(task).catch(() => { mediaPlayOutcome = 'wave-rejected'; });
            return 'play-requested';
          } catch (_) { return 'wave-rejected'; }
        }
        if (action === 'repair-level') {
          const sample = snapshot();
          const media = activeMedia;
          if (!Array.isArray(seek) || seek[1] !== voiceDocument || !sample.mediaIdentity ||
              seek[0] !== sample.mediaIdentity || media.paused !== false || media.ended ||
              media.seeking || media.muted || media.readyState < 2 || media.volume !== 0 ||
              [...candidates].some(other => other !== media && !other.paused && !other.ended &&
                 !other.muted && other.volume > 0 && other.readyState >= 2)) return false;
          const base = duckEntry?.base ?? levels.get(media) ?? 1;
          levels.set(media,base);
          if (duckEnabled && !duckEntry) attachDucking(media,true);
          if (duckEnabled && !duckEntry) return false;
          const entry = duckEntry ?? {media};
          if (!writeDuckVolume(entry,duckEnabled ? base * duckingFactor : base)) return false;
          if (duckEntry) { entry.from = entry.target = entry.last; tickDucking(); }
          return true;
        }
        if (action.startsWith('duck-')) return musicDucking(action.slice(5), seek);
        if (action === 'voice-sample' || action === 'voice-resume') {
          const current = snapshot();
          const result = { document: voiceDocument, media: current.mediaIdentity, seconds: current.mediaSeconds,
                           paused: current.mediaPaused, ended: current.mediaEnded,
                           seeking: current.mediaSeeking, at: Date.now(),
                           pausedAt: (current.mediaIdentity ? lastMediaPause.get(activeMedia) : null) ?? null };
          if (action === 'voice-resume') {
            result.requested = false;
            if (Array.isArray(seek) && seek[0] === current.mediaIdentity && seek[1] === voiceDocument &&
                seek[2] === result.pausedAt && current.mediaPaused === true &&
                current.mediaEnded === false && !current.mediaSeeking) {
              try {
                Promise.resolve(activeMedia.play()).catch(() => {});
                result.requested = true;
              } catch (_) {}
            }
          }
          return result;
        }

        if (action === 'resume-current') {
          const observed = snapshot();
          if (observed.mediaIdentity && observed.mediaPaused && !observed.mediaEnded) {
            try {
              activeMedia.play().catch(() => { mediaPlayOutcome = 'resume-rejected'; });
              return { result: 'Запрошен Play текущего медиаплеера', ...snapshot() };
            } catch {
              mediaPlayOutcome = 'resume-rejected';
              return { result: 'Play текущего медиаплеера отклонён', ...snapshot() };
            }
          }
          if (observed.mediaIdentity && !observed.mediaPaused && !observed.mediaEnded)
            return { result: 'Медиаплеер не на паузе', ...observed };
          action = 'play';
        }

        if (action === 'inspect') {

          return {
            result: 'Диагностика',
            ...snapshot()
          };
        }

        if (action === 'start-track') {
          if (!/^\/iframe\/album\/[1-9]\d*\/track\/[1-9]\d*\/?$/.test(location.pathname)) {
            return { startStatus: 'wrong-widget', ...snapshot() };
          }
          const id = Number.isSafeInteger(seek?.id) ? seek.id : 0;
          if (id < startID) return { startStatus: 'stale', ...snapshot() };
          if (id > startID) {
            startID = id;
            startRoute = dispatchFailure = null;
            mediaPlayOutcome = "not-called";
          }
          if (dispatchFailure) return { startStatus: dispatchFailure, ...snapshot() };
          if (startRoute) {
            return { route: startRoute, startStatus: 'already-dispatched', ...snapshot() };
          }
          const buttons = playButtons('button[class*="_iframe-play-track_"]');
          const header = albumButtons();
          if (buttons.length > 1) return { startStatus: 'ambiguous-row', ...snapshot() };
          const allowFallback = seek === true || seek?.fallback === true;
          const control = buttons[0] || (allowFallback && header.length === 1 ? header[0] : null);
          if (!control && (!allowFallback || !handlers.has('play')))
            return { startStatus: 'waiting-control', ...snapshot() };
          function refused(error) {
            if (id !== startID) return;
            startRoute = null;
            dispatchFailure = error?.name === 'NotAllowedError' ? 'access-denied' : 'handler-error';
          }
          try {
            const result = control ? control.click() : handlers.get('play')({ action: 'play' });
            startRoute = control ? (buttons.length ? 'track-button' : 'single-widget-header') : 'media-session';
            if (result?.then) Promise.resolve(result).catch(refused);
          } catch (error) { refused(error); }
          return { route: startRoute, startStatus: dispatchFailure || 'dispatched', ...snapshot() };
        }

        const coldStart = action === 'start';

        if (coldStart) action = 'play';

        if (
          coldStart &&
          ms?.playbackState === 'playing'
        ) {

          return {
            result: 'Музыка уже играет',
            ...snapshot()
          };
        }

        if (
          action === 'play' &&
          (
            coldStart ||
            !ms?.metadata?.title ||
            !handlers.has('play')
          )
        ) {

          const buttons = albumButtons();

          if (
            buttons.length === 1 &&
            ms?.playbackState !== 'playing'
          ) {

            buttons[0].click();

            return {
              result: 'Вызвана штатная кнопка альбома',
              route: 'album-button',
              ...snapshot()
            };
          }

          if (!handlers.has('play')) {

            return {
              result: 'Play пока недоступен',
              ...snapshot()
            };
          }
        }

        if (!allowed.has(action)) {

          return {
            result: 'Команда не разрешена',
            ...snapshot()
          };
        }

        if (action === 'seekto') {

          if (!seek || !Number.isFinite(seek.time)) {

            return {
              result: 'Перемотка отменена: неверное время',
              ...snapshot()
            };
          }

          const meta = ms?.metadata;

          if (
            meta?.title !== seek.track ||
            meta?.artist !== seek.artist
          ) {

            return {
              result: 'Перемотка отменена: песня изменилась',
              ...snapshot()
            };
          }

          if (
            !position ||
            positionTrack !== seek.track ||
            positionArtist !== seek.artist ||
            !Number.isFinite(position.duration) ||
            position.duration <= 0
          ) {

            return {
              result: 'Перемотка отменена: ждём данные новой песни',
              ...snapshot()
            };
          }
        }

        const handler = handlers.get(action);

        if (!handler) {

          return {
            result: 'Обработчик не зарегистрирован',
            action,
            ...snapshot()
          };
        }

        const beforeSerial = serial;
        const detail = {action};

        if (action === 'seekto') {

          detail.seekTime = Math.max(
            0,
            Math.min(
              position.duration - 0.1,
              seek.time
            )
          );

          detail.fastSeek = false;
          lastRequestedSeek = Date.now();

          lastSeekOutcome = {
            id: seek.id,
            status: 'invoking'
          };
        }

        try {

          const value = handler(detail);

          if (action === 'seekto') {

            lastSeekOutcome = {
              id: seek.id,
              status: 'handler-invoked'
            };
          }

          if (value && typeof value.then === 'function') {

            Promise.resolve(value).then(() => {

              if (
                action === 'seekto' &&
                lastSeekOutcome?.id === seek.id
              ) {

                lastSeekOutcome = {
                  id: seek.id,
                  status: 'resolved'
                };
              }

            }).catch(error => {

              if (
                action === 'seekto' &&
                lastSeekOutcome?.id === seek.id
              ) {

                lastSeekOutcome = {
                  id: seek.id,
                  status: 'rejected',
                  error: String(error).slice(0, 250)
                };
              }
            });
          }

          return {

            result: 'Обработчик вызван',
            route: 'media-session',
            action,

            seekIssued: action === 'seekto',
            seekTarget: detail.seekTime,
            beforeSerial,

            ...snapshot()
          };

        } catch (error) {

          if (action === 'seekto') {

            lastSeekOutcome = {
              id: seek.id,
              status: 'error',
              error: String(error).slice(0, 250)
            };
          }

          return {

            result: 'Ошибка обработчика',
            action,
            error: String(error).slice(0, 250),

            ...snapshot()
          };
        }
      }

      Object.defineProperty(
        window,
        '__plusOneMediaProbe',
        {
          value: Object.freeze({run}),
          configurable: false
        }
      );

    })();
    """#

    // MARK: - WebKit initialization

    override init() {

        let config = WKWebViewConfiguration()

        config.websiteDataStore = .default()
        #if DEBUG && targetEnvironment(simulator)
        if Self.usesMockPlayback { config.websiteDataStore = .nonPersistent() }
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true

        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.mediaProbe,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )

        web = WKWebView(
            frame: .zero,
            configuration: config
        )

        super.init()

        if let data = UserDefaults.standard.data(
            forKey: favoritesKey
        ),
        let saved = try? JSONDecoder().decode(
            Set<SongKey>.self,
            from: data
        ) {

            favorites = saved
        }

        web.navigationDelegate = self
        web.uiDelegate = self
    }

    func startOnce() {

        guard !started else { return }

        started = true
        #if DEBUG && targetEnvironment(simulator)
        if Self.usesMockPlayback {
            ready = true
            if !ProcessInfo.processInfo.arguments.contains("--empty-player") { publishMockSample(position: 4, playing: true) }
            return
        }
        #endif
        openAlbum()
    }

    func toggleOriginal() {
        showOriginal.toggle()
    }

    private func leaveAttempt() {
        finishStart(.cancelled)
        attempt = nil
        transportPaused = false
    }

    func openMusic() {
        leaveAttempt()

        autoStartTrack = nil
        load(
            "https://music.yandex.ru/",
            original: true
        )
    }

    /// Build 31 (P0): open the full web player page (never the per-track
    /// widget). This is the only shape in which Yandex Music itself can own the
    /// next track. The page is loaded as-is and observed read-only.
    func repairLevel() {
        guard !transportPaused, ready, isMusicOrigin, let sample = snapshot,
              let id = sample.mediaIdentity, let document = sample.documentID,
              sample.mediaVolume == 0, sample.mediaMuted == false, sample.mediaPaused == false,
              let data = try? JSONEncoder().encode(document), let literal = String(data: data, encoding: .utf8) else { return }
        let token = generation
        web.evaluateJavaScript("window.__plusOneMediaProbe?.run('repair-level', [\(id),\(literal)])") { [weak self] _, _ in
            guard let self, self.generation == token else { return }
            self.refreshSnapshot()
            self.trace(.recovery)
        }
    }

    func requestWavePlay(document: String, title: String, artist: String) {
        guard isFullPage, ready, !busy, !transportPaused, snapshot?.documentID == document,
              let data = try? JSONEncoder().encode([document, title, artist]),
              let args = String(data: data, encoding: .utf8) else { return }
        preparePlaybackAudio?()
        web.evaluateJavaScript("window.__plusOneMediaProbe?.run('wave-play', \(args))", completionHandler: nil)
    }

    func stopWavePage() {
        waveNavigation = nil
        if !ready { web.stopLoading() }
        transportPaused = true
        revision += 1
        busy = false
        web.pauseAllMediaPlayback(completionHandler: nil)
    }

    private var waveNavigation: WKNavigation?
    @discardableResult
    func openFullPage(_ address: String) -> WKNavigation? {
        leaveAttempt()
        autoStartTrack = nil
        waveNavigation = load(address, original: false)
        return waveNavigation
    }

    func openAlbum() {
        leaveAttempt()

        autoStartTrack = nil
        load(
            "https://music.yandex.ru/iframe/album/6017186",
            original: false
        )
    }

    func openTrack(
        _ track: YandexTrackReference,
        start: Bool = false, kind: PlayerAttempt.Kind = .manual, deadline: Double? = nil,
        loadPage: ((WKWebView, URL) -> WKNavigation?)? = nil
    ) {
        requestedTrack = track
        if start { beginAttempt(track, kind: kind, deadline: deadline ?? ProcessInfo.processInfo.systemUptime + 17) }
        else { leaveAttempt() }
        startAttempts = [start ? "navigation=requested" : "navigation=manual"]
        startDispatched = false
        autoStartTrack = start ? track : nil
        autoStartNavigation = load(track.widgetLink, original: false, loadPage: loadPage)
        expectedNavigation = autoStartNavigation
        if start {
            trace(.requested)
            if autoStartNavigation == nil { finishStart(.navigationError) }
        }
    }

    func isOpeningTrack(_ track: YandexTrackReference) -> Bool {
        autoStartTrack == track || (busy && currentWidgetTrack == track)
    }

    private var currentWidgetTrack: YandexTrackReference? {
        guard isWidget, let url = web.url else { return nil }
        return YandexTrackReference(url.absoluteString)
    }

    var isTrackWidget: Bool { currentWidgetTrack != nil }

    var preferenceTrack: YandexTrackReference? {
        guard snapshot?.songKey != nil else { return nil }
        #if DEBUG && targetEnvironment(simulator)
        if Self.usesMockPlayback {
            return YandexTrackReference("https://music.yandex.ru/album/900/track/\(901 + mockTrackIndex)")
        }
        #endif
        return currentWidgetTrack
    }

    var confirmedWidgetTrack: YandexTrackReference? {
        guard isPlaying, snapshot?.songKey != nil, attempt?.result == .moving, attempt?.track == currentWidgetTrack else { return nil }
        return currentWidgetTrack
    }

    private func clearSeek() {

        pendingSeek = nil
        pendingPosition = nil
    }

    private func resetPage() {

        generation += 1
        revision += 1
        endGate = MusicEndGate()
        playedSong = nil
        observedEndCount = 0

        snapshot = nil
        observedPlayback = .opening
        lastObservationAt = nil
        observationRevision = nil
        clock = PlaybackClock()

        clearSeek()

        webState = .none
        hasPlayed = false
        ready = false
        busy = false
        reading = false
    }

    @discardableResult
    private func load(
        _ address: String,
        original: Bool,
        loadPage: ((WKWebView, URL) -> WKNavigation?)? = nil
    ) -> WKNavigation? {

        #if DEBUG && targetEnvironment(simulator)
        if Self.usesMockPlayback { return nil }
        #endif

        guard let url = URL(string: address) else { return nil }

        resetPage()

        showOriginal = original
        report = "Загрузка официальной страницы…"

        if let loadPage { expectedNavigation = loadPage(web, url) }
        else { expectedNavigation = web.load(URLRequest(url: url)) }
        return expectedNavigation
    }

    func back() {

        guard web.canGoBack else { return }
        leaveAttempt()

        autoStartTrack = nil
        resetPage()
        showOriginal = true
        expectedNavigation = web.goBack()
    }

    func reload() {
        leaveAttempt()
        autoStartTrack = nil
        resetPage()
        expectedNavigation = web.reload()
    }

    // MARK: - Snapshot polling

    func refreshSnapshot() {

        #if DEBUG && targetEnvironment(simulator)
        if Self.usesMockPlayback {
            if let position = clock.current() {
                publishMockSample(position: position, playing: isPlaying)
            }
            return
        }
        #endif

        if playbackObservation == .uncertain, observedPlayback == .playing {
            observedPlayback = .uncertain
            clock.freeze()
        }

        guard isMusicOrigin,
              ready,
              !reading,
              !busy else {
            return
        }

        reading = true

        let token = generation
        let rev = revision

        let script =
            "JSON.stringify(window.__plusOneMediaProbe?.run('inspect') ?? null)"

        web.evaluateJavaScript(script) {

            [weak self] value, error in

            guard let self,
                  token == self.generation,
                  rev == self.revision else {
                return
            }

            guard self.isMusicOrigin, !self.busy else {

                self.reading = false
                return
            }

            guard error == nil,
                  let raw = value as? String,
                  let data = raw.data(using: .utf8),
                  let sample = try? JSONDecoder().decode(
                    MusicSnapshot.self,
                    from: data
                  ) else {

                self.clock.freeze()
                self.observedPlayback = .uncertain
                self.snapshotReadError = error.map { "webkit:\(($0 as NSError).code)" } ?? "missing-media-snapshot"
                self.reading = false
                return
            }

            self.web.requestMediaPlaybackState {

                [weak self] state in

                guard let self,
                      token == self.generation,
                      rev == self.revision else {
                    return
                }

                self.reading = false

                guard !self.busy,
                      self.isMusicOrigin else {
                    return
                }

                let wasSeeking = self.pendingSeek != nil
                let changed =
                    self.snapshot?.track != sample.track ||
                    self.snapshot?.artist != sample.artist

                if changed {

                    self.clearSeek()
                    self.clock = PlaybackClock()
                }

                let previous = self.observationRevision == rev ? self.snapshot : nil
                let age = self.lastObservationAt.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
                self.observedPlayback = PlaybackObservation.reconcile(sample, previous: previous, native: state, age: age)
                self.lastObservationAt = ProcessInfo.processInfo.systemUptime
                self.observationRevision = rev
                self.snapshot = sample
                self.snapshotSequence += 1
                self.snapshotReadError = "none"
                self.webState = state

                self.traceChange(previous: previous)
                if let pending = self.attempt, pending.result == nil, self.currentWidgetTrack == pending.track {
                    if sample.dispatchFailure != nil || sample.mediaPlayOutcome == "NotAllowedError" {
                        self.finishStart(sample.dispatchFailure == "access-denied" || sample.mediaPlayOutcome == "NotAllowedError" ? .denied : .handlerError)
                    } else if self.isPlaying && !wasSeeking && state != .paused && state != .suspended {
                        self.finishStart(.moving)
                    }
                }
                if self.isPlaying {
                    self.hasPlayed = true
                    if let song = sample.songKey { self.playedSong = song }
                }

                self.clock.update(
                    sample,
                    playing: self.isPlaying
                )

                self.checkSeek(sample)
                let end = self.endGate.decision(sample, playedSong: self.playedSong, seeking: wasSeeking,
                                               nowMS: Date().timeIntervalSince1970 * 1000)
                let endedCount = sample.endedEvents ?? 0
                if endedCount > self.observedEndCount || (end != .duplicate && end != .absent) {
                    self.observedEndCount = endedCount
                    let widget = self.currentWidgetTrack.map { "\($0.albumID):\($0.trackID)" } ?? "album"
                    self.endReport = "ended=\(endedCount) widget=\(widget) bridge=\(sample.endStatus ?? "—") gate=\(end.rawValue)"
                }
                if end == .accepted && !self.transportPaused {
                    if var ticket = self.attempt {
                        guard ticket.track == self.currentWidgetTrack, ticket.consumeEnd(id: self.sequence) else { return }
                        self.attempt = ticket
                    }
                    self.trace(.ended)
                    self.completedSongs += 1
                }
            }
        }
    }

    private func beginCommand() {

        revision += 1
        reading = false
        busy = true
    }

    // MARK: - Seeking

    func seek(
        to seconds: Double,
        song: SongKey
    ) {

        #if DEBUG && targetEnvironment(simulator)
        if Self.usesMockPlayback {
            if snapshot?.songKey == song, seconds.isFinite {
                publishMockSample(position: seconds, playing: isPlaying)
            }
            return
        }
        #endif

        report = """
        SEEK: \(song.title)
        Цель: \(String(format: "%.2f", seconds)) сек.
        """

        guard isWebPlayer, ready, !busy else {

            report += "\nПлеер пока не готов."
            return
        }

        guard snapshot?.songKey == song,
              snapshot?.actions.contains("seekto") == true,
              seconds.isFinite,
              let p = snapshot?.matchingPosition else {

            report += "\nНет корректных данных текущей песни."
            return
        }

        let target = min(
            max(0, p.duration - 0.1),
            max(0, seconds)
        )

        let id = UUID().uuidString

        let command = SeekCommand(
            id: id,
            track: song.title,
            artist: song.artist,
            time: target
        )

        guard let data = try? JSONEncoder().encode(command),
              let args = String(
                data: data,
                encoding: .utf8
              ) else {
            return
        }

        clearSeek()
        beginCommand()

        pendingPosition = target

        execute(
            "seekto",
            args: args,
            seekID: id,
            song: song
        )
    }

    private func checkSeek(
        _ sample: MusicSnapshot
    ) {

        guard let pending = pendingSeek else {
            return
        }

        let age =
            ProcessInfo.processInfo.systemUptime -
            pending.sentAt

        if sample.songKey != pending.song {

            report = "SEEK отменён: песня изменилась."
            clearSeek()
            return
        }

        if let outcome = sample.lastSeekOutcome,
           outcome.id == pending.id,
           outcome.status == "rejected" ||
           outcome.status == "error" {

            report = """
            SEEK: ошибка обработчика.
            \(outcome.error ?? outcome.status)
            """

            clearSeek()
            return
        }

        if let p = sample.matchingPosition,
           p.serial > pending.serial,
           p.position >= pending.target - 2,
           p.position <= pending.target +
             (isPlaying ? age * p.playbackRate : 0) + 2 {

            report = """
            SEEK: новая позиция получена.
            Цель: \(String(format: "%.2f", pending.target))
            Яндекс: \(String(format: "%.2f", p.position))
            """

            clearSeek()
            return
        }

        if age >= 8 {

            report = """
            SEEK: новая позиция не подтверждена.
            Цель: \(pending.target)
            Яндекс: \(sample.matchingPosition?.position ?? -1)
            """

            clearSeek()
        }
    }

    // MARK: - Playback controls

    func togglePlayback(playing desired: Bool? = nil) {
        if desired == false || (desired == nil && isPlaying) {
            trace(.pause)
            transportPaused = true
            let startingTrack = attempt != nil && attempt?.result == nil
            finishStart(.cancelled)
            autoStartTrack = nil
            autoStartNavigation = nil
            if startingTrack { startAttempts.append("cancelled-by-pause") }
            if startingTrack {
                if !ready { web.stopLoading() }
                // Invalidate an in-flight Play callback before requesting pause.
                beginCommand()
                let token = generation
                let rev = revision
                web.pauseAllMediaPlayback { [weak self] in
                    guard let self, token == self.generation, rev == self.revision else { return }
                    self.clock.freeze()
                    self.busy = false
                    self.refreshSnapshot()
                }
                return
            }
        }

        #if DEBUG && targetEnvironment(simulator)
        if Self.usesMockPlayback {
            publishMockSample(position: clock.current() ?? 0, playing: desired ?? !isPlaying)
            return
        }
        #endif

        guard isWebPlayer, ready, !busy else {
            return
        }

        clearSeek()
        let shouldPlay = desired ?? !isPlaying
        if shouldPlay {
            transportPaused = false
            preparePlaybackAudio?()
            if let track = currentWidgetTrack, attempt?.result != .moving {
                beginAttempt(track, kind: .resume, deadline: ProcessInfo.processInfo.systemUptime + 17)
                trace(.requested)
            }
        }
        let alreadyPlaying = isPlaying
        let alreadyPaused = playbackObservation == .paused
        beginCommand()

        let token = generation
        let rev = revision

        web.requestMediaPlaybackState {

            [weak self] state in

            guard let self,
                  token == self.generation,
                  rev == self.revision else {
                return
            }

            self.webState = state

            if shouldPlay ? alreadyPlaying : alreadyPaused {
                self.busy = false
                self.refreshSnapshot()
                return
            }

            if !shouldPlay {

                self.hasPlayed = true

                self.web.pauseAllMediaPlayback {

                    [weak self] in

                    guard let self,
                          token == self.generation,
                          rev == self.revision else {
                        return
                    }

                    self.clock.freeze()
                    self.report = "WebKit: запрос паузы завершён."

                    self.busy = false
                    self.refreshSnapshot()
                }

            } else {

                self.execute(
                    self.hasPlayed ? "resume-current" : "start"
                )
            }
        }
    }

    @discardableResult
    func control(_ action: String) -> Bool {

        #if DEBUG && targetEnvironment(simulator)
        if Self.usesMockPlayback {
            guard action == "nexttrack" || action == "previoustrack" else { return false }
            let step = action == "nexttrack" ? 1 : -1
            mockTrackIndex = (mockTrackIndex + step + Self.mockTracks.count) % Self.mockTracks.count
            publishMockSample(position: 4, playing: isPlaying)
            return true
        }
        #endif

        guard [
            "nexttrack",
            "previoustrack",
            "inspect"
        ].contains(action),
        !busy,
        ready,
        isWebPlayer else {
            return false
        }

        if action != "inspect" {
            clearSeek()
        }

        beginCommand()

        execute(action)

        return true
    }

    private func execute(
        _ action: String,
        args: String = "null",
        seekID: String? = nil,
        song: SongKey? = nil
    ) {

        let token = generation
        let rev = revision

        let script = #"""
        (() => {

          if (!window.__plusOneMediaProbe) {
            return 'Модуль не найден. Обнови альбом.';
          }

          const duckingSeed = \#(duckingSeed);
          if (duckingSeed) window.__plusOneMediaProbe.run('duck-begin', duckingSeed);

          return JSON.stringify(
            window.__plusOneMediaProbe.run(
              '\#(action)',
              \#(args)
            ),
            null,
            2
          );

        })()
        """#

        web.evaluateJavaScript(script) {

            [weak self] value, error in

            guard let self,
                  token == self.generation,
                  rev == self.revision else {
                return
            }

            if action == "start-track" {
                if let error {
                    self.startAttempts.append("javascript-error=\((error as NSError).code)")
                } else if let raw = value as? String,
                          let reply = try? JSONDecoder().decode(WidgetStartReply.self, from: Data(raw.utf8)) {
                    self.startAttempts.append("\(reply.startStatus) route=\(reply.route ?? "—") row=\(reply.trackPlayCandidates ?? 0) header=\(reply.albumPlayCandidates ?? 0)")
                    self.startDispatched = reply.route != nil && ["dispatched", "already-dispatched"].contains(reply.startStatus)
                    self.dispatchPath = reply.route.flatMap(PlayerTrace.Path.init(rawValue:))
                    self.trace(.dispatch)
                    if ["handler-error", "access-denied"].contains(reply.startStatus) {
                        self.finishStart(reply.startStatus == "access-denied" ? .denied : .handlerError)
                        return
                    }
                } else {
                    self.startAttempts.append("bridge-unavailable")
                }
            }

            if let error {

                self.report =
                    "Ошибка JavaScript: \(error.localizedDescription)"

            } else {

                self.report =
                    (value as? String) ?? "Нет данных"

                if action == "inspect" {

                    let t = self.clock.current()

                    self.report +=
                        "\n\nОценка +ONE, сек.: " +
                        (
                            t.map {
                                String(format: "%.2f", $0)
                            } ?? "—"
                        )

                    self.report +=
                        "\nWebKit: \(self.webState.rawValue)"
                }
            }

            if action == "seekto" {

                if error == nil,
                   let song,
                   let seekID,
                   let raw = value as? String,
                   let data = raw.data(using: .utf8),
                   let ack = try? JSONDecoder().decode(
                    SeekReply.self,
                    from: data
                   ),
                   ack.seekIssued == true,
                   let target = ack.seekTarget,
                   let serial = ack.beforeSerial {

                    self.pendingSeek = PendingSeek(
                        id: seekID,
                        song: song,
                        target: target,
                        serial: serial,
                        sentAt:
                            ProcessInfo.processInfo.systemUptime
                    )

                    self.pendingPosition = target

                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 9
                    ) { [weak self] in

                        guard let self,
                              token == self.generation,
                              self.pendingSeek?.id == seekID else {
                            return
                        }

                        self.report =
                            "SEEK: нет подтверждения новой позиции."

                        self.clearSeek()
                    }

                } else {

                    self.clearSeek()
                }
            }

            self.busy = false
            self.refreshSnapshot()
        }
    }

    func stateTest() {

        guard isMusicOrigin else { return }

        web.requestMediaPlaybackState {

            [weak self] state in

            self?.report =
                "Состояние WebKit: \(state) (\(state.rawValue))"
        }
    }

    // MARK: - Navigation

    nonisolated static func permitsMusicNavigation(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.absoluteString == "about:blank" { return true }
        guard url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        return ["music.yandex.ru", "www.yandex.ru", "yandex.ru", "passport.yandex.ru",
                "passport.yandex.com", "id.yandex.ru", "oauth.yandex.ru",
                "login.yandex.ru", "smartcaptcha.yandexcloud.net", "captcha-api.yandex.ru"].contains(host)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {

        if navigationAction.targetFrame?.isMainFrame == false {

            decisionHandler(.allow)
            return
        }

        let url = navigationAction.request.url

        if Self.permitsMusicNavigation(url) {

            decisionHandler(.allow)

        } else {

            report = "Внешняя ссылка не открыта."
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {

        if navigationAction.targetFrame == nil, Self.permitsMusicNavigation(navigationAction.request.url) {

            webView.load(navigationAction.request)
        }

        return nil
    }

    func webView(
        _ webView: WKWebView,
        didCommit navigation: WKNavigation!
    ) {
        guard expectedNavigation == nil || expectedNavigation === navigation else { return }
        resetPage()

        host = webView.url?.host ?? "—"
        canGoBack = webView.canGoBack

        if !isWidget && (!isMusicOrigin || waveNavigation == nil || waveNavigation !== navigation) {
            showOriginal = true
        }
    }

    func webView(
        _ webView: WKWebView,
        didFinish navigation: WKNavigation!
    ) {
        guard expectedNavigation == nil || expectedNavigation === navigation else { return }
        if autoStartTrack != nil && autoStartNavigation !== navigation { return }
        if attempt == nil { expectedNavigation = nil }
        host = webView.url?.host ?? "—"
        canGoBack = webView.canGoBack
        ready = true

        report = isWidget
            ? "Плеер открыт. Нажми Play."
            : (isMusicOrigin ? "Открыта веб-страница Яндекс Музыки." : "После входа открой тестовый альбом.")

        if isMusicOrigin { preparePlaybackAudio?() }
        if isMusicOrigin, duckingLease != nil {
            web.evaluateJavaScript("window.__plusOneMediaProbe?.run('duck-begin', \(duckingSeed))", completionHandler: nil)
        }
        refreshSnapshot()
        if let requested = autoStartTrack, navigation === autoStartNavigation {
            if currentWidgetTrack == requested {
                scheduleStart(requested, attempt: 0)
            } else {
                autoStartTrack = nil
                autoStartNavigation = nil
                startAttempts.append("unexpected-widget")
                finishStart(.navigationError)
            }
        }
    }

    private func scheduleStart(_ track: YandexTrackReference, attempt: Int) {

        guard autoStartTrack == track, ready, currentWidgetTrack == track else { return }

        guard let ticket = self.attempt, ticket.track == track, ticket.result == nil else { return }
        if ProcessInfo.processInfo.systemUptime >= ticket.deadline {
            finishStart(.timeout)
            return
        }
        // Seven opportunities to discover a control, never a second toggle.
        if attempt >= 7 { refreshSnapshot(); return }
        if !busy && !startDispatched && !isPlaying {
            beginCommand()
            execute("start-track", args: "{id:\(ticket.id),fallback:\(attempt >= 3)}")
        } else if !busy {
            refreshSnapshot()
        }

        let token = generation

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in

            guard let self, token == self.generation else {
                return
            }

            guard self.sequence == ticket.id else { return }
            self.scheduleStart(track, attempt: attempt + 1)
        }
    }

    private func failure(_ error: Error) {

        let e = error as NSError

        if e.domain == NSURLErrorDomain &&
            e.code == NSURLErrorCancelled {
            return
        }

        let failedStart = autoStartTrack
        autoStartTrack = nil
        if failedStart != nil {
            startAttempts.append("navigation-error=\(e.code)")
            finishStart(.navigationError)
        }
        resetPage()

        report =
            "Ошибка загрузки: \(e.domain), код \(e.code)"
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {

        guard expectedNavigation == nil || expectedNavigation === navigation else { return }
        failure(error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {

        guard expectedNavigation == nil || expectedNavigation === navigation else { return }
        failure(error)
    }
}

// MARK: - Persistent WebView

struct MusicLoginWeb: UIViewRepresentable {

    let web: WKWebView

    func makeUIView(
        context: Context
    ) -> WKWebView {

        web
    }

    func updateUIView(
        _ uiView: WKWebView,
        context: Context
    ) {}
}

/// The same full-size catalog view stays mounted while switching between the
/// native results and the diagnostic preview.
private struct CatalogSearchWeb: UIViewRepresentable {

    let web: WKWebView
    let exposesPage: Bool

    func makeUIView(context: Context) -> WKWebView {
        web.accessibilityElementsHidden = !exposesPage
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        uiView.accessibilityElementsHidden = !exposesPage
    }
}

// MARK: - Time formatting

private func musicTime(
    _ seconds: Double?
) -> String {

    guard let seconds,
          seconds.isFinite,
          seconds >= 0,
          seconds < 864000 else {
        return "—:—"
    }

    let whole = Int(seconds)

    return String(
        format: "%d:%02d",
        whole / 60,
        whole % 60
    )
}

// MARK: - Seek bar v9.1

struct OneSeekBar: View {

    let clock: PlaybackClock
    let song: SongKey?
    let pendingPosition: Double?
    let enabled: Bool
    let accent: Color

    let onSeek: (Double, SongKey) -> Void

    @GestureState private var dragging: Double? = nil

    private func fraction(
        x: CGFloat,
        width: CGFloat
    ) -> Double {

        guard width > 0 else { return 0 }

        return min(
            1,
            max(0, Double(x / width))
        )
    }

    private func commit(_ value: Double) {

        guard enabled,
              let song,
              let duration = clock.duration,
              duration > 0 else {
            return
        }

        onSeek(
            min(1, max(0, value)) * duration,
            song
        )
    }

    var body: some View {

        VStack(spacing: 0) {

            GeometryReader { geo in

                let usableWidth = max(
                    1,
                    geo.size.width - 18
                )

                TimelineView(
                    .periodic(from: .now, by: 0.25)
                ) { _ in

                    let duration = clock.duration ?? 0

                    let position =
                        pendingPosition ??
                        clock.current() ??
                        0

                    let currentFraction = duration > 0
                        ? min(
                            1,
                            max(0, position / duration)
                        )
                        : 0

                    let displayed =
                        dragging ?? currentFraction

                    ZStack(alignment: .leading) {

                        Capsule()
                            .fill(Color.white.opacity(0.13))
                            .frame(
                                width: usableWidth,
                                height: 5
                            )
                            .offset(x: 9)

                        Capsule()
                            .fill(accent)
                            .frame(
                                width:
                                    usableWidth *
                                    CGFloat(displayed),
                                height: 5
                            )
                            .offset(x: 9)

                        Circle()
                            .fill(accent)
                            .frame(width: 18, height: 18)
                            .offset(
                                x:
                                    usableWidth *
                                    CGFloat(displayed)
                            )
                    }
                    .frame(
                        width: geo.size.width,
                        height: geo.size.height,
                        alignment: .leading
                    )
                }
                .allowsHitTesting(false)

                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .gesture(

                        DragGesture(minimumDistance: 0)

                            .updating($dragging) {

                                value, state, _ in

                                guard enabled else {
                                    return
                                }

                                state = fraction(
                                    x: value.location.x - 9,
                                    width: usableWidth
                                )
                            }

                            .onEnded { value in

                                commit(
                                    fraction(
                                        x: value.location.x - 9,
                                        width: usableWidth
                                    )
                                )
                            }
                    )
                    .allowsHitTesting(enabled)
            }
            .frame(height: 44)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Позиция воспроизведения")
            .accessibilityValue(Text(musicTime(pendingPosition ?? clock.current())))
            .accessibilityIdentifier("playback.seek")
            .accessibilityAdjustableAction { direction in
                guard let duration = clock.duration, duration > 0 else { return }
                let position = pendingPosition ?? clock.current() ?? 0
                switch direction {
                case .increment: commit((position + 5) / duration)
                case .decrement: commit((position - 5) / duration)
                @unknown default: break
                }
            }

            TimelineView(
                .periodic(from: .now, by: 0.25)
            ) { _ in

                let duration = clock.duration

                let displayedPosition: Double? = {

                    if let dragging,
                       let duration {
                        return dragging * duration
                    }

                    return
                        pendingPosition ??
                        clock.current()
                }()

                HStack {

                    Text(musicTime(displayedPosition))

                    Spacer()

                    Text(musicTime(duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .opacity(enabled ? 1 : 0.5)
    }
}

// ==================================================
// MARK: - KARAOKE MODULE v10
// ==================================================

struct KaraokeWord: Equatable {

    let text: String
    let start: Double
}

struct KaraokeLine: Identifiable, Equatable {

    var id: Int = 0
    var text: String
    var start: Double
    var end: Double?
    var words: [KaraokeWord] = []
}

struct LyricsRecord: Decodable {

    let id: Int
    let trackName: String
    let artistName: String
    let albumName: String?
    let duration: Double
    let instrumental: Bool

    let hasWordSync: Bool?
    let plainLyrics: String?
    let syncedLyrics: String?
    let lyricsfile: String?
}

struct KaraokeDocument {

    enum Mode: String {
        case words = "Пословная синхронизация"
        case lines = "Построчная синхронизация"
        case plain = "Текст без синхронизации"
        case instrumental = "Инструментальная композиция"
        case unavailable = "Текст не найден"
    }

    let recordID: Int?
    let mode: Mode
    let lines: [KaraokeLine]
    let plain: String
    let matchedDuration: Double?

    var plainLines: [String] {
        plain.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    }

    static var unavailable: KaraokeDocument {

        KaraokeDocument(
            recordID: nil,
            mode: .unavailable,
            lines: [],
            plain: "",
            matchedDuration: nil
        )
    }

    func activeIndex(
        at position: Double
    ) -> Int? {

        guard let index = lines.lastIndex(
            where: { $0.start <= position }
        ) else {
            return nil
        }

        if let end = lines[index].end,
           position >= end {
            return nil
        }

        return index
    }
}

/// The three lines shown at once: the previous, the current and the next.
struct KaraokeWindow: Equatable {

    var previous: KaraokeLine?
    var current: KaraokeLine?
    var next: KaraokeLine?
}

extension KaraokeDocument {

    /// A fixed three-line window around the playback position.
    /// The current line is the last one that has already started. Before the
    /// first line the upcoming line is shown so the singer can prepare.
    /// Timings come only from parsed metadata; nothing is invented here.
    func window(
        at position: Double
    ) -> KaraokeWindow {

        guard !lines.isEmpty else {
            return KaraokeWindow(
                previous: nil,
                current: nil,
                next: nil
            )
        }

        guard let index = lines.lastIndex(
            where: { $0.start <= position }
        ) else {
            return KaraokeWindow(
                previous: nil,
                current: nil,
                next: lines.first
            )
        }

        return KaraokeWindow(
            previous: index > 0 ? lines[index - 1] : nil,
            current: lines[index],
            next: index + 1 < lines.count ? lines[index + 1] : nil
        )
    }
}

// MARK: - Lyrics parser

enum LyricsParser {

    static func document(
        from record: LyricsRecord
    ) -> KaraokeDocument {

        var lines: [KaraokeLine] = []
        var mode: KaraokeDocument.Mode = .unavailable

        let plain = record.plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if record.instrumental {

            mode = .instrumental

        } else {

            if record.hasWordSync == true,
               let yaml = record.lyricsfile {

                lines = parseLyricsfile(yaml)

                if lines.contains(where: { !$0.text.isEmpty }) {

                    mode = lines.contains {
                        !$0.words.isEmpty
                    }
                    ? .words
                    : .lines
                } else {
                    lines = []
                }
            }

            if lines.isEmpty,
               let lrc = record.syncedLyrics {

                lines = parseLRC(lrc)

                if lines.contains(where: { !$0.text.isEmpty }) {
                    mode = .lines
                } else {
                    lines = []
                }
            }

            if lines.isEmpty && !plain.isEmpty {
                mode = .plain
            }
        }

        return KaraokeDocument(
            recordID: record.id,
            mode: mode,
            lines: lines,
            plain: plain,
            matchedDuration: record.duration
        )
    }

    // Standard LRC:
    // [mm:ss.xx] Text
    // Also supports multiple timestamps.

    static func parseLRC(
        _ source: String
    ) -> [KaraokeLine] {

        guard let regex = try? NSRegularExpression(
            pattern: #"\[(\d{1,3}):(\d{1,2}(?:[.,]\d+)?)\]"#
        ) else {
            return []
        }

        var result: [KaraokeLine] = []
        var offset: Double = 0

        for raw in source.components(
            separatedBy: .newlines
        ) {

            let line = raw.trimmingCharacters(
                in: .whitespacesAndNewlines
            )

            if line.lowercased().hasPrefix("[offset:"),
               line.hasSuffix("]") {

                let value = line
                    .dropFirst(8)
                    .dropLast()

                if let ms = Double(value), ms.isFinite {
                    offset = ms / 1000
                }

                continue
            }

            let ns = line as NSString

            let matches = regex.matches(
                in: line,
                range: NSRange(
                    location: 0,
                    length: ns.length
                )
            )

            guard let last = matches.last else {
                continue
            }

            let text = ns.substring(
                from: NSMaxRange(last.range)
            )
            .trimmingCharacters(in: .whitespaces)

            for match in matches {

                let minute = Double(
                    ns.substring(with: match.range(at: 1))
                )

                let second = Double(
                    ns.substring(with: match.range(at: 2))
                        .replacingOccurrences(
                            of: ",",
                            with: "."
                        )
                )

                guard let minute,
                      let second,
                      second < 60 else {
                    continue
                }

                result.append(
                    KaraokeLine(
                        text: text,
                        start: minute * 60 + second,
                        end: nil
                    )
                )
            }
        }

        for index in result.indices {

            result[index].start = max(
                0,
                result[index].start + offset
            )
        }

        return finalize(result)
    }

    // Limited parser for LRCLIB Lyricsfile YAML.
    // No external dependencies.
    // Unrecognized formats fall back to standard LRC.

    private struct RawWord {

        var text = ""
        var startMS: Double?
    }

    private struct RawLine {

        var text = ""
        var startMS: Double?
        var endMS: Double?
        var words: [RawWord] = []
    }

    private static func scalar(
        _ source: String
    ) -> String? {

        let value = source.trimmingCharacters(
            in: .whitespaces
        )

        if value == "|" ||
           value == ">" ||
           value.hasPrefix("|-") ||
           value.hasPrefix(">-") {

            return nil
        }

        if value.hasPrefix("'") {

            guard value.hasSuffix("'"),
                  value.count >= 2 else {
                return nil
            }

            return String(
                value.dropFirst().dropLast()
            )
            .replacingOccurrences(
                of: "''",
                with: "'"
            )
        }

        if value.hasPrefix("\"") {

            guard let data = value.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(
                    String.self,
                    from: data
                  ) else {
                return nil
            }

            return decoded
        }

        return value
    }

    static func parseLyricsfile(
        _ source: String
    ) -> [KaraokeLine] {

        var rawLines: [RawLine] = []

        var currentLine: RawLine?
        var currentWord: RawWord?

        var insideLines = false
        var insideWords = false

        var lineIndent: Int?
        var wordIndent: Int?

        func flushWord() {

            if let word = currentWord {
                currentLine?.words.append(word)
            }

            currentWord = nil
        }

        func flushLine() {

            flushWord()

            if let line = currentLine {
                rawLines.append(line)
            }

            currentLine = nil
            insideWords = false
            wordIndent = nil
        }

        for raw in source.components(
            separatedBy: .newlines
        ) {

            let text = raw.trimmingCharacters(
                in: .whitespacesAndNewlines
            )

            if text.isEmpty { continue }

            let indent = raw.prefix {
                $0 == " "
            }.count

            if !insideLines {

                if text == "lines:" {
                    insideLines = true
                }

                continue
            }

            if indent == 0 &&
               !text.hasPrefix("-") {

                break
            }

            if text.hasPrefix("- text:") {

                let rawValue = String(
                    text.dropFirst(7)
                )

                guard let value = scalar(rawValue) else {
                    return []
                }

                if lineIndent == nil {
                    lineIndent = indent
                }

                if indent == lineIndent {

                    flushLine()

                    currentLine = RawLine(
                        text: value,
                        startMS: nil,
                        endMS: nil
                    )

                } else if insideWords {

                    if let wordIndent,
                       wordIndent != indent {
                        return []
                    }

                    wordIndent = indent

                    flushWord()

                    currentWord = RawWord(
                        text: value,
                        startMS: nil
                    )

                } else {

                    return []
                }

                continue
            }

            if text == "words:" {

                insideWords = true
                continue
            }

            if text.hasPrefix("start_ms:") {

                let value = String(
                    text.dropFirst(9)
                )
                .trimmingCharacters(in: .whitespaces)

                guard let ms = Double(value),
                      ms.isFinite,
                      ms >= 0 else {
                    return []
                }

                if insideWords,
                   currentWord != nil {

                    currentWord?.startMS = ms

                } else {

                    currentLine?.startMS = ms
                }

                continue
            }

            if text.hasPrefix("end_ms:") &&
               !insideWords {

                let value = String(
                    text.dropFirst(7)
                )
                .trimmingCharacters(in: .whitespaces)

                currentLine?.endMS = Double(value)
            }
        }

        flushLine()

        guard !rawLines.isEmpty else {
            return []
        }

        var result: [KaraokeLine] = []

        for raw in rawLines {

            guard let ms = raw.startMS,
                  ms.isFinite,
                  ms >= 0 else {
                return []
            }

            let start = ms / 1000

            var end: Double?

            if let endMS = raw.endMS,
               endMS.isFinite,
               endMS > ms {

                end = endMS / 1000
            }

            let words = raw.words.compactMap {

                word -> KaraokeWord? in

                guard let wordMS = word.startMS,
                      wordMS.isFinite,
                      wordMS >= ms - 100 else {
                    return nil
                }

                if let end,
                   wordMS / 1000 > end {
                    return nil
                }

                return KaraokeWord(
                    text: word.text,
                    start: max(start, wordMS / 1000)
                )
            }

            let combined = words
                .map(\.text)
                .joined()
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                )

            let original = raw.text.trimmingCharacters(
                in: .whitespacesAndNewlines
            )

            let sortedWords = zip(
                words,
                words.dropFirst()
            ).allSatisfy {
                $0.0.start <= $0.1.start
            }

            let validWords =
                words.count == raw.words.count &&
                sortedWords &&
                combined == original

            result.append(
                KaraokeLine(
                    text: raw.text,
                    start: start,
                    end: end,
                    words: validWords ? words : []
                )
            )
        }

        return finalize(result)
    }

    private static func finalize(
        _ lines: [KaraokeLine]
    ) -> [KaraokeLine] {

        var result = lines.sorted {
            $0.start < $1.start
        }

        for index in result.indices {

            result[index].id = index

            if index + 1 < result.count {

                let nextStart = result[index + 1].start

                if let end = result[index].end {

                    result[index].end = min(
                        end,
                        nextStart
                    )

                } else {

                    result[index].end = nextStart
                }
            }
        }

        return result
    }
}

// MARK: - LRCLIB networking

enum LyricsRequestError: LocalizedError, Equatable {
    case invalidURL
    case http(Int)
    case invalidResponse
    case rateLimited
    case decode
    case ambiguous
    case invalidLyrics

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Не удалось сформировать запрос."
        case .http(let status):
            return "LRCLIB: HTTP \(status)"
        case .invalidResponse:
            return "Некорректный ответ LRCLIB."
        case .rateLimited:
            return "LRCLIB ограничил запросы. Повтори позже."
        case .decode:
            return "LRCLIB вернул данные в неизвестном формате."
        case .ambiguous:
            return "LRCLIB нашёл несколько версий песни с разными метками."
        case .invalidLyrics:
            return "Метки времени LRCLIB не удалось прочитать."
        }
    }
}

enum LyricsAPI {
    private static let session = URLSession(configuration: .ephemeral)

    static func fetch(song: SongKey, album: String? = nil) async throws -> KaraokeDocument {
        try await fetch(song: song, album: album) { request in
            try await LyricsAPI.session.data(for: request)
        }
    }

    static func fetch(
        song: SongKey,
        album: String? = nil,
        transport: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> KaraokeDocument {
        let album = album?.trimmingCharacters(in: .whitespacesAndNewlines)
        let knownAlbum = album.flatMap { value -> String? in
            let name = normalize(value)
            return name.isEmpty || name == "null" ? nil : value
        }
        let identity = [
            URLQueryItem(name: "track_name", value: song.title),
            URLQueryItem(name: "artist_name", value: song.artist)
        ]

        if (1...3600).contains(song.durationSeconds) {
            var signature = identity + [URLQueryItem(name: "duration", value: String(song.durationSeconds))]
            if let knownAlbum {
                signature.append(URLQueryItem(name: "album_name", value: knownAlbum))
            }
            let exact: LyricsRecord? = try await request("get", query: signature, transport: transport)
            if let exact, matches(exact, song: song, album: knownAlbum) {
                if exact.hasLyricsPayload || exact.instrumental { return try resolved(exact) }
                // BUG-010: the version-matching record exists but carries no
                // text. When an album is known the search below stays inside that
                // same album, so it cannot substitute another version. Without a
                // known album a search is version-agnostic and could put a live/
                // remix/compilation text under this track, so report honestly
                // instead of guessing.
                if knownAlbum == nil { return .unavailable }
            }
        }

        let searchQuery = identity + (knownAlbum.map { [URLQueryItem(name: "album_name", value: $0)] } ?? [])
        let records: [LyricsRecord]? = try await request("search", query: searchQuery, transport: transport)
        let candidates = (records ?? []).filter { matches($0, song: song, album: knownAlbum) }
        let duration = Double(song.durationSeconds)
        let ranked = candidates.sorted {
            let left = abs($0.duration - duration)
            let right = abs($1.duration - duration)
            if left != right { return left < right }
            if $0.lyricQuality != $1.lyricQuality { return $0.lyricQuality > $1.lyricQuality }
            return $0.id < $1.id
        }
        guard let best = ranked.first else { return .unavailable }

        let closest = ranked.filter { abs(abs($0.duration - duration) - abs(best.duration - duration)) < 0.01 }
        let albums = Set(closest.compactMap(\.albumName).map(normalize).filter { !$0.isEmpty && $0 != "null" })
        let timings = Set(closest.compactMap(\.syncedLyrics).filter { !$0.isEmpty })
        let wordTimings = Set(closest.compactMap { $0.hasWordSync == true ? $0.lyricsfile : nil })
        if albums.count > 1 && (timings.count > 1 || (timings.isEmpty && wordTimings.count > 1)) {
            throw LyricsRequestError.ambiguous
        }

        if best.hasLyricsPayload || best.instrumental { return try resolved(best) }
        let detailed: LyricsRecord? = try await request("get/\(best.id)", transport: transport)
        guard let detailed else { return .unavailable }
        guard detailed.id == best.id, matches(detailed, song: song, album: knownAlbum) else {
            throw LyricsRequestError.invalidResponse
        }
        return try resolved(detailed)
    }

    private static func resolved(_ record: LyricsRecord) throws -> KaraokeDocument {
        let document = LyricsParser.document(from: record)
        if document.mode == .unavailable && record.hasLyricsPayload {
            throw LyricsRequestError.invalidLyrics
        }
        return document
    }

    private static func matches(_ record: LyricsRecord, song: SongKey, album: String?) -> Bool {
        normalize(record.trackName) == normalize(song.title) &&
            normalize(record.artistName) == normalize(song.artist) &&
            record.duration.isFinite && record.duration > 0 &&
            abs(record.duration - Double(song.durationSeconds)) <= 2 &&
            (album == nil || record.albumName.map(normalize) == album.map(normalize))
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func request<Response: Decodable>(
        _ path: String,
        query: [URLQueryItem] = [],
        transport: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> Response? {
        try Task.checkCancellation()
        var components = URLComponents(string: "https://lrclib.net/api/\(path)")
        if !query.isEmpty {
            components?.queryItems = query
            let encoded = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            components?.percentEncodedQuery = encoded
        }
        guard let url = components?.url else { throw LyricsRequestError.invalidURL }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("+ONE/0.10.1 personal iPad prototype", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw LyricsRequestError.invalidResponse }
        switch http.statusCode {
        case 200:
            do { return try JSONDecoder().decode(Response.self, from: data) }
            catch { throw LyricsRequestError.decode }
        case 404: return nil
        case 429: throw LyricsRequestError.rateLimited
        default: throw LyricsRequestError.http(http.statusCode)
        }
    }
}

private extension LyricsRecord {
    var hasLyricsPayload: Bool {
        [plainLyrics, syncedLyrics, lyricsfile].contains {
            !($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var lyricQuality: Int {
        if hasWordSync == true && !(lyricsfile ?? "").isEmpty { return 3 }
        if !(syncedLyrics ?? "").isEmpty { return 2 }
        if instrumental || !(plainLyrics ?? "").isEmpty { return 1 }
        return 0
    }
}

struct LyricsTranslationPlan: Hashable {
    struct Line: Hashable {
        let id: Int
        let text: String
    }

    let recordID: Int
    let language: String
    let lines: [Line]

    init?(document: KaraokeDocument) {
        guard let recordID = document.recordID else { return nil }
        let originals = document.mode == .plain
            ? document.plainLines.enumerated().map { Line(id: $0.offset, text: $0.element) }
            : document.lines.map { Line(id: $0.id, text: $0.text) }
        let lines = originals.compactMap { line -> Line? in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : Line(id: line.id, text: text)
        }
        guard !lines.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(lines.map(\.text).joined(separator: "\n").prefix(6_000)))
        guard let language = recognizer.dominantLanguage,
              language != .russian, language != .undetermined,
              (recognizer.languageHypotheses(withMaximum: 1)[language] ?? 0) >= 0.60 else { return nil }
        self.recordID = recordID
        self.language = language.rawValue
        self.lines = lines
    }

    func match(_ responses: [(String?, String)]) -> [Int: String] {
        let expected = Set(lines.map(\.id))
        var result: [Int: String] = [:]
        for (identifier, text) in responses {
            guard let identifier, let id = Int(identifier), expected.contains(id) else { continue }
            let translation = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !translation.isEmpty { result[id] = translation }
        }
        return result
    }
}

// MARK: - Lyrics state and session cache

@MainActor
final class KaraokeStore: ObservableObject {

    @Published private(set) var song: SongKey?
    @Published private(set) var album: String?
    @Published private(set) var document: KaraokeDocument? {
        didSet { translationPlan = document.flatMap(LyricsTranslationPlan.init(document:)) }
    }
    @Published private(set) var translationPlan: LyricsTranslationPlan?
    @Published private(set) var isTranslating = false
    @Published private var translations: [LyricsTranslationPlan: [Int: String]] = [:]
    private var translating: Set<LyricsTranslationPlan> = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?

    @Published var offset: Double = 0

    private struct LookupKey: Hashable {
        let song: SongKey
        let album: String?
    }

    private let fetch: @MainActor (SongKey, String?) async throws -> KaraokeDocument
    private let debounceNanoseconds: UInt64
    private var cache: [LookupKey: KaraokeDocument] = [:]
    private var offsets: [SongKey: Double] = [:]
    private var generation = 0
    private var lastRetry = 0
    private var rateLimitedUntil: TimeInterval = 0

    var translatedLines: [Int: String] {
        translationPlan.flatMap { translations[$0] } ?? [:]
    }

    func translate(_ plan: LyricsTranslationPlan, using provider: () async throws -> [Int: String]) async {
        while translating.contains(plan) {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        guard translations[plan] == nil, !Task.isCancelled else { return }
        translating.insert(plan)
        isTranslating = true
        defer {
            translating.remove(plan)
            isTranslating = !translating.isEmpty
        }
        if translations.count >= 16 { translations.removeAll(keepingCapacity: true) }
        do {
            let lines = try await provider()
            try Task.checkCancellation()
            translations[plan] = lines
        } catch {
            if !Task.isCancelled, !(error is CancellationError) { translations[plan] = [:] }
        }
    }

    init(
        debounceNanoseconds: UInt64 = 400_000_000,
        fetch: @escaping @MainActor (SongKey, String?) async throws -> KaraokeDocument = { song, album in
            try await LyricsAPI.fetch(song: song, album: album)
        }
    ) {
        self.debounceNanoseconds = debounceNanoseconds
        self.fetch = fetch
    }

    var diagnostics: String {

        guard let document else {

            return error ??
                (loading
                    ? "LRCLIB: загрузка текста…"
                    : "LRCLIB: ожидание песни")
        }

        let words = document.lines.reduce(0) {
            $0 + $1.words.count
        }

        return """
        Источник: LRCLIB
        ID: \(document.recordID.map { String($0) } ?? "—")
        Режим: \(document.mode.rawValue)
        Строк: \(document.lines.count)
        Словесных меток: \(words)
        Длительность LRCLIB: \(document.matchedDuration.map { String($0) } ?? "—")
        Коррекция: \(String(format: "%+.2f", offset)) сек.
        Кэш: \(cache.count)
        """
    }

    func adjustOffset(_ delta: Double) {

        offset = min(
            5,
            max(-5, offset + delta)
        )

        if let song {
            offsets[song] = offset
        }
    }

    func resetOffset() {

        offset = 0

        if let song {
            offsets[song] = 0
        }
    }

    func load(
        _ newSong: SongKey?,
        album newAlbum: String? = nil,
        retry: Int = 0
    ) async {
        guard !Task.isCancelled else { return }
        generation += 1
        let token = generation
        let bypassCache = retry != lastRetry
        lastRetry = retry

        song = newSong
        album = newAlbum
        document = nil
        error = nil
        loading = false

        offset = newSong.flatMap {
            offsets[$0]
        } ?? 0

        guard let newSong else {
            return
        }

        let key = LookupKey(song: newSong, album: newAlbum)
        if bypassCache {
            cache.removeValue(forKey: key)
        } else if let cached = cache[key] {
            document = cached
            return
        }

        guard ProcessInfo.processInfo.systemUptime >= rateLimitedUntil else {
            error = LyricsRequestError.rateLimited.localizedDescription
            return
        }
        loading = true

        do {

            // Avoid repeated requests while tracks
            // are being switched quickly.

            try await Task.sleep(
                nanoseconds: debounceNanoseconds
            )

            let result = try await fetch(newSong, newAlbum)

            try Task.checkCancellation()

            guard token == generation else {
                return
            }

            if cache.count >= 50 {

                cache.removeAll(
                    keepingCapacity: true
                )
            }

            cache[key] = result
            document = result
            loading = false

        } catch {

            guard token == generation else {
                return
            }

            loading = false

            if Task.isCancelled {
                return
            }

            if (error as? LyricsRequestError) == .rateLimited {
                rateLimitedUntil = ProcessInfo.processInfo.systemUptime + 30
            }
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Karaoke text rendering

struct KaraokeLineView: View {

    enum Emphasis {

        case current
        case adjacent
    }

    let line: KaraokeLine
    let position: Double
    let emphasis: Emphasis
    let accent: Color
    let translation: String?
    let reduceMotion: Bool
    /// The accessibility identifier for this row, or nil when the row is outside
    /// the three-line window and must stay out of the accessibility tree.
    let identifier: String?

    private var isCurrent: Bool {

        emphasis == .current
    }

    private var rendered: Text {

        // Word-level timing is used only when the source actually provides it.

        if isCurrent && !line.words.isEmpty {

            return line.words.reduce(
                Text("")
            ) { text, word in

                text + Text(verbatim: word.text)
                    .foregroundColor(
                        position >= word.start
                            ? accent
                            : Color.white.opacity(0.92)
                    )
            }
        }

        return Text(verbatim: line.text)

            .foregroundColor(
                isCurrent
                    ? accent
                    : Color.white.opacity(0.46)
            )
    }

    private var translationColor: Color {

        Color.white.opacity(
            isCurrent ? 0.74 : 0.4
        )
    }

    var body: some View {

        // The line is rendered once, always at the same base size, and the
        // emphasis is applied with scale and opacity. Because the layout size
        // does not depend on the emphasis, the vertical scroll stays smooth and
        // the current line grows into place instead of jumping.
        VStack(spacing: 6) {
            Group {
                if line.text.isEmpty {

                    Text("• • •")
                        .foregroundStyle(
                            isCurrent
                                ? accent
                                : Color.white.opacity(0.2)
                        )

                } else {
                    rendered
                }
            }
            .font(
                .system(
                    size: 34,
                    weight: isCurrent ? .bold : .medium
                )
            )
            .lineSpacing(5)
            .lineLimit(3)
            .minimumScaleFactor(0.45)
            .shadow(
                color: isCurrent
                    ? accent.opacity(0.32)
                    : .clear,
                radius: isCurrent ? 10 : 0
            )
            .accessibilityIdentifier(
                identifier ?? "karaoke.offscreen"
            )
            .accessibilityHidden(identifier == nil)

            // Translation sits under the original, smaller and lighter,
            // with extra spacing so the reading order stays obvious.

            if let translation, !translation.isEmpty {
                Text(verbatim: translation)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(translationColor)
                    .lineLimit(2)
                    .minimumScaleFactor(0.5)
                    .padding(.top, 2)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
        .scaleEffect(isCurrent ? 1.2 : 0.8)
        .opacity(isCurrent ? 1 : 0.5)
        .animation(
            reduceMotion
                ? nil
                : .easeInOut(duration: 0.36),
            value: emphasis
        )
    }
}

/// Karaoke shows a moving three-line window: the whole lyric is one vertical
/// filmstrip, translated so that the current line sits in the centre, the
/// previous line has just scrolled up and out and the next line is arriving
/// from below. All rows keep their identity, so the movement is continuous
/// instead of a cross-fade between three fixed slots.
struct SyncedLyricsView: View {

    let document: KaraokeDocument
    let position: Double
    let accent: Color
    let translations: [Int: String]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Every row is the same height so the strip can be translated by whole
    /// rows without measuring text. Long lines stay inside the row thanks to
    /// the line limit and scale factor.
    private static let rowHeight: CGFloat = 140

    /// The row in the centre. `nil` before the first line starts: the first
    /// line is then shown one row below, so the singer can prepare.
    private var activeIndex: Int {
        Self.activeIndex(in: document, at: position)
    }

    /// The centre row for a given position, shared with the tests. Before the
    /// first line it is `-1`, so the strip shows the first line one row down.
    static func activeIndex(in document: KaraokeDocument, at position: Double) -> Int {
        document.lines.lastIndex { $0.start <= position } ?? -1
    }

    var body: some View {

        let index = activeIndex

        GeometryReader { geo in
            let centerOffset = (geo.size.height - Self.rowHeight) / 2
            // Offset is kept on the rendered block itself; a negative `index`
            // (before the first line) simply pushes the strip down by one row.
            VStack(spacing: 0) {
                ForEach(Array(document.lines.enumerated()), id: \.element.id) { offset, line in
                    row(offset, line: line, index: index)
                        .frame(height: Self.rowHeight)
                }
            }
            .frame(width: geo.size.width, alignment: .center)
            // The strip scrolls by exactly one row per line change, so the
            // movement is continuous and each row keeps its identity. Only the
            // neighbouring rows are exposed to accessibility, so a long song
            // never becomes a wall of text for VoiceOver.
            .offset(y: centerOffset - Self.rowHeight * CGFloat(index))
            .animation(
                reduceMotion
                    ? nil
                    : .easeInOut(duration: 0.36),
                value: index
            )
        }
        .clipped()

        // Soft fade at the top and bottom edges, so the line that leaves and
        // the line that arrives dissolve instead of popping.
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.16),
                    .init(color: .black, location: 0.84),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    @ViewBuilder
    private func row(_ offset: Int, line: KaraokeLine, index: Int) -> some View {
        let distance = abs(offset - index)
        KaraokeLineView(
            line: line,
            position: position,
            emphasis: offset == index ? .current : .adjacent,
            accent: accent,
            translation: translations[line.id],
            reduceMotion: reduceMotion,
            identifier: distance > 1
                ? nil
                : (offset == index ? "karaoke.activeLine" : "karaoke.line.\(line.id)")
        )
        .opacity(distance > 1 ? 0 : 1)
    }
}

private struct KaraokeTranslationTask: ViewModifier {
    @ObservedObject var store: KaraokeStore

    @ViewBuilder
    func body(content: Content) -> some View {
        #if targetEnvironment(simulator)
        content
        #else
        if #available(iOS 18.0, *), let plan = store.translationPlan {
            let source = Locale.Language(identifier: plan.language)
            let target = Locale.Language(identifier: "ru")
            content.translationTask(source: source, target: target) { session in
                await store.translate(plan) {
                    let availability = await LanguageAvailability().status(from: source, to: target)
                    guard availability != .unsupported else { return [:] }
                    let requests = plan.lines.map {
                        TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.id))
                    }
                    let responses = try await session.translations(from: requests)
                    return plan.match(responses.map { ($0.clientIdentifier, $0.targetText) })
                }
            }
            .id(plan)
        } else {
            content
        }
        #endif
    }
}

private struct PlainLyricsView: View {

    let document: KaraokeDocument
    let translations: [Int: String]
    let translatePending: Bool
    @State private var page = 0

    var body: some View {

        VStack(spacing: 10) {

            // Plain text has no timing. Label it explicitly so nobody
            // expects line highlighting.

            Text("Текст без синхронизации")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 12)

            if translatePending {
                HStack(spacing: 8) {
                    ProgressView().tint(.secondary)
                    Text("Переводим…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            let lines = document.plainLines
            let start = min(page, max(0, lines.count - 1))
            ScrollView {
                VStack(spacing: 16) {
                    ForEach(start..<min(start + 3, lines.count), id: \.self) { index in
                        Text(verbatim: lines[index]).font(.system(size: 28))
                        if let translation = translations[index], !translation.isEmpty {
                            Text(verbatim: translation).font(.system(size: 17)).foregroundStyle(.secondary)
                        }
                    }
                }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
            }
            HStack {
                Button("Назад") { page = max(0, start - 3) }.disabled(start == 0)
                Button("Далее") { page = start + 3 }.disabled(start + 3 >= lines.count)
            }.buttonStyle(.bordered)
            .onChange(of: lines) { _, _ in page = 0 }
        }
    }
}

// MARK: - Main interface

enum OneScreen: String, CaseIterable {

    case music = "Музыка"
    case karaoke = "Караоке"
    case entertainment = "Развлечения"

    var icon: String {

        switch self {

        case .music:
            return "music.note"
        case .entertainment:
            return "party.popper"

        case .karaoke:
            return "mic.fill"
        }
    }
}

/// Typed operations shared by the manual UI and the future AI host.
/// The host never runs raw JavaScript; every intent maps to one of these.
enum MusicCommand {
    case search(String)
    case play(CatalogTrack)
    case enqueue(CatalogTrack)
    case playReference(YandexTrackReference)
    case removeQueueItem(YandexTrackReference)
    case moveQueueItem(from: Int, to: Int)
    case pause, resume, next, previous
    case seekTo(Double)
    case setTrackPreference(liked: Bool)
    case screen(OneScreen)
    case like
    case dislike
    case status
    // Smart Music Flow. The future AI host reuses the same typed commands.
    case startFlow
    case stopFlow
    case setFlowPreferences(liked: Bool)
    case flowStatus
    // Build 31 (P0): the real Yandex wave. Exactly one source owns the next
    // track in each mode; these commands switch that owner explicitly.
    case waveByTrack
    case wavePersonal
    case waveCompany
    /// P1: an era wave ("музыка 90-х"). The argument is the person's own words.
    case waveEra(String)
    case leaveWave
    /// P1: one deferred manual order — "Играть следующим".
    case enqueueNext(CatalogTrack)
}

enum MusicCommandResult {
    case accepted, searching, unavailable
    /// A command was accepted but its real outcome is not confirmed yet.
    case pending
    case status(track: SongKey?, playing: Bool, queue: [YandexTrackReference])
    case flow(SmartFlowStatus)
}

/// An honest snapshot of the continuous-playback session for diagnostics and
/// the future AI host. A selected track is never called "playing" here.
struct SmartFlowStatus: Equatable {
    var state: String
    var currentOrigin: String
    var manualQueued: Int
    var reserve: Int
    var refill: String
    var lastReason: String
    var lastConfirmed: Bool
    var stopReason: String
    var errorCategory: String

    static let idle = SmartFlowStatus(
        state: "idle", currentOrigin: "—", manualQueued: 0, reserve: 0,
        refill: "idle", lastReason: "not-started", lastConfirmed: false,
        stopReason: "none", errorCategory: "none"
    )
}

/// A bounded local playback log: which tracks actually played and in what
/// order. It is used only to avoid repeats; nothing here is uploaded.
struct PlaybackLog: Codable {
    /// Stored as share links so the log stays plain, Codable and portable.
    private(set) var recentLinks: [String] = []

    static let limit = 30

    var recent: [YandexTrackReference] {
        recentLinks.compactMap(YandexTrackReference.init)
    }

    mutating func record(_ track: YandexTrackReference) {
        recentLinks.removeAll { $0 == track.shareLink }
        recentLinks.append(track.shareLink)
        if recentLinks.count > Self.limit {
            recentLinks.removeFirst(recentLinks.count - Self.limit)
        }
    }

    /// The most recent distinct artists, newest first.
    var recentArtists: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for track in recent.reversed() {
            let artist = MusicPreferences.shared.artist(for: track)
            guard !artist.isEmpty, seen.insert(artist).inserted else { continue }
            result.append(artist)
        }
        return result
    }
}

@MainActor
protocol MusicCommandHandling {
    @discardableResult func perform(_ command: MusicCommand) -> MusicCommandResult
}

private struct SystemVolumeControl: UIViewRepresentable {
    let tint: Color

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.showsRouteButton = false
        view.accessibilityLabel = "Системная громкость"
        let color = UIColor(tint)
        view.tintColor = color
        let thumb = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { context in
            context.cgContext.setFillColor(color.cgColor)
            context.cgContext.fillEllipse(in: CGRect(x: 2, y: 2, width: 20, height: 20))
        }.withRenderingMode(.alwaysOriginal)
        func track(_ fill: UIColor) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 7, height: 6)).image { context in
                context.cgContext.setFillColor(fill.cgColor)
                UIBezierPath(roundedRect: CGRect(x: 0, y: 1, width: 7, height: 4), cornerRadius: 2).fill()
            }.withRenderingMode(.alwaysOriginal)
                .resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 3, bottom: 0, right: 3), resizingMode: .stretch)
        }
        view.setVolumeThumbImage(thumb, for: .normal)
        view.setMinimumVolumeSliderImage(track(color), for: .normal)
        view.setMaximumVolumeSliderImage(track(color.withAlphaComponent(0.25)), for: .normal)
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MPVolumeView, context: Context) -> CGSize? {
        CGSize(width: min(220, max(0, proposal.width ?? 220)), height: 36)
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {}
}

private enum MusicPanel {
    case settings, queue
}
@MainActor
struct ContentView: View, MusicCommandHandling {

    @StateObject private var test =
        OneMusicLoginTest()

    @StateObject private var karaoke: KaraokeStore
    @StateObject private var voice: VoiceSessionCoordinator
    @State private var diagnosticConditions: DiagnosticTimeline.Conditions = .near
    @State private var diagnosticDocument: DiagnosticDocument?
    @State private var diagnosticFilename = "PLUSONE_Diagnostics"
    @State private var exportingDiagnostics = false
    @State private var diagnosticExportFailed = false
    @State private var diagnosticLaunchTime: Double?
    @State private var launchDeadline: Double?
    private func armLaunchBudget(_ deadline: Double) {
        launchDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime)) {
            guard launchDeadline == deadline, flow.intent != nil else { return }
            flow.cancelPlayback()
            cancelFlowSearch()
            flowErrorCategory = "timeout"
            flowReason = "catalog-timeout"
        }
    }
    @State private var entertainment = EntertainmentEngine()
    @AppStorage("plusone.games.finished") private var gamesFinished = 0
    @State private var voiceRouter = VoiceCommandBridge()
    @ObservedObject private var preferences = MusicPreferences.shared
    @State private var voicePause: VoiceMusicPause?
    @State private var duckingTurn: UUID?
    @State private var duckingLease: Int?
    @State private var duckingVerified = false
    @State private var lastDuckingEvent = ""
    @AppStorage("plusone.experimentalMusicDucking") private var experimentalMusicDucking = true
    @AppStorage("plusone.persistentAudioSession") private var persistentAudioSession = true
    /// P1: the music level held during a voice interaction — 5% of the person's
    /// own chosen music volume. The quiz keeps its own 10% (QuizLevel.target).
    private let musicDuckingPercent = 5
    @State private var skipDislikedAfterVoice = false
    @State private var voiceRecovering = false
    @State private var voiceRecoveryOwner: UUID?
    @State private var recoveryNotice: String?
    @State private var transportRevision = 0
    @Environment(\.scenePhase) private var scenePhase
    @State private var allowNetworkRecognition = UserDefaults.standard.bool(forKey: "plusone.voice.networkConsent")
    /// Build 31 (P2): how the microphone is processed. The stored choice is read
    /// at launch and applied to the single input node each time capture starts.
    @State private var microphoneProcessing = MicrophoneProcessing.restore()
    /// BUG-003: while +ONE is the active foreground scene the screen must not
    /// fall asleep in the middle of a song, quiz or karaoke round. The system
    /// default is restored as soon as the scene leaves the foreground, and the
    /// manual hardware lock button always still locks the screen.
    @State private var idleTimerDisabled = false

    init() {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--voice-mock") {
            let endpoint = ProcessInfo.processInfo.arguments.contains("--voice-hold")
                ? VoiceEndpoint(noSpeech: 30, maximum: 30) : VoiceEndpoint()
            _voice = StateObject(wrappedValue: VoiceSessionCoordinator(
                speech: MockSpeechRecognitionService.scriptedFromLaunchArguments(),
                synthesis: MockSpeechSynthesisService(),
                audioSession: MockVoiceAudioSession(), endpoint: endpoint))
        } else {
            _voice = StateObject(wrappedValue: VoiceSessionCoordinator.live(
                allowsNetworkRecognition: { UserDefaults.standard.bool(forKey: "plusone.voice.networkConsent") },
                processing: { MicrophoneProcessing.restore() }))
        }
        #else
        _voice = StateObject(wrappedValue: VoiceSessionCoordinator.live(
            allowsNetworkRecognition: { UserDefaults.standard.bool(forKey: "plusone.voice.networkConsent") },
            policy: .silentSuccess,
            processing: { MicrophoneProcessing.restore() }))
        #endif
        _wakeWord = StateObject(wrappedValue: WakeWordDiagnosticStore(service: WakeWordDiagnosticStore.makeService()))
        #if DEBUG && targetEnvironment(simulator)
        if OneMusicLoginTest.usesMockPlayback {
            _karaoke = StateObject(wrappedValue: OneMusicLoginTest.makeMockKaraoke())
            return
        }
        #endif
        _karaoke = StateObject(wrappedValue: KaraokeStore())
    }

    @State private var screen: OneScreen = .music
    @State private var showDiagnostics = false
    @State private var retryLyrics = 0
    @AppStorage("plusone.musicQueue.v1") private var queueLinks = ""
    @State private var musicPanel: MusicPanel = .settings
    @State private var showsMusicPanel = false
    @State private var queueInput = ""
    @State private var queueNavigation = QueueNavigation()
    @State private var knownCatalog = KnownMusicCatalog()

    /// Build 31 (P0): the active real Yandex wave. When set, exactly one source
    /// (Yandex Music) chooses the next track and every local selection path is
    /// suspended. `nil` means the familiar local mode, which is never removed.
    @AppStorage("music.experimentalWave") private var experimentalWave = false
    @State private var stableReason = "default"
    @State private var wave: WaveSession?
    @State private var waveStartState = "idle"
    @State private var positionAnchor: Double?
    @State private var anchorMedia: Int?
    @State private var waveDocument: String?
    @State private var waveSeedTitle: String?
    @State private var waveSeedArtist: String?
    @State private var waveGeneration = 0
    @State private var waveTrace: [WaveTrace] = []
    /// Set for a few seconds after +ONE itself issues a wave transport command,
    /// so a following transition is attributed to the app rather than to Yandex.
    @State private var waveAppCommandAt: Double?
    /// P1: the single deferred manual order ("Играть следующим"). While set it
    /// neither interrupts the current song nor changes the wave's direction; it
    /// starts once on the next natural end or skip, then the wave is restored.
    @State private var deferredOrder: DeferredOrder?
    /// P1: the full-page address the active wave was started on, so a deferred
    /// order can restore exactly that wave afterwards. Internal only — never
    /// logged (diagnostics keep only the anonymized seed label).
    @State private var waveStartURL = "https://music.yandex.ru/"
    /// P0.1: the ordered guest tastes backing the company wave, and how many
    /// songs have naturally completed since it started. The wave rotates its
    /// seed after every two completions. Both are plain strings; no guest
    /// identity or profile data is stored here.
    @State private var companyWaveTastes: [String] = []
    @State private var companyWaveCompletions = 0

    @StateObject private var search = CatalogSearch()
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @State private var showSearchPreview = false
    /// UX-003: the debounce task behind search-as-you-type. It is replaced on
    /// every keystroke, so only the last pause triggers a real search.
    @State private var searchDebounce: Task<Void, Never>?
    /// UX-003: the last query an automatic search already ran, so a repeat pause
    /// over the same text does not re-issue the same navigation.
    @State private var lastAutomaticSearch = ""
    @StateObject private var wakeWord: WakeWordDiagnosticStore
    @StateObject private var aiSettings = AISettings()
    @State private var aiKeyDraft = ""
    @State private var showAIKey = false
    @State private var modelFilter = ""
    @AppStorage("plusone.voice.followUpSeconds") private var followUpSeconds = 10
    @AppStorage(SpeechSynthesisService.voiceKey) private var selectedVoice = ""
    @AppStorage(SpeechSynthesisService.rateKey) private var speechRate = 1.0
    @AppStorage(SpeechSynthesisService.pitchKey) private var speechPitch = 1.0
    @AppStorage(SpeechSynthesisFactory.localEnabledKey) private var localTTSEnabled = true
    @State private var hostProactive = false
    @State private var roster = EveningRoster.restore()
    @State private var guestsOpen = false
    @State private var expandedReply = false
    @State private var headerWidth: CGFloat = 0
    @State private var gamesStarted = 0
    @State private var gamesEnded = 0
    @State private var historyOpen = false
    @State private var reaction = "welcome"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showPartyConsent = false
    @State private var showModelProbeConsent = false
    @State private var queueEndDecision = "—"
    @AppStorage("plusone.queueMeta.v1") private var queueMetaJSON = ""

    // Smart Music Flow state.
    @State private var flow = SmartFlow()
    @State private var autoReserve: [QueueItem] = []
    @State private var activeMusicTheme: MusicSelection?
    @State private var themeRefill = ThemeRefill()
    @State private var themeTask: Task<Void, Never>?
    @State private var themeOwner = UUID()
    @State private var artistStartPending = false
    @State private var spokenCatalogRows: [CatalogTrack] = []
    @State private var trackSeed: CatalogTrack?
    @State private var preparingSelection = false
    @State private var flowReason = "not-started"
    @State private var lastConfirmedStart = false
    @State private var stopReason = "none"
    @State private var flowErrorCategory = "none"
    @State private var flowAttemptLog: [String] = []
    @State private var reserveFilterSummary = ""
    @State private var recentContentReview: [String] = []
    @State private var failedAutomaticTracks: Set<YandexTrackReference> = []
    @State private var launchIntent: SmartFlow.Intent?
    @State private var trackEnded = false
    @State private var currentOrigin: QueueOrigin = .manual
    @State private var manualPlayCount = 0
    @AppStorage("plusone.playbackLog.v1") private var playbackLogJSON = ""

    private struct LyricsTaskKey: Hashable {

        let song: SongKey?
        let album: String?
        let retry: Int
    }

    private let tick = Timer.publish(
        every: 1,
        on: .main,
        in: .common
    ).autoconnect()

    private let amber = OneDesign.Palette.accent
    private let wine = OneDesign.Palette.background
    private var companyArtists: Set<String> {
        let liked = roster.guests.isEmpty || roster.guests.contains(where: \.memory) ? preferences.favoriteArtists : []
        return liked.union(roster.artists(\.artists)).subtracting(roster.artists(\.excluded))
    }

    /// BUG-005: a bounded, per-guest "name: tastes" line so the model and the
    /// automatic flow both see every active guest's taste, not only the first.
    private var guestTasteLines: [String] {
        roster.guests.prefix(6).compactMap { guest in
            let taste = guest.artists.trimmingCharacters(in: .whitespacesAndNewlines)
            return taste.isEmpty ? nil : "\(guest.name): \(taste.prefix(120))"
        }
    }

    private var currentSong: SongKey? {

        test.snapshot?.songKey
    }

    private var preferenceTrack: YandexTrackReference? { test.preferenceTrack }

    private var currentPreference: TrackPreference {
        guard let song = currentSong else { return .neutral }
        return preferences.preference(track: preferenceTrack, song: song, legacyLiked: test.liked)
    }

    private func updateLike(_ liked: Bool) -> Bool {
        guard let song = currentSong else { return false }
        if liked { preferences.clearExclusion(track: preferenceTrack, song: song) }
        if let track = preferenceTrack {
            preferences.remember(track, title: song.title, artist: song.artist)
            preferences.setFavorite(track, liked: liked)
        }
        if liked != test.liked { test.toggleLike() }
        return true
    }

    private func setCurrentDislike() -> Bool {
        guard let song = currentSong else { return false }
        if currentPreference == .disliked { return true }
        let wasPlaying = test.isPlaying
        preferences.setDisliked(track: preferenceTrack, song: song)
        if test.liked { test.toggleLike() }
        pruneExcludedReserve()
        if wasPlaying { _ = perform(.next) }
        else if let pause = voicePause, pause.matches(voicePlaybackEvidence, transport: transportRevision) {
            skipDislikedAfterVoice = true
        }
        return true
    }

    private func pruneExcludedReserve() {
        let excluded = roster.artists(\.excluded)
        autoReserve.removeAll {
            excluded.contains(MusicRecommender.normalize($0.artist ?? preferences.artist(for: $0.track))) ||
            preferences.isExcluded($0.track, title: $0.title, artist: $0.artist) ||
                !CatalogContent.classify(type: $0.catalogType, title: $0.title, artist: $0.artist).kind.isAllowed
        }
    }

    private var currentAlbum: String? { test.snapshot?.album }

    private var lyricsTaskKey: LyricsTaskKey {
        LyricsTaskKey(song: currentSong, album: currentAlbum, retry: retryLyrics)
    }

    private var musicQueue: MusicQueue { MusicQueue(links: queueLinks) }

    private var queueMetadata: [String: QueueMetadata] {

        guard let data = queueMetaJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: QueueMetadata].self, from: data) else {
            return [:]
        }

        return decoded
    }

    private func setQueueMetadata(_ track: YandexTrackReference, title: String, artist: String) {

        var map = queueMetadata
        map["\(track.albumID):\(track.trackID)"] = QueueMetadata(title: title, artist: artist)

        if let data = try? JSONEncoder().encode(map) {
            queueMetaJSON = String(decoding: data, as: UTF8.self)
        }
    }

    private func metadata(for track: YandexTrackReference) -> QueueMetadata? {
        queueMetadata["\(track.albumID):\(track.trackID)"]
    }

    private func editQueue(_ update: (inout MusicQueue) -> Void) {
        var queue = musicQueue
        update(&queue)
        queueLinks = queue.links
    }

    // MARK: - Smart Music Flow

    private var playbackLog: PlaybackLog {
        guard let data = playbackLogJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(PlaybackLog.self, from: data) else {
            return PlaybackLog()
        }
        return decoded
    }

    private func recordPlayed(_ track: YandexTrackReference) {
        var log = playbackLog
        log.record(track)
        if let data = try? JSONEncoder().encode(log) {
            playbackLogJSON = String(decoding: data, as: UTF8.self)
        }
    }

    private var excludedReferences: Set<YandexTrackReference> {
        var set = Set(musicQueue.tracks)
        set.formUnion(autoReserve.map(\.track))
        set.formUnion(playbackLog.recent)
        set.formUnion(failedAutomaticTracks)
        if let pending = queueNavigation.pending { set.insert(pending) }
        if let current = queueNavigation.current { set.insert(current) }
        // The currently playing song must never be offered again, even if it is
        // only known through the confirmed track id.
        if let currentTrack = test.confirmedWidgetTrack { set.insert(currentTrack) }
        return set
    }

    private func openAutoTrack(_ track: YandexTrackReference) {
        currentOrigin = .automatic
        openQueueTrack(track)
    }

    private func buildReserve(from candidates: [CatalogTrack], target: Int = SmartFlow.reserveTarget) -> Int {
        let spoken = CatalogContent.spokenSeries(in: candidates)
        autoReserve.removeAll { spoken.contains($0.track.trackID) }
        pruneExcludedReserve()
        let queryArtist = activeMusicTheme?.kind == .artist ? activeMusicTheme?.label :
            (activeMusicTheme == nil ? flow.queryDetail?.artist : nil)
        var counts: [CatalogContent: Int] = [:]
        var heuristic = 0
        let music = candidates.filter { candidate in
            let content = spoken.contains(candidate.trackID) ? (kind: CatalogContent.other, source: "serial-speech") : candidate.automaticContent
            counts[content.kind, default: 0] += 1
            if content.source == "heuristic" { heuristic += 1 }
            return content.kind.isAllowed
        }
        let excluded = roster.artists(\.excluded)
        let allowed = music.filter { candidate in
            guard !excluded.contains(MusicRecommender.normalize(candidate.artist)) else { return false }
            guard let track = candidate.reference else { return false }
            return !preferences.isExcluded(track, title: candidate.title, artist: candidate.artist)
        }
        let artistMismatch = allowed.filter { candidate in
            queryArtist.map { !candidate.matchesArtist($0) } ?? false
        }.count
        let blocked = Set(excludedReferences.map(\.trackID))
        let duplicateOrRecent = allowed.filter { blocked.contains($0.trackID) }.count
        let unavailable = allowed.filter {
            !blocked.contains($0.trackID) && !MusicRecommender.isLikelyVocalOriginal($0.title)
        }.count
        let leadArtists = autoReserve.reversed().map { preferences.artist(for: $0.track) }.filter { !$0.isEmpty }
        let picks = MusicRecommender.recommend(
            from: allowed,
            excluding: excludedReferences,
            recentArtists: leadArtists + playbackLog.recentArtists,
            favoriteArtists: companyArtists,
            limit: target - autoReserve.count,
            queryArtist: queryArtist,
            dislikedIDs: preferences.dislikedIDs,
            guestArtists: roster.artists(\.artists)
        )
        let picked = Set(picks.map(\.trackID))
        let eligible = Set(allowed.map(\.trackID))
        recentContentReview = Array(candidates.prefix(40)).map { candidate in
            let content = spoken.contains(candidate.trackID) ? (kind: CatalogContent.other, source: "serial-speech") : candidate.automaticContent
            let decision = picked.contains(candidate.trackID) ? "reserve"
                : (!content.kind.isAllowed ? "non-music" : (eligible.contains(candidate.trackID) ? "not-ranked" : "excluded"))
            return "trackID=\(candidate.trackID) type=\(content.kind.rawValue) source=\(content.source) decision=\(decision) title=\(candidate.title.prefix(96)) artist=\(candidate.artist.prefix(96))"
        }
        reserveFilterSummary = [
            "rejectedNonMusic=\(candidates.count - music.count)",
            "rejectedAudiobook=\(counts[.audiobook, default: 0])",
            "rejectedPodcast=\(counts[.podcast, default: 0])",
            "rejectedLecture=\(counts[.lecture, default: 0])",
            "rejectedOtherContent=\(counts[.other, default: 0])",
            "heuristic=\(heuristic) unknownContentType=\(counts[.unknown, default: 0])",
            "disliked=\(music.count - allowed.count) artistMismatch=\(artistMismatch) queued/recent/failed=\(duplicateOrRecent) version=\(unavailable)",
        ].joined(separator: " ")
        guard !picks.isEmpty else { return 0 }
        var reserve = autoReserve
        for pick in picks where pick.reference != nil {
            let track = pick.reference!
            setQueueMetadata(track, title: pick.title, artist: pick.artist)
            MusicPreferences.shared.remember(track, title: pick.title, artist: pick.artist)
            reserve.append(QueueItem(track: track, origin: .automatic, title: pick.title, artist: pick.artist,
                                     catalogType: pick.catalogType))
        }
        autoReserve = reserve
        return picks.count
    }

    // MARK: - Real Yandex wave (Build 31, P0)

    private func diagnosticWaveKind(_ event: WaveTrace.Event) -> DiagnosticTimeline.Kind? {
        switch event {
        case .requested: return .waveRequested
        case .seedConfirmed: return .waveSeedConfirmed
        case .transition: return .waveTransition
        case .sourceConfirmed: return .waveSourceConfirmed
        case .localLaunchBlocked: return .waveLocalLaunchBlocked
        case .stopped: return .waveStopped
        case .deferredPlaced: return .waveDeferredPlaced
        case .deferredStarted: return .waveDeferredStarted
        case .deferredReturned: return .waveDeferredReturned
        case .stale: return nil
        }
    }

    private func recordWave(_ event: WaveTrace.Event, by: String = "system",
                            reason: String? = nil, confirmed: NextTrackOwner? = nil) {
        guard let wave else { return }
        if let kind = diagnosticWaveKind(event) { voice.diagnosticTimeline.record(kind) }
        let row = WaveTrace(event: event, requested: wave.owner.rawValue,
                            confirmed: confirmed?.rawValue ?? (wave.evidence == .sourceConfirmed ? wave.owner.rawValue : "unconfirmed"),
                            generation: wave.generation, startedBy: wave.initiator, by: by,
                            evidence: wave.evidence.rawValue, seedLabel: wave.seedLabel,
                            sourceLabel: wave.sourceLabel, localLaunches: wave.localLaunches,
                            reason: reason, at: ProcessInfo.processInfo.systemUptime)
        if waveTrace.count == 48 { waveTrace.removeFirst() }
        waveTrace.append(row)
    }

    /// Start a real Yandex-owned wave. From here exactly one source chooses the
    /// next track: every local selection path is cancelled and stays suspended.
    private func enterYandexWave(_ owner: NextTrackOwner, initiator: String,
                                 seed: CatalogTrack? = nil, seedLabel: String? = nil,
                                 startURL: String? = nil, keepPage: Bool = false) {
        guard experimentalWave, owner.isYandex else { return }
        waveStartState = keepPage ? "existing-player" : "requested"
        waveSeedTitle = seed?.title ?? (owner == .yandexTrack ? currentSong?.title : nil)
        waveSeedArtist = seed?.artist ?? (owner == .yandexTrack ? currentSong?.artist : nil)
        positionAnchor = nil
        anchorMedia = nil
        waveDocument = nil
        // A new wave is a new direction, so any deferred order is dropped.
        cancelDeferredOrder()
        waveGeneration += 1
        if owner != .yandexCompany {
            companyWaveTastes = []
            companyWaveCompletions = 0
        }
        flow.cancelPlayback()
        cancelFlowSearch()
        autoReserve.removeAll()
        failedAutomaticTracks.removeAll()
        activeMusicTheme = nil
        trackSeed = nil
        themeRefill = ThemeRefill()
        queueNavigation.cancelPending()
        flowReason = "yandex-wave"
        stopReason = "none"
        flowErrorCategory = "none"
        launchIntent = nil
        launchDeadline = nil
        waveAppCommandAt = nil
        let label = seedLabel
            ?? seed.map { "\($0.artist) — \($0.title)" }
            ?? currentSong.map { "\($0.artist) — \($0.title)" } ?? "—"
        wave = WaveSession(owner: owner, generation: waveGeneration, initiator: initiator,
                           seedLabel: label, startedAt: ProcessInfo.processInfo.systemUptime)
        recordWave(.requested, by: initiator, reason: "enter")
        // The effective seed address is remembered even when the page is kept,
        // so a deferred order can restore this exact wave afterwards.
        let address = startURL
            ?? seed.map { "https://music.yandex.ru/album/\($0.albumID)/track/\($0.trackID)" }
            ?? "https://music.yandex.ru/"
        waveStartURL = address
        if !keepPage {
            test.openFullPage(address)
        } else { test.showOriginal = false }
        showsMusicPanel = false
    }

    /// Return to the familiar local mode. The local queue/search/refill is
    /// re-armed only by the person's explicit command, never automatically.
    private func leaveYandexWave(reason: String) {
        guard wave != nil else { return }
        recordWave(.stopped, by: "app", reason: reason)
        self.wave = nil
        waveStartState = "idle"
        test.showOriginal = false
        waveAppCommandAt = nil
        companyWaveTastes = []
        companyWaveCompletions = 0
        flow.reset()
        flow.reopen()
        flowReason = "wave-exit"
        flowErrorCategory = "none"
        stopReason = "none"
    }

    /// "Следующий"/"Пропусти" inside an active wave is a transport command on
    /// the same owner — it never creates a new wave. P1: if a deferred order is
    /// waiting, an explicit skip starts it instead of moving the wave on.
    @discardableResult
    private func advanceWave(previous: Bool = false) -> Bool {
        guard let wave, wave.isYandex else { return false }
        if !previous, launchDeferredOrderIfPossible() { return true }
        guard test.control(previous ? "previoustrack" : "nexttrack") else { return false }
        waveAppCommandAt = ProcessInfo.processInfo.systemUptime
        recordWave(.transition, by: "app", reason: previous ? "app-previous" : "app-next")
        return true
    }

    /// Observe the page's own playback and advance the evidence chain. Called on
    /// every snapshot and on a confirmed natural end.
    private func observeWave(_ sample: MusicSnapshot?) {
        guard var session = wave, session.isYandex, let sample,
              sample.pageMode == "page", test.isFullPage, let document = sample.documentID,
              stopReason != "pause", stopReason != "stopped" else { return }
        if waveStartState == "requested" || waveStartState == "play-requested" {
            if ProcessInfo.processInfo.systemUptime - session.startedAt > 8 {
                waveStartState = "needs-confirmation"
            }
        }
        if waveDocument != document || anchorMedia != sample.mediaIdentity {
            waveDocument = document
            anchorMedia = sample.mediaIdentity
            positionAnchor = sample.mediaSeconds
        }
        // A generic play handler can resume an unrelated prior song. Dispatch
        // once, only on a matching seed. Never infer radio from a Next button.
        if waveStartState == "requested", sample.actions.contains("play"),
           let title = waveSeedTitle, let artist = waveSeedArtist,
           sample.track == title, sample.artist == artist, sample.mediaPaused != false,
           !test.isPlaying, !test.busy, test.ready {
            waveStartState = "play-requested"
            test.requestWavePlay(document: document, title: title, artist: artist)
        }
        if let failure = sample.mediaPlayOutcome, ["wave-rejected", "NotAllowedError", "NotSupportedError", "AbortError"].contains(failure) {
            waveStartState = failure
        }
        guard sample.songKey != nil, sample.mediaIdentity != nil, sample.mediaPaused == false,
              sample.mediaSeeking != true, sample.mediaEnded == false,
              let position = sample.mediaSeconds, let anchor = positionAnchor,
              position > anchor + 0.25 else { return }
        waveStartState = sample.mediaVolume == 0 || sample.mediaMuted == true ? "level-blocked" : "position-moving"
        if session.evidence == .requested {
            session.evidence = .positionMoving
            wave = session
            recordWave(.seedConfirmed, by: "yandex", reason: "position-moving")
        }
    }

    /// A natural end was confirmed while a Yandex wave is active. The web player
    /// owns the next track: +ONE must not launch a local one. It only records
    /// the transition; the fresh track confirms it by position + metadata.
    private func noteWaveNaturalEnd() {
        guard var session = wave, session.isYandex else { return }
        let recentApp = waveAppCommandAt.map { ProcessInfo.processInfo.systemUptime - $0 < 15 } ?? false
        positionAnchor = nil
        anchorMedia = nil
        session.confirmedTransitions += 1
        if session.evidence != .sourceConfirmed { session.evidence = .transition }
        wave = session
        recordWave(.transition, by: recentApp ? "app" : "yandex",
                   reason: recentApp ? "app-command-end" : "yandex-natural-end")
        // P0.1: only a genuine natural end counts toward the company rotation.
        if session.owner == .yandexCompany, !recentApp {
            companyWaveCompletions += 1
            rotateCompanyWaveIfNeeded()
        }
    }

    private func noteWaveLocalLaunchBlocked(_ reason: String) {
        guard let session = wave, session.isYandex else { return }
        recordWave(.localLaunchBlocked, by: "system", reason: reason)
    }

    /// Defensive: a real local launch happened while a Yandex wave is active.
    /// This must never occur; if it does, the counter records it so the
    /// regression is visible in diagnostics instead of being silent.
    private func noteWaveLocalLaunch(_ track: YandexTrackReference) {
        guard var session = wave, session.isYandex else { return }
        session.localLaunches += 1
        wave = session
        recordWave(.localLaunchBlocked, by: "app", reason: "local-launch")
    }

    private func useStableMode(reason: String) {
        experimentalWave = false
        stableReason = reason
        search.cancelAutomatic()
        cancelDeferredOrder()
        if wave != nil {
            let paused = stopReason == "pause" || stopReason == "stopped"
            test.stopWavePage()
            leaveYandexWave(reason: reason)
            stopReason = paused ? "pause" : "stopped"
        }
    }

    private func localSelection(era: String? = nil) {
        cancelFlowSearch()
        flow.reset()
        flow.reopen()
        trackSeed = nil
        artistStartPending = false
        themeRefill = ThemeRefill()
        activeMusicTheme = nil
        autoReserve.removeAll()
        failedAutomaticTracks.removeAll()
        stopReason = "none"
        if let era {
            activeMusicTheme = MusicSelection(kind: .era, label: era, candidates: [])
            themeRefill.catalogTopic = era
        }
        armLaunchBudget(ProcessInfo.processInfo.systemUptime + 17)
        startFlow()
    }

    private func startFlow() {
        requestFlowPlayback(.start, explicit: true)
    }

    /// Enter the wave on the currently confirmed track. A stale search result or
    /// a deferred order is never used here: only the confirmed current track, or
    /// an honest refusal, is allowed.
    private func enterWaveByCurrentTrack(initiator: String) -> Bool {
        let song = currentSong
        let reference = queueNavigation.current ?? test.confirmedWidgetTrack ?? test.preferenceTrack
        guard song != nil || reference != nil else {
            recoveryNotice = "«Волна по треку»: сначала должна звучать песня в Яндекс Музыке."
            return false
        }
        recoveryNotice = nil
        if !experimentalWave {
            guard let reference else { return false }
            stopReason = "none"
            commitTrackDirection(reference)
            if test.isPlaying && test.isWidget { refillIfNeeded() }
            else { openQueueTrack(reference, explicit: true) }
            return true
        }
        // If the confirmed seed is already playing on the full Yandex player, the
        // page is kept exactly as it is, so "сначала звучит именно эта песня"
        // holds and Yandex simply continues. Otherwise the seed track page opens.
        let keepPage = test.isFullPage
        enterYandexWave(.yandexTrack, initiator: initiator,
                        seedLabel: song.map { "\($0.artist) — \($0.title)" },
                        startURL: reference?.shareLink,
                        keepPage: keepPage)
        return true
    }

    /// P0.1: the company wave. +ONE only chooses one starting song that fits the
    /// active company; Yandex Music then continues. No model call is made and no
    /// guest identity leaves the device — only a plain music query is searched.
    private func startCompanyWave(initiator: String) {
        if !experimentalWave { localSelection(); return }
        let excluded = roster.artists(\.excluded)
        let tastes = roster.tasteOrder().filter { !excluded.contains(MusicRecommender.normalize($0)) }
        companyWaveTastes = tastes
        companyWaveCompletions = 0
        guard CompanyWavePlan.seedIndex(completedSongs: 0, tasteCount: tastes.count) != nil else {
            // No filled wish: behave exactly like P0 (a personal wave).
            enterYandexWave(.yandexPersonal, initiator: initiator, startURL: "https://music.yandex.ru/")
            return
        }
        seedCompanyWave(index: 0, initiator: initiator)
    }

    /// Seeds the company wave on the guest taste at `index`. Every taste but the
    /// first is used by the rotation, so the opening song is always the first
    /// active guest's first real taste.
    private func seedCompanyWave(index: Int, initiator: String) {
        guard companyWaveTastes.indices.contains(index) else {
            enterYandexWave(.yandexPersonal, initiator: initiator, startURL: "https://music.yandex.ru/")
            return
        }
        let excluded = roster.artists(\.excluded)
        let artist = companyWaveTastes[index]
        let token = waveGeneration
        search.run(artist, origin: .automatic, onResults: { items in
            guard self.experimentalWave, self.waveGeneration == token else { return }
            let allowed = items.first { item in
                guard let reference = item.reference else { return false }
                return !excluded.contains(MusicRecommender.normalize(item.artist))
                    && !self.preferences.isExcluded(reference, title: item.title, artist: item.artist)
            }
            if let pick = allowed {
                self.enterYandexWave(.yandexCompany, initiator: initiator, seed: pick,
                                     seedLabel: "\(pick.artist) — \(pick.title)")
            } else {
                self.enterYandexWave(.yandexPersonal, initiator: initiator,
                                     startURL: "https://music.yandex.ru/")
            }
        }, onFailure: {
            guard self.experimentalWave, self.waveGeneration == token else { return }
            self.enterYandexWave(.yandexPersonal, initiator: initiator,
                                 startURL: "https://music.yandex.ru/")
        })
    }

    /// P0.1: rotate the company wave to the next guest taste after every two
    /// naturally completed songs. Only a genuine natural end counts — an
    /// app-issued "next" is attributed to the app and never rotates the seed.
    private func rotateCompanyWaveIfNeeded() {
        guard wave?.owner == .yandexCompany else { return }
        guard CompanyWavePlan.shouldRotate(completedSongs: companyWaveCompletions) else { return }
        guard let index = CompanyWavePlan.seedIndex(completedSongs: companyWaveCompletions,
                                                    tasteCount: companyWaveTastes.count) else { return }
        seedCompanyWave(index: index, initiator: "company-rotation")
    }

    // MARK: - P1 era wave ("музыка 90-х")

    /// The era wave. The person's own words are turned into a plain Yandex Music
    /// query by `EraWave` (never a fixed band) and the real full player opens the
    /// era station. `false` means the words named no era, so the caller lets the
    /// ordinary search handle them.
    @discardableResult
    private func startEraWave(spoken: String, initiator: String) -> Bool {
        if !experimentalWave {
            guard let topic = EraWave.query(for: spoken) else { return false }
            localSelection(era: topic)
            return true
        }
        guard let url = EraWave.searchURL(for: spoken) else { return false }
        cancelDeferredOrder()
        enterYandexWave(.yandexEra, initiator: initiator, seedLabel: EraWave.query(for: spoken),
                        startURL: url)
        return true
    }

    // MARK: - P1 one deferred manual order ("Играть следующим")

    /// Puts the single deferred order. Inside an active Yandex wave it is held
    /// and only starts on the next natural end or explicit skip; outside a wave
    /// it is simply inserted at the front of the local +ONE queue.
    private func placeDeferredOrder(_ item: CatalogTrack) {
        guard let track = item.reference else { return }
        setQueueMetadata(track, title: item.title, artist: item.artist)
        guard let wave, wave.isYandex else {
            editQueue { $0.prepend(track) }
            recoveryNotice = "«Играть следующим»: \(item.artist) — \(item.title)."
            return
        }
        let order = DeferredOrder(track: track, title: item.title, artist: item.artist,
                                  returnOwner: wave.owner, returnSeedLabel: wave.seedLabel,
                                  returnURL: waveStartURL)
        deferredOrder = DeferredOrderPlan.place(deferredOrder, with: order)
        recordWave(.deferredPlaced, by: "manual", reason: "play-next")
        recoveryNotice = "«Играть следующим»: \(item.artist) — \(item.title). Песня заиграет после текущей и не прервёт её."
    }

    private func cancelDeferredOrder() {
        deferredOrder = nil
    }

    /// May the order start right now? A pause, a lost network or active speech
    /// ducking all leave it waiting — it is never started into a dead player.
    private func deferredCanStart() -> Bool {
        DeferredOrderPlan.canStart(deferredOrder,
                                   paused: stopReason == "pause" || (test.snapshot?.mediaPaused ?? false),
                                   networkDown: isNetworkDown,
                                   ducked: duckingTurn != nil)
    }

    private var isNetworkDown: Bool {
        if case .failed(.network) = search.state { return true }
        return false
    }

    /// The person's order is an explicit direction change for exactly one song:
    /// it leaves the wave for the order, remembers the wave, and restores it
    /// afterwards. Returns `true` when the order really started.
    @discardableResult
    private func launchDeferredOrderIfPossible() -> Bool {
        guard let order = deferredOrder, deferredCanStart() else { return false }
        recordWave(.deferredStarted, by: "app", reason: "deferred-order")
        deferredOrder = DeferredOrderPlan.started(order)
        currentOrigin = .manual
        manualPlayCount += 1
        trackEnded = false
        openQueueTrack(order.track, explicit: true)
        return true
    }

    /// After the order has played (or was skipped), hand the music back to the
    /// wave it came from. B never becomes a new base for the music.
    private func returnToWaveAfterDeferred() {
        guard let order = deferredOrder, DeferredOrderPlan.needsReturn(order) else { return }
        deferredOrder = nil
        enterYandexWave(order.returnOwner, initiator: "deferred-return",
                        seedLabel: order.returnSeedLabel,
                        startURL: order.returnURL)
        recordWave(.deferredReturned, by: "app", reason: "deferred-return")
    }

    private var waveStatusLine: String {
        guard let wave else { return "Локальный режим +ONE." }
        return wave.sourceLabel
    }

    private func requestFlowPlayback(_ intent: SmartFlow.Intent, explicit: Bool) {
        // Build 31 (P0): while a Yandex wave owns the next track, +ONE must not
        // request its own playback. A person's explicit new start leaves the
        // wave (a manual choice changes direction); only the automatic paths
        // are silently refused.
        if !WaveGate.allowsLocalSelection(wave) {
            if explicit {
                leaveYandexWave(reason: "manual-selection")
            } else {
                noteWaveLocalLaunchBlocked(intent.rawValue)
                return
            }
        }
        if explicit {
            if !flow.canAttempt { failedAutomaticTracks.removeAll() }
            stopReason = "none"
            flowErrorCategory = "none"
        } else if stopReason == "pause" || stopReason == "stopped" {
            return
        }
        // BUG-001: a natural end of a real track is a fresh, legitimate reason to
        // try the catalog again, so an exhausted attempt budget is re-armed here
        // instead of silently ending the wave. This cannot loop forever: a
        // natural end only occurs after a song actually played, and each refill
        // still carries the same bounded attempt limit.
        if !explicit, !flow.canAttempt { flow.reopen() }
        if !explicit { armLaunchBudget(ProcessInfo.processInfo.systemUptime + 17) }
        flow.requestPlayback(intent, explicit: explicit)
        finishFlowIfReady()
        if flow.intent != nil { discoverReserve() }
    }

    private func discoverReserve() {
        guard WaveGate.allowsLocalSelection(wave) else { return }
        guard !queueNavigation.awaitingSeed, !preparingSelection else { return }
        if activeMusicTheme != nil {
            discoverThemeReserve()
            return
        }
        #if DEBUG && targetEnvironment(simulator)
        if OneMusicLoginTest.usesMockPlayback { return }
        #endif
        guard autoReserve.count < SmartFlow.reserveTarget, !search.isBusy, !showSearchPreview else { return }
        guard flow.canAttempt else {
            exhaustFlow()
            return
        }
        let owner = UUID()
        themeOwner = owner
        let query = flow.nextQuery(favorites: companyArtists, history: playbackLog.recentArtists, tastes: roster.tasteOrder())
        flow.beginAttempt()
        flowReason = flow.intent?.rawValue ?? "refill"
        search.run(query, origin: .automatic, onResults: { items in
            guard self.themeOwner == owner, !self.queueNavigation.awaitingSeed else { return }
            let added = self.buildReserve(from: items)
            self.recordFlowAttempt(query, detail: "excluded=\(items.count - added) accepted=\(added) \(self.reserveFilterSummary)")
            if added == 0 {
                self.finishFlowAttempt(error: "filtered")
                return
            }
            self.flow.succeed()
            self.flowReason = "refilled"
            self.flowErrorCategory = "none"
            self.finishFlowIfReady()
            if self.queueNavigation.pending == nil { self.refillIfNeeded() }
        }, onFailure: {
            guard self.themeOwner == owner, !self.queueNavigation.awaitingSeed else { return }
            let report = self.search.automaticReport
            self.recordFlowAttempt(query, detail: "excluded=0")
            self.finishFlowAttempt(error: report.failure?.rawValue ?? report.stage)
        })
    }

    private func finishFlowAttempt(error: String) {
        flow.fail()
        flowErrorCategory = error
        flowReason = "search-\(error)"
        finishFlowIfReady()
        if !flow.canAttempt {
            exhaustFlow()
        } else if error == "needsLogin" {
            flow.exhaust()
            stopReason = "needsLogin"
        } else if stopReason != "pause", stopReason != "stopped",
                  flow.intent != nil || (test.isPlaying && SmartFlow.needsRefill(reserveCount: autoReserve.count)) {
            discoverReserve()
        }
    }

    private func finishFlowIfReady() {
        guard WaveGate.allowsLocalSelection(wave) else { return }
        pruneExcludedReserve()
        let manual = musicQueue.nextUp
        let intent = flow.intent
        guard let next = flow.takeLaunch(manual: manual, automatic: autoReserve.first?.track,
                                         opening: queueNavigation.pending != nil) else { return }
        stopReason = "none"
        launchIntent = intent
        flowReason = "opening"
        if next == manual {
            currentOrigin = .manual
            openQueueTrack(next)
        } else {
            openAutoTrack(next)
        }
    }

    private func exhaustFlow() {
        flow.exhaust()
        flowReason = "attempt-limit"
        if stopReason != "pause" && stopReason != "stopped" { stopReason = "attempt-limit" }
    }

    private func refillIfNeeded() {
        guard WaveGate.allowsLocalSelection(wave) else { return }
        pruneExcludedReserve()
        guard stopReason != "pause", stopReason != "stopped" else { return }
        // BUG-002: an explicitly chosen track must always start a wave, even when
        // the previous flow had exhausted its attempt budget. A theme/seed is
        // active in that case, so the budget is re-armed for it; a plain idle
        // flow with no seed stays exhausted and silent.
        if !flow.canAttempt, trackSeed != nil || activeMusicTheme != nil { flow.reopen() }
        guard flow.canAttempt, SmartFlow.needsRefill(reserveCount: autoReserve.count) else { return }
        discoverReserve()
    }

    private func cancelFlowSearch() {
        themeOwner = UUID()
        if themeTask != nil {
            themeTask?.cancel()
            themeTask = nil
            themeOwner = UUID()
            search.cancelAutomatic()
        }
        if flow.isDiscovering, let query = flow.lastQuery {
            search.cancelAutomatic()
            recordFlowAttempt(query, detail: "excluded=0")
            flow.cancelAttempt()
        }
    }

    private func recordFlowAttempt(_ query: String, detail: String) {
        let mode = flow.queryDetail?.artist == nil ? "discovery" : "artist"
        flowAttemptLog.append("query=\(query) mode=\(mode) group=\(flow.queryDetail?.group ?? "—") expected=\(flow.queryDetail?.artist ?? "—") filters=overlap \(detail)\n\(search.automaticReport.text)")
        flowAttemptLog = Array(flowAttemptLog.suffix(SmartFlow.attemptLimit))
    }

    private func flowStatusSnapshot() -> SmartFlowStatus {
        SmartFlowStatus(
            state: flow.state.rawValue,
            currentOrigin: currentOrigin.rawValue,
            manualQueued: musicQueue.tracks.count,
            reserve: autoReserve.count,
            refill: flow.isDiscovering ? "searching" : "idle",
            lastReason: flowReason,
            lastConfirmed: lastConfirmedStart,
            stopReason: stopReason,
            errorCategory: flowErrorCategory
        )
    }

    private func openQueueTrack(_ track: YandexTrackReference, previous: Bool = false, explicit: Bool = false) {
        // Build 31 (P0): an explicit local choice changes direction, so it ends
        // the Yandex wave first. An implicit (automatic) launch must never reach
        // here while a wave owns the next track — if it does, the counter below
        // records the regression instead of hiding it.
        if explicit, wave != nil { leaveYandexWave(reason: "manual-selection") }
        noteWaveLocalLaunch(track)
        if queueNavigation.pending == track && test.isOpeningTrack(track) {
            if explicit { queueNavigation.request(track, previous: false, explicit: true) }
            return
        }
        diagnosticLaunchTime = ProcessInfo.processInfo.systemUptime
        // A new requested start is pending again: it is not confirmed until
        // WebKit reports a real playing track.
        lastConfirmedStart = false
        trackEnded = false
        queueNavigation.request(track, previous: previous, explicit: explicit)
        let kind: PlayerAttempt.Kind = previous ? .previous : (currentOrigin == .manual ? .manual : .automatic)
        test.openTrack(track, start: true, kind: kind, deadline: launchDeadline)
        launchDeadline = nil
        showsMusicPanel = false
    }

    /// Adds a found track to the +ONE queue with its real metadata.
    private func enqueue(_ item: CatalogTrack) {
        guard let track = item.reference else { return }
        setQueueMetadata(track, title: item.title, artist: item.artist)
        editQueue { $0.add(track) }
    }

    @discardableResult
    func perform(_ command: MusicCommand) -> MusicCommandResult {
        applyMusicCommand(command, fromVoice: false)
    }

    private func applyMusicCommand(_ command: MusicCommand, fromVoice: Bool) -> MusicCommandResult {
        switch command {
        case .play, .playReference, .next, .previous, .startFlow, .resume:
            waveGeneration += 1
            let end = (fromVoice ? voice.playbackDeadline : nil).map { $0 - 0.25 } ?? (ProcessInfo.processInfo.systemUptime + 17)
            guard end > ProcessInfo.processInfo.systemUptime else { return .unavailable }
            armLaunchBudget(end)
        case .pause, .stopFlow:
            waveGeneration += 1
            launchDeadline = nil
        default: break
        }
        if !fromVoice {
            switch command {
            case .play, .playReference, .pause, .resume, .next, .previous, .startFlow, .stopFlow, .seekTo:
                transportRevision += 1
                switch command {
                case .play, .playReference: voice.manualSelection()
                default: break
                }
            default: break
            }
        }
        switch command {
        case let .search(query):
            flow.cancelPlayback()
            cancelFlowSearch()
            #if DEBUG && targetEnvironment(simulator)
            if OneMusicLoginTest.usesMockPlayback {
                search.run(query) { web, url in
                    let html = query == "Flow Fixture" ? """
                    <div class="Meta_root__fixture">
                      <a href="/album/90/track/91"><span class="Meta_title__fixture">Fixture Track</span></a>
                      <span class="Meta_artistCaption__fixture">Fixture Artist</span>
                    </div>
                    """ : "<h1>Ничего не нашли</h1>"
                    return web.loadHTMLString(html, baseURL: url)
                }
                return .searching
            }
            #endif
            search.run(query)
            return .searching
        case let .play(item):
            guard let track = item.reference else { return .unavailable }
            // P1: "Включить сейчас" cancels any deferred order — the person has
            // made a new immediate choice.
            cancelDeferredOrder()
            spokenCatalogRows = [item]
            setQueueMetadata(track, title: item.title, artist: item.artist)
            MusicPreferences.shared.remember(track, title: item.title, artist: item.artist)
            cancelFlowSearch()
            search.cancelAutomatic()
            manualPlayCount += 1
            flow.cancelPlayback()
            flow.reopen()
            launchIntent = nil
            stopReason = "none"
            trackEnded = false
            currentOrigin = .manual
            openQueueTrack(track, explicit: true)
        case let .enqueue(item):
            enqueue(item)
            finishFlowIfReady()
        case let .playReference(track):
            cancelFlowSearch()
            search.cancelAutomatic()
            manualPlayCount += 1
            flow.cancelPlayback()
            flow.reopen()
            launchIntent = nil
            stopReason = "none"
            trackEnded = false
            currentOrigin = .manual
            openQueueTrack(track, explicit: true)
        case let .removeQueueItem(track):
            editQueue { $0.remove(track) }
        case let .moveQueueItem(from, to):
            guard from >= 0, from < musicQueue.tracks.count,
                  to >= 0, to <= musicQueue.tracks.count else { return .unavailable }
            editQueue { $0.move(from: IndexSet(integer: from), to: to) }
        case .pause, .resume:
            if case .resume = command {
                // Resume only continues the current track. It never starts a new
                // automatic track and never re-arms a cancelled auto-start.
                flow.cancelPlayback()
                guard test.isWebPlayer, test.ready, !test.busy else { return .unavailable }
                if !flow.canAttempt { failedAutomaticTracks.removeAll() }
                flow.reopen()
                stopReason = "none"
                test.togglePlayback(playing: true)
                refillIfNeeded()
            } else {
                // Pause cancels any pending automatic start and stops backing
                // off quietly: playback never resumes on its own.
                flow.cancelPlayback()
                stopReason = "pause"
                flowReason = "paused"
                test.togglePlayback(playing: false)
                queueNavigation.cancelPending()
            }
        case .next:
            #if DEBUG && targetEnvironment(simulator)
            if OneMusicLoginTest.usesMockPlayback, musicQueue.nextUp == nil, autoReserve.isEmpty {
                return test.control("nexttrack") ? .accepted : .unavailable
            }
            #endif
            // Build 31 (P0): inside an active Yandex wave "next" is a transport
            // command on the same owner, never a new local selection. A refused
            // dispatch keeps the wave instead of falling back to a local choice.
            if WaveGate.nextKeepsWave(wave) {
                advanceWave()
                return .pending
            }
            requestFlowPlayback(.advance, explicit: true)
            return .pending
        case .previous:
            if WaveGate.nextKeepsWave(wave) {
                advanceWave(previous: true)
                return .pending
            }
            flow.cancelPlayback()
            launchIntent = nil
            if let track = queueNavigation.previousTrack {
                currentOrigin = .manual
                openQueueTrack(track, previous: true)
            } else if test.isWebPlayer, test.ready, !test.busy, test.control("previoustrack") {
                // nothing further: WebKit confirmed a real previous-track command
            } else {
                return .unavailable
            }
        case let .seekTo(seconds):
            guard test.canSeek, let song = currentSong else { return .unavailable }
            test.seek(to: seconds, song: song)
        case let .setTrackPreference(liked):
            guard updateLike(liked) else { return .unavailable }
        case let .screen(tab):
            screen = tab
        case .like:
            guard updateLike(true) else { return .unavailable }
        case .dislike:
            guard setCurrentDislike() else { return .unavailable }
        case .status:
            return .status(track: confirmedStatusSong, playing: test.isPlaying, queue: musicQueue.tracks)
        case .startFlow:
            // Build 31 (P0): when a real Yandex wave is running, "Play" resumes
            // the web player instead of starting a local selection.
            if WaveGate.nextKeepsWave(wave) {
                if !test.isPlaying { test.togglePlayback(playing: true) }
                return .pending
            }
            if fromVoice, artistStartPending, let first = autoReserve.first, queueNavigation.pending == nil {
                artistStartPending = false
                flow.cancelPlayback()
                stopReason = "none"
                openAutoTrack(first.track)
                return .pending
            }
            artistStartPending = false
            startFlow()
            return .pending
        case .stopFlow:
            cancelFlowSearch()
            flow.reset()
            autoReserve.removeAll()
            activeMusicTheme = nil
            trackSeed = nil
            themeRefill = ThemeRefill()
            failedAutomaticTracks.removeAll()
            flowReason = "stopped"
            stopReason = "stopped"
            test.togglePlayback(playing: false)
            queueNavigation.cancelPending()
            voice.endMusicAudio(reason: "music-stopped")
        case let .setFlowPreferences(liked):
            guard updateLike(liked) else { return .unavailable }
        case .waveByTrack:
            guard enterWaveByCurrentTrack(initiator: fromVoice ? "voice" : "manual") else {
                return .unavailable
            }
        case .wavePersonal:
            if !experimentalWave { localSelection(); return .pending }
            enterYandexWave(.yandexPersonal, initiator: fromVoice ? "voice" : "personal",
                            startURL: "https://music.yandex.ru/")
        case .waveCompany:
            startCompanyWave(initiator: fromVoice ? "voice" : "company")
        case let .waveEra(spoken):
            guard startEraWave(spoken: spoken, initiator: fromVoice ? "voice" : "manual") else {
                return .unavailable
            }
        case .leaveWave:
            cancelDeferredOrder()
            useStableMode(reason: fromVoice ? "voice-return" : "manual-return")
        case let .enqueueNext(item):
            placeDeferredOrder(item)
        case .flowStatus:
            return .flow(flowStatusSnapshot())
        }
        return .accepted
    }

    // MARK: - Voice (Plusik foundation)

    /// Wires the voice coordinator to this view's own typed music controller.
    /// It runs once when the view appears and never re-creates the WebView.
    private func configureVoice() {
        voice.attachAI(aiSettings)
        voice.currentGameQuestion = { [self] in screen == .entertainment ? entertainment.question : nil }
        voice.entertainmentCommand = { [self] phrase, expected in self.applyEntertainmentCommand(phrase, expected: expected) }
        voice.followUpSeconds = [5, 10, 15, 20].contains(followUpSeconds) ? followUpSeconds : 10
        voice.disableParty = { [self] in self.wakeWord.setEnabled(false) }
        wakeWord.onModeChange = { _ in } // The coordinator owns production capture.
        test.preparePlaybackAudio = { [self] in
            if self.persistentAudioSession && self.experimentalMusicDucking && self.stopReason != "stopped" {
                self.voice.prepareMusicAudio()
            }
        }
        voiceRouter.onCommand = { [self] command in self.applyMusicCommand(command, fromVoice: true) }
        voiceRouter.onAbandon = { [self] command, before in
            guard before?.transport == self.transportRevision,
                  self.queueNavigation.pending == nil else { return }
            switch command {
            case .next, .previous, .startFlow: self.flow.cancelPlayback()
            default: break
            }
        }
        voiceRouter.onResolve = { [self] query, completion in
            self.resolveCatalogForVoice(query, completion: completion)
        }
        voiceRouter.onSelection = { [self] selection, stillCurrent in
            await self.prepareVoiceSelection(selection, stillCurrent: stillCurrent)
        }
        voiceRouter.onAlbum = { [self] tracks in
            guard let first = tracks.first, tracks.allSatisfy({ $0.albumID == first.albumID }) else { return 0 }
            let album = MusicSelection(kind: .album, label: first.artist, candidates: [])
            return self.installVoiceSelection(album, confirmed: tracks)
        }
        voiceRouter.onArtistSelection = { [self] label, tracks in
            self.installVoiceSelection(MusicSelection(kind: .artist, label: label, candidates: []), confirmed: tracks)
        }
        voiceRouter.onBeginTurnDuck = { [self] turn in await self.beginMusicDucking(turn) }
        voiceRouter.onEndTurnDuck = { [self] turn, allowResume, reason, continuity in
            self.endMusicDucking(turn, allowResume: allowResume, reason: reason, continuity: continuity)
        }
        voiceRouter.onObserve = { [self] in self.voicePlaybackEvidence }
        voice.hostEnabled = hostProactive
        voice.localMemory = { [self] in roster.recollection }
        voice.isGameActive = { [self] in
            screen == .karaoke || entertainment.phase == .playing || (screen == .entertainment && entertainment.phase == .finished)
        }
        // AI-001: the compact, display-only evening state the model reads before a
        // turn. Names, artist labels and two booleans only — no ids or notes.
        voice.companyContext = { [self] in
            VoiceCompanyContext(
                names: roster.guests.map(\.name),
                guestDetails: guestTasteLines,
                queuedArtists: Array(musicQueue.tracks.prefix(6).map { preferences.artist(for: $0) }.filter { !$0.isEmpty }),
                likedArtists: Array(preferences.favoriteArtists).sorted(),
                dislikedArtists: Array(roster.artists(\.excluded)).sorted(),
                gameActive: screen == .entertainment && entertainment.phase == .playing
            )
        }
        voice.hostOpenGame = { [self] in
            screen = .entertainment
            return entertainment.openQuizSetup()
        }
        voiceRouter.onOutcome = { [self] command, before in self.voiceCommandOutcome(command, before: before) }
        voice.attach(router: voiceRouter)
    }

    private func applyEntertainmentCommand(_ phrase: String, expected: EntertainmentEngine.Question?) -> String? {
        guard !VoiceIntentParser.containsQuotedCommand(in: phrase) else { return nil }
        let command = VoiceIntentParser.normalize(phrase)
        if command == "открой развлечения" {
            screen = .entertainment
            return "Открываю развлечения."
        }
        if let game = EntertainmentEngine.requestedGame(command) {
            if game == .quiz {
                screen = .entertainment
                return entertainment.openQuizSetup()
            }
            if game == .conversation {
                screen = .entertainment
                if entertainment.phase == .playing { return "Игра уже идёт." }
                entertainment = EntertainmentEngine()
                entertainment.setupGame = .conversation
                return "Выбери тему и нажми Начать игру."
            }
            entertainment.start(game, category: 0, people: max(2,roster.guests.count), participants: roster.guests)
            screen = .entertainment
            if game == .charades { return game.rules }
            return game.rules + " " + (entertainment.card?.spokenQuestion ?? "")
        }
        guard screen == .entertainment, entertainment.phase == .playing else { return nil }
        if let expected, let card = entertainment.card {
            let answering = ["ответ ", "правильный ответ ", "вариант "].contains { command.hasPrefix($0) }
            if let index = card.voiceChoice(command) {
                guard expected == entertainment.question else { return "Этот вопрос уже закрыт." }
                entertainment.answer(index, expected: expected)
                if index == card.correct { return "Верно!" }
                return card.correct.map { "Верный вариант — \(card.choices[$0])." } ?? "Ответ сохранён."
            }
            if answering { return "Назови вариант или повтори ответ целиком." }
        }
        switch command {
        case "повтори правила": return entertainment.game.rules
        case "повтори вопрос", "повтори последний вопрос":
            if entertainment.game == .charades { return entertainment.game.rules }
            return entertainment.repeatableQuestion ?? "Вопросов больше нет."
        case "заверши игру", "закончи игру":
            entertainment.finish()
            return "Игра завершена."
        case "следующий вопрос", "пропусти вопрос", "пропусти":
            entertainment.advance()
            if entertainment.game == .charades {
                return entertainment.phase == .finished ? "Игра завершена." : "Следующий участник."
            }
            return entertainment.repeatableQuestion.map { entertainment.turnIntro + $0 } ?? entertainment.summary
        default: return nil
        }
    }

    private func localBackup() -> LocalBackup {
        LocalBackup(schema: 1, queue: Array(musicQueue.tracks.prefix(300)).map(\.shareLink),
                    favorites: Array(preferences.backupFavorites.prefix(500)),
                    dislikes: Array(preferences.dislikedIDs.sorted().prefix(500)),
                    duckingPercent: musicDuckingPercent, followUpSeconds: followUpSeconds, gamesFinished: gamesFinished,
                    profiles: roster.profiles, personality: aiSettings.personality)
    }

    private func importBackup(_ backup: LocalBackup) {
        for guest in backup.profiles ?? [] where !roster.profiles.contains(where: { $0.id == guest.id }) {
            roster.save(guest)
        }
        editQueue { queue in
            for track in backup.queue.compactMap(YandexTrackReference.init) { queue.add(track) }
        }
        preferences.mergeBackup(favorites: backup.favorites, dislikes: backup.dislikes)
        followUpSeconds = backup.followUpSeconds
        gamesFinished = max(gamesFinished, backup.gamesFinished)
        if let personality = backup.personality { aiSettings.applyPersonality(personality) }
    }

    /// A second press while recording finishes the phrase; Cancel is separate.
    private func toggleVoice() {
        guard !voiceRecovering else { return }
        voice.toggle()
    }

    /// BUG-003: keep the display awake for as long as +ONE is the active
    /// foreground scene — a party is an ambient experience and the screen must
    /// not sleep between songs, quiz questions or drags. Interacting with the
    /// hardware lock button still locks the screen on purpose, and backgrounding
    /// the app restores the system default immediately.
    private func applyIdleTimerPolicy(active: Bool) {
        if idleTimerDisabled == active { return }
        idleTimerDisabled = active
        UIApplication.shared.isIdleTimerDisabled = active
    }

    private var confirmedStatusSong: SongKey? {
        guard queueNavigation.pending == nil, !test.busy, test.hasFreshMetadata else { return nil }
        if test.isTrackWidget {
            guard let ticket = test.attempt, ticket.result == .moving, !ticket.completed,
                  ticket.track == preferenceTrack else { return nil }
        }
        return currentSong
    }

    private var voicePlaybackEvidence: VoicePlaybackEvidence {
        VoicePlaybackEvidence(song: test.snapshot?.songKey ?? test.playedSong,
                              reference: preferenceTrack,
                              position: test.snapshot?.observedPosition,
                              generation: test.generation, revision: test.revision,
                              playing: test.isPlaying, webState: String(describing: test.webState),
                              snapshotSequence: test.snapshotSequence,
                              mediaPaused: test.snapshot?.mediaPaused,
                              mediaIdentity: test.snapshot?.mediaIdentity,
                              userPaused: stopReason == "pause" || stopReason == "stopped",
                              clockPosition: test.clock.current(), transport: transportRevision,
                              observation: (voiceRecovering ? PlaybackObservation.recovering :
                                  (recoveryNotice != nil ? .failed : test.playbackObservation)).rawValue,
                              confirmedMetadata: confirmedStatusSong != nil)
    }

    private func beginMusicDucking(_ turn: UUID) async -> String {
        duckingTurn = turn
        duckingVerified = false
        lastDuckingEvent = ""
        if quizLevel != nil {
            test.updateQuizLevel(quizLevel)
            return "duckingMode=ducking owner=quiz"
        }
        guard experimentalMusicDucking else {
            // P0: with ducking switched off +ONE still never stops the music for
            // a voice turn — the turn runs with the music left playing.
            return "duckingMode=none fallbackReason=disabled music=playing"
        }
        let wasPlaying = test.isPlaying
        let percent = musicDuckingPercent
        let lease = test.reserveDuckingLease(percent: percent)
        duckingLease = lease
        let initial = await test.ducking("begin", lease: lease)
        guard duckingTurn == turn else { return "stale" }
        if let initial {
            voice.noteDucking(turn: turn, initial.description)
            if initial.status == "fading-down" || initial.status == "ducked" { voice.noteDuckingMilestone(turn: turn, "duckStartedMs") }
        }
        var report = initial
        if initial?.status == "fading-down" {
            try? await Task.sleep(for: .milliseconds(340))
            guard duckingTurn == turn else { return "stale" }
            report = await test.ducking("report", lease: lease)
        }
        guard duckingTurn == turn else { return "stale" }
        if report?.status == "ducked" || (!wasPlaying && (report == nil || report?.status == "no-element")) {
            duckingVerified = true
            if let report { voice.noteDucking(turn: turn, report.description) }
            return "duckingMode=ducking duckingSessionID=\(turn) duckingFactor=\(Double(percent) / 100)"
        }
        if let report { voice.noteDucking(turn: turn, report.description) }
        test.releaseDuckingLease(lease)
        duckingLease = nil
        _ = await test.ducking("clear", lease: lease)
        guard duckingTurn == turn else { return "stale" }
        // P0: a source that rejects volume control must never stop the music.
        // The turn continues with the music playing; the failure is recorded.
        return "duckingMode=none fallbackReason=\(report?.status ?? "bridge-unavailable") music=playing"
    }

    private func endMusicDucking(_ turn: UUID, allowResume: Bool, reason: String, continuity: VoicePlaybackEvidence?) {
        guard duckingTurn == turn else { return }
        duckingTurn = nil
        duckingVerified = false
        if test.quizPercent != nil {
            duckingLease = nil
            return
        }
        guard let lease = duckingLease else {
            resumeMusicAfterVoice(allowResume)
            return
        }
        duckingLease = nil
        test.releaseDuckingLease(lease)
        voice.noteDucking(turn: turn, "restoreReason=\(reason) lease=\(lease)")
        if continuity != nil {
            voiceRecoveryOwner = turn
            voiceRecovering = true
        }
        Task { @MainActor in
            if scenePhase != .background, let sample = await test.voiceMediaCheckpoint() {
                voice.noteDucking(turn: turn, "before-fade-up lease=\(lease) \(sample.text)")
            }
            let action = scenePhase == .background ? "clear" : "end"
            let report = await test.ducking(action, lease: lease)
            if let report { voice.noteDucking(turn: turn, report.description) }
            if let continuity {
                await verifyDuckedPlayback(turn: turn, target: continuity)
                if voiceRecoveryOwner == turn {
                    voiceRecoveryOwner = nil
                    voiceRecovering = false
                }
            }
            if report?.status == "fading-up" {
                try? await Task.sleep(for: .milliseconds(550))
                let result = await test.ducking("report", lease: lease)
                voice.noteDucking(turn: turn, "volumeRestoreResult=\(result?.status ?? "document-changed") \(result?.description ?? "")")
                if result?.status == "restored" { voice.noteDuckingMilestone(turn: turn, "volumeRestoredMs") }
                if let sample = await test.voiceMediaCheckpoint() {
                    voice.noteDucking(turn: turn, "after-fade-up lease=\(lease) \(sample.text)")
                }
            }
        }
    }

    private func verifyDuckedPlayback(turn: UUID, target: VoicePlaybackEvidence) async {
        defer { test.trace(.recovery) }
        func ownership() -> VoiceRecoveryOwnership {
            VoiceRecoveryOwnership.check(target: target, current: voicePlaybackEvidence,
                ownsRecovery: voiceRecoveryOwner == turn, voiceBusy: voice.state.isBusy || duckingTurn != nil,
                appActive: scenePhase == .active, ended: trackEnded,
                queuePending: queueNavigation.pending != nil, playerBusy: test.busy)
        }
        func cancel(_ reason: VoiceRecoveryOwnership) {
            voice.noteDucking(turn: turn, "playbackRecoveryResult=cancelled recoveryCancellationReason=\(reason.rawValue) target={\(target.text)} actual={\(voicePlaybackEvidence.text)}")
        }

        var previous: VoiceMediaCheckpoint?
        var attempted = false
        var lastWait: VoiceRecoveryOwnership?
        // Wait for route changes and confirm movement using fresh, same-element
        // positions. Two paused samples are required before one scoped Play.
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(175))
            let before = ownership()
            if before != .ready {
                guard before.maySettle else { cancel(before); return }
                if lastWait != before {
                    voice.noteDucking(turn: turn, "recoveryOwnership=waiting reason=\(before.rawValue)")
                }
                lastWait = before
                previous = nil
                continue
            }
            let sample = await test.voiceMediaCheckpoint()
            let after = ownership()
            guard after == .ready else {
                if !after.maySettle { cancel(after); return }
                lastWait = after
                previous = nil
                continue
            }
            if sample?.ended == true { cancel(.trackEnded); return }
            if let media = sample?.media, media != target.mediaIdentity { cancel(.mediaIdentityChanged); return }
            guard let sample, sample.media == target.mediaIdentity, sample.ended == false, sample.seeking != true else {
                lastWait = .temporaryUncertainty
                previous = nil
                continue
            }
            lastWait = nil
            if let prior = previous, prior.paused == false, sample.paused == false,
               let old = prior.seconds, let now = sample.seconds, now > old + 0.05 {
                voice.noteDucking(turn: turn, "playbackRecoveryNeeded=\(attempted) playbackRecoveryResult=\(attempted ? "resumed" : "continuous") finalPlaybackObservation=progress \(sample.text)")
                test.refreshSnapshot()
                return
            }
            if !attempted, previous?.paused == true, sample.paused == true,
               let expected = target.position, let position = sample.seconds, position >= max(0, expected - 1.5) {
                attempted = true
                voice.noteDucking(turn: turn, "playbackRecoveryNeeded=true playbackRecoveryAttempt=1 \(sample.text)")
                let reply = await test.voiceMediaCheckpoint(resumeFrom: sample)
                voice.noteDucking(turn: turn, "playbackRecoveryRequest=\(reply?.requested == true)")
            }
            previous = sample
        }
        let final = ownership()
        if final != .ready { cancel(final); return }
        if let lastWait { voice.noteDucking(turn: turn, "recoveryOwnership=expired reason=\(lastWait.rawValue)") }
        voice.noteDucking(turn: turn, "playbackRecoveryResult=unconfirmed finalPlaybackObservation=\(previous?.text ?? "unavailable")")
        recoveryNotice = "Плеер не подтвердил возобновление. Нажми Play, чтобы повторить."
    }

    private func observeMusicDucking() {
        guard duckingVerified, let turn = duckingTurn, let lease = duckingLease, let report = test.snapshot?.ducking,
              report.lease == lease else { return }
        let event = "\(test.generation):\(report.status):\(report.media ?? 0):\(report.base ?? -1)"
        if event != lastDuckingEvent {
            lastDuckingEvent = event
            voice.noteDucking(turn: turn, report.description)
        }
        guard report.status == "unsupported", voice.state.isBusy else { return }
        // During a track switch the same lease is armed in the new document.
        // If the new source rejects volume, relinquish the lease before pausing.
        duckingLease = nil
        duckingVerified = false
        test.releaseDuckingLease(lease)
        Task { @MainActor in
            _ = await test.ducking("clear", lease: lease)
            guard duckingTurn == turn else { return }
            // P0: the new source rejected volume control, but the music is never
            // paused for a voice turn. It keeps playing while the turn runs.
            let fallback = "duckingMode=none fallbackReason=source-rejected music=playing"
            voice.noteDucking(turn: turn, fallback, fallback: fallback)
        }
    }

    /// P0: the music is never paused for a voice turn any more, so there is no
    /// owned pause to restart and this path is a safe no-op that never issues a
    /// Play command. It is kept for the explicit pause the person requested
    /// themselves, which the transport already owns and restores.
    private func resumeMusicAfterVoice(_ allowResume: Bool) {
        let pause = voicePause
        voicePause = nil
        let skip = skipDislikedAfterVoice
        skipDislikedAfterVoice = false
        guard let pause, allowResume else {
            voice.note(pause == nil ? "resume-skipped-no-owned-pause" : "resume-skipped-policy")
            return
        }
        voiceRecovering = true
        Task { @MainActor in
            defer { voiceRecovering = false }
            for _ in 0..<12 where test.busy {
                try? await Task.sleep(for: .milliseconds(75))
            }
            let checkpoint = test.snapshotSequence
            test.refreshSnapshot()
            #if DEBUG && targetEnvironment(simulator)
            let needsSnapshot = !OneMusicLoginTest.usesMockPlayback
            #else
            let needsSnapshot = true
            #endif
            if needsSnapshot {
                for _ in 0..<10 where test.snapshotSequence == checkpoint && pause.transport == transportRevision {
                    try? await Task.sleep(for: .milliseconds(100))
                    test.refreshSnapshot()
                }
            }
            let current = voicePlaybackEvidence
            guard voice.state == .idle || voice.state == .cancelled,
                  scenePhase != .background, !test.busy, pause.matches(current, transport: transportRevision) else {
                voice.note("resume-skipped-transport-or-session-changed \(current.text)")
                return
            }
            if needsSnapshot, test.snapshotSequence == checkpoint {
                voice.note("resume-failed-no-fresh-snapshot")
                recoveryNotice = "Плеер не подтвердил состояние. Нажми Play, чтобы повторить."
                return
            }
            #if DEBUG && targetEnvironment(simulator)
            if OneMusicLoginTest.usesMockPlayback, !skip {
                test.togglePlayback(playing: true)
                voice.note("resume-mock-only")
                return
            }
            #endif
            if skip, currentPreference == .disliked {
                voice.note("resume-replaced-by-dislike-advance")
                _ = perform(.next)
                return
            }
            for attempt in 1...2 {
                if attempt == 2 {
                    // Reassert Play if WebKit retained .playing after the owned
                    // pause, or once if the first request never advanced.
                    if attempt == 2, test.snapshot?.mediaSeconds == nil { break }
                    let revision = test.revision
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        test.web.pauseAllMediaPlayback { continuation.resume() }
                    }
                    guard revision == test.revision, canRecoverVoiceMusic(current, pause: pause) else {
                        voice.note("resume-aborted-before-play")
                        return
                    }
                }
                let position = test.snapshot?.observedPosition
                let checkpoint = test.snapshotSequence
                test.togglePlayback(playing: true)
                voice.note("resume-request-\(attempt) \(voicePlaybackEvidence.text)")
                let revision = test.revision
                var baseline = position
                for _ in 0..<14 {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard canRecoverVoiceMusic(current, pause: pause), test.revision == revision else {
                        voice.note("resume-aborted-during-verification")
                        return
                    }
                    test.refreshSnapshot()
                    guard test.snapshotSequence > checkpoint,
                          let media = test.snapshot, let position = media.observedPosition else { continue }
                    if baseline == nil { baseline = position }
                    if test.isPlaying, media.mediaPaused != true,
                       position > (baseline ?? position) + 0.15 {
                        voice.note("resume-media-progress audible=physical-check \(voicePlaybackEvidence.text)")
                        return
                    }
                }
            }
            voice.note("resume-progress-unconfirmed audible=physical-check snapshotError=\(test.snapshotReadError) \(voicePlaybackEvidence.text)")
            recoveryNotice = "Плеер не подтвердил возобновление. Нажми Play, чтобы повторить."
        }
    }

    private func canRecoverVoiceMusic(_ current: VoicePlaybackEvidence, pause: VoiceMusicPause) -> Bool {
        let now = voicePlaybackEvidence
        return !voice.state.isBusy && scenePhase != .background && !trackEnded && pause.transport == transportRevision &&
            now.generation == current.generation && now.reference == current.reference && now.song == current.song
    }

    private func voiceCommandOutcome(_ command: MusicCommand, before: VoicePlaybackEvidence?) -> VoiceCommandOutcome {
        if let before, before.transport != transportRevision { return .failed }
        #if DEBUG && targetEnvironment(simulator)
        if OneMusicLoginTest.usesMockPlayback {
            switch command {
            case .next, .previous: return voicePlaybackEvidence.song != before?.song ? .confirmed : .pending
            case .pause: return test.isPlaying ? .pending : .confirmed
            case .resume: return test.isPlaying ? .confirmed : .pending
            default: break
            }
        }
        #endif
        switch command {
        case .pause:
            guard !test.busy, !test.isPlaying else { return .pending }
            return test.playbackObservation == .paused ||
                (before?.playing != true && test.webState == .none) ? .confirmed : .pending
        case .resume:
            let observed = voicePlaybackEvidence
            guard test.isPlaying, observed.snapshotSequence > (before?.snapshotSequence ?? 0),
                  observed.mediaPaused != true, observed.song != nil else { return .pending }
            if let before, before.generation != observed.generation ||
                (before.reference != nil && before.reference != observed.reference) ||
                (before.song != nil && before.song != observed.song) {
                return .failed
            }
            return test.snapshot?.mediaMuted == true || test.snapshot?.mediaVolume == 0 ||
                AVAudioSession.sharedInstance().outputVolume == 0 ? .failed : .confirmed
        case let .playReference(track):
            guard let ticket = test.attempt, ticket.track == track else { return .failed }
            return ticket.voiceOutcome(test.snapshot, systemVolume: AVAudioSession.sharedInstance().outputVolume, playing: test.isPlaying)
        case .startFlow, .next, .previous:
            if let ticket = test.attempt, test.generation != before?.generation {
                return ticket.voiceOutcome(test.snapshot, systemVolume: AVAudioSession.sharedInstance().outputVolume, playing: test.isPlaying)
            }
            if test.isPlaying, let song = test.snapshot?.songKey, song != before?.song {
                return test.snapshot?.mediaMuted == true || test.snapshot?.mediaVolume == 0 ||
                    AVAudioSession.sharedInstance().outputVolume == 0 ? .failed : .confirmed
            }
            if flowReason == "catalog-timeout" { return .failed }
            if flow.state == .exhausted, queueNavigation.pending == nil { return .failed }
            if (flowReason == "theme-refill-no-match" || flowReason == "theme-exhausted"),
               flow.intent == nil, queueNavigation.pending == nil { return .failed }
            return .pending
        case .like:
            return currentPreference == .liked ? .confirmed : .failed
        case .dislike:
            guard let song = before?.song else { return .failed }
            return preferences.preference(track: before?.reference, song: song, legacyLiked: false) == .disliked ? .confirmed : .failed
        case let .screen(tab): return screen == tab ? .confirmed : .pending
        case .waveByTrack, .wavePersonal, .waveCompany, .waveEra:
            if experimentalWave { return wave?.evidence == .sourceConfirmed ? .confirmed : .pending }
            guard test.isPlaying, test.isWidget, test.snapshot?.mediaPaused == false,
                  test.snapshot?.mediaMuted == false, (test.snapshot?.mediaVolume ?? 0) > 0,
                  test.snapshotSequence > (before?.snapshotSequence ?? 0) else { return .pending }
            if case .waveByTrack = command { return trackSeed != nil ? .confirmed : .pending }
            return test.snapshot?.songKey != before?.song ? .confirmed : .pending
        case .leaveWave: return .confirmed
        case .enqueueNext: return .confirmed
        default: return .unavailable
        }
    }

    /// Resolves a spoken track request through the same `CatalogSearch` the
    /// manual search uses. Only an unambiguous single match is returned; a tie
    /// or an empty/failed search is reported honestly. No id is ever invented.
    private func resolveCatalogForVoice(
        _ query: String,
        completion: @escaping (VoiceCatalogResolution) -> Void
    ) {
        // The result is delivered exactly once. If a background search is busy
        // the automatic search can be dropped without a callback, so a short
        // fallback keeps the voice turn from ever hanging.
        var finished = false
        let finish: (VoiceCatalogResolution) -> Void = { resolution in
            guard !finished else { return }
            finished = true
            completion(resolution)
        }

        #if DEBUG && targetEnvironment(simulator)
        if OneMusicLoginTest.usesMockPlayback {
            let trimmed = query.lowercased()
            if trimmed.contains("нет такой") {
                finish(.notFound)
                return
            }
            if trimmed.contains("разное") {
                finish(.ambiguous)
                return
            }
            let item = CatalogTrack(albumID: 209459, trackID: 2121907,
                                    title: "Lose Yourself", artist: "Eminem")
            finish(.resolved(item))
            return
        }
        #endif

        // Manual search owns the shared catalog; an unrelated refill may be
        // cancelled so the explicit voice request gets a bounded turn.
        guard !search.busy else { finish(.failed); return }
        cancelFlowSearch()
        guard !search.isBusy else { finish(.failed); return }
        let remaining = (voice.playbackDeadline ?? (ProcessInfo.processInfo.systemUptime + 18)) - ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, remaining - 0.5)) { finish(.failed) }
        let canonical = VoiceIntentParser.catalogQuery(query)
        let lookup = canonical.hasPrefix("альбом ") ? String(canonical.dropFirst("альбом ".count)) : canonical
        search.run(lookup, origin: .automatic, onResults: { items in
            guard !finished else { return }
            self.spokenCatalogRows = Array(items.prefix(40))
            finish(VoiceIntentParser.voicedCatalogMatch(query: canonical, in: items))
        }, onFailure: {
            finish(.failed)
        })
    }

    private func prepareVoiceSelection(_ selection: MusicSelection, stillCurrent: @escaping () -> Bool) async -> Int {
        guard selection.valid, stillCurrent(), !search.busy, !preparingSelection else { return 0 }
        cancelFlowSearch()
        preparingSelection = true
        defer {
            preparingSelection = false
            if !stillCurrent(), test.isPlaying, !search.isBusy { refillIfNeeded() }
        }
        let sourceArtist = selection.kind == .similar ? currentSong.map { VoiceIntentParser.normalize($0.artist) } : nil
        let candidates = selection.candidates.filter { VoiceIntentParser.normalize($0.artist) != sourceArtist }
        for (index, candidate) in candidates.prefix(3).enumerated() {
            guard stillCurrent(), !Task.isCancelled, !search.isBusy else { return 0 }
            guard let tracks = await readThemeCatalog(candidate.query, deadline: voice.playbackDeadline) else { return -1 }
            guard stillCurrent(), !Task.isCancelled else { return 0 }
            guard let track = ThemeRefill.match(candidate, in: tracks) else { continue }
            let added = installVoiceSelection(selection, confirmed: [track])
            if added > 0 {
                themeRefill.pending = Array(candidates.dropFirst(index + 1))
                return added
            }
        }
        return 0
    }

    private func installVoiceSelection(_ selection: MusicSelection, confirmed: [CatalogTrack]) -> Int {
        let oldTheme = activeMusicTheme
        let oldReserve = autoReserve
        activeMusicTheme = selection
        autoReserve = []
        let added = buildReserve(from: confirmed, target: 8)
        if added == 0 {
            activeMusicTheme = oldTheme
            autoReserve = oldReserve
        } else {
            trackSeed = nil
            artistStartPending = selection.kind == .artist
            themeRefill = ThemeRefill()
            if selection.kind != .album { themeRefill.seed(selection, sourceArtist: currentSong?.artist) }
            if selection.kind == .artist && confirmed.allSatisfy({ $0.matchesArtist(selection.label) }) {
                themeRefill.useOnlyArtist(selection.label)
            } else if selection.kind != .album {
                themeRefill.remember(confirmed, favorites: companyArtists)
            }
            let used = Set(excludedReferences.map(\.trackID))
            themeRefill.verifiedBacklog = Array(confirmed.filter { !used.contains($0.trackID) }.prefix(40))
            flow.succeed()
        }
        return added
    }

    private func readThemeCatalog(_ query: String, deadline: Double?) async -> [CatalogTrack]? {
        let budget = min(5, (deadline ?? .infinity) - ProcessInfo.processInfo.systemUptime)
        guard !search.isBusy, budget > 0 else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<[CatalogTrack]?, Never>) in
            var pending = true
            let complete: ([CatalogTrack]?) -> Void = { tracks in
                guard pending else { return }
                pending = false
                continuation.resume(returning: tracks)
            }
            let request = search.run(query, origin: .automatic, onResults: { complete($0) }, onFailure: {
                complete(self.search.automaticReport.stage == "empty" ? [] : nil)
            })
            DispatchQueue.main.asyncAfter(deadline: .now() + budget) {
                guard pending else { return }
                complete(nil)
                if let request { self.search.cancelAutomatic(ownedBy: request) }
            }
        }
    }

    private func commitTrackDirection(_ track: YandexTrackReference) {
        cancelFlowSearch()
        let row = spokenCatalogRows.first { $0.reference == track }
        let title = row?.title ?? currentSong?.title ?? metadata(for: track)?.title ?? ""
        let artist = row?.artist ?? currentSong?.artist ?? metadata(for: track)?.artist ?? ""
        let seed = row ?? CatalogTrack(albumID: track.albumID, trackID: track.trackID, title: title, artist: artist)
        artistStartPending = false
        trackSeed = seed
        activeMusicTheme = MusicSelection(kind: .track, label: title, candidates: [])
        autoReserve.removeAll()
        failedAutomaticTracks.removeAll()
        themeRefill.seedTrack(artist, credits: seed.creditedArtists)
        flow.succeed()
    }

    private func discoverThemeReserve() {
        #if DEBUG && targetEnvironment(simulator)
        if OneMusicLoginTest.usesMockPlayback && trackSeed != nil { return }
        #endif
        guard themeTask == nil, !search.isBusy, !showSearchPreview, autoReserve.count < SmartFlow.reserveTarget else { return }
        let owner = UUID()
        themeOwner = owner
        themeTask = Task { @MainActor in
            defer { if themeOwner == owner { themeTask = nil } }
            flowReason = "theme-refilling"
            voice.diagnosticTimeline.record(.musicRefill)
            for _ in 0..<3 {
                guard !Task.isCancelled, themeOwner == owner, stopReason != "pause", stopReason != "stopped",
                      !search.isBusy, autoReserve.count < SmartFlow.reserveTarget else { return }
                if !themeRefill.verifiedBacklog.isEmpty && (trackSeed == nil || !themeRefill.hasArtistQuery) {
                    let added = buildReserve(from: themeRefill.verifiedBacklog)
                    let used = Set(excludedReferences.map(\.trackID))
                    themeRefill.verifiedBacklog.removeAll { added == 0 || used.contains($0.trackID) }
                    if added > 0 {
                        flow.succeed()
                        flowReason = "theme-refilled"
                        finishFlowIfReady()
                        continue
                    }
                }
                guard let query = themeRefill.next() else {
                    if autoReserve.isEmpty {
                        if trackSeed != nil || activeMusicTheme?.kind == .era {
                            activeMusicTheme = nil
                            trackSeed = nil
                            themeTask = nil
                            flow.reopen()
                            discoverReserve()
                            return
                        }
                        flowReason = "theme-exhausted"
                        if flow.intent != nil { flow.exhaust() }
                    }
                    return
                }
                let started = ProcessInfo.processInfo.systemUptime
                let rows = await readThemeCatalog(query.text, deadline: flow.intent == nil ? nil : launchDeadline)
                guard !Task.isCancelled, themeOwner == owner else { return }
                guard let rows else {
                    if flow.intent != nil {
                        flow.cancelPlayback()
                        flowReason = "catalog-timeout"
                        flowErrorCategory = "timeout"
                    }
                    return
                }
                voice.diagnosticTimeline.record(.musicRefill, durationMs: Int((ProcessInfo.processInfo.systemUptime - started) * 1000))
                var accepted = query.confirmed(in: rows)
                if let seed = trackSeed {
                    accepted.removeAll { row in
                        row.trackID == seed.trackID ||
                        (VoiceIntentParser.normalize(row.title) == VoiceIntentParser.normalize(seed.title) &&
                         seed.creditedArtists.contains { row.matchesArtist($0) })
                    }
                    themeRefill.expandTrack(accepted.filter { row in
                        guard let ref = row.reference else { return false }
                        return !preferences.isExcluded(ref, title: row.title, artist: row.artist)
                    }, favorites: companyArtists, history: playbackLog.recentArtists)
                }
                let added = buildReserve(from: accepted, target: trackSeed == nil ? SmartFlow.reserveTarget : min(SmartFlow.reserveTarget, autoReserve.count + 2))
                if added > 0 {
                    let used = Set(excludedReferences.map(\.trackID))
                    let backlog = (trackSeed == nil ? [] : themeRefill.verifiedBacklog) + accepted
                    themeRefill.verifiedBacklog = Array(backlog.filter { !used.contains($0.trackID) }.prefix(40))
                    if case .topic = query { themeRefill.remember(accepted, favorites: companyArtists) }
                    if case .candidate = query, activeMusicTheme?.kind != .artist {
                        themeRefill.remember(accepted, favorites: companyArtists)
                    }
                    flow.succeed()
                    flowReason = "theme-refilled"
                    finishFlowIfReady()
                }
            }
            if autoReserve.isEmpty, flow.intent != nil {
                flow.cancelPlayback()
                flowReason = themeRefill.hasWork ? "theme-refill-no-match" : "theme-exhausted"
            }
        }
    }

    // MARK: - Native catalog search

    private func searchCatalog() {

        let text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        searchFocused = false
        // A manual submit wins over any pending automatic search.
        searchDebounce?.cancel()
        searchDebounce = nil

        guard !text.isEmpty else { return }

        showSearchPreview = false
        perform(.search(text))
    }

    /// UX-003: search as the person types. From two characters on, a short pause
    /// starts the existing catalog search automatically. The debounce task is
    /// replaced on every keystroke, so only the last pause runs; a shorter or
    /// unchanged query is ignored, so stale answers never overwrite a newer one.
    /// Music playback is untouched — the search runs in its own WebView.
    private func scheduleAutomaticSearch() {
        searchDebounce?.cancel()
        let raw = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count >= 2 else { return }
        searchDebounce = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            let text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2 else { return }
            // Only the latest stable query is searched: an automatic search that
            // was already superseded by more typing must not run.
            guard text == raw else { return }
            guard lastAutomaticSearch != text else { return }
            lastAutomaticSearch = text
            showSearchPreview = false
            perform(.search(text))
        }
    }

    private func playCatalogTrack(_ item: CatalogTrack) {
        clearSearchField()
        perform(.play(item))
    }

    private func enqueueCatalogTrack(_ item: CatalogTrack) {
        clearSearchField()
        perform(.enqueue(item))
    }

    /// P1: "Играть следующим". In a wave it places the single deferred order; in
    /// local mode it goes to the front of the +ONE queue.
    private func playNextCatalogTrack(_ item: CatalogTrack) {
        clearSearchField()
        perform(.enqueueNext(item))
    }

    private func clearSearchField() {
        searchFocused = false
        searchDebounce?.cancel()
        searchDebounce = nil
        lastAutomaticSearch = ""
        searchText = ""
        search.reset()
        showSearchPreview = false
    }

    /// The Play button. Resumes a paused track; otherwise starts a manual queue
    /// item or the automatic Smart Music Flow (one-touch).
    private func handlePlayButton() {
        if test.isPlaying || flow.intent != nil || queueNavigation.pending != nil {
            perform(.pause)
            return
        }
        if let cancelled = test.attempt, cancelled.result == .cancelled {
            perform(.playReference(cancelled.track))
            return
        }
        if let failed = test.failedWidgetStart {
            perform(.playReference(failed))
            return
        }
        if !trackEnded, test.playedSong != nil {
            perform(.resume)
            return
        }
        perform(.startFlow)
    }

    private var flowStatusMessage: String? {
        if test.failedWidgetStart != nil {
            return test.attempt?.result == .denied ? "Доступ отклонён. Проверь вход и нажми Play." : "Запуск не подтверждён. Нажми Play для повтора."
        }
        if test.isPlaying && (test.snapshot?.mediaMuted == true || test.snapshot?.mediaVolume == 0 || AVAudioSession.sharedInstance().outputVolume == 0) {
            return "Позиция меняется. Проверь звук плеера и громкость iPad."
        }
        if flow.intent != nil && !test.isPlaying { return "Подбираем музыку…" }
        guard flow.state == .exhausted || flowErrorCategory == "widget-start" || flowReason == "catalog-timeout" else { return nil }
        switch flowErrorCategory {
        case "filtered": return "В выдаче нет подходящих новых треков."
        case "empty": return "Яндекс Музыка не нашла треки для автоподбора."
        case "needsLogin": return "Для автоподбора нужно войти в Яндекс Музыку."
        case "widget-start": return "Виджет не подтвердил запуск трека."
        default:
            if let failure = CatalogSearchFailure(rawValue: flowErrorCategory) { return failure.message }
            return "Не удалось пополнить музыкальный резерв."
        }
    }

    private var searchBar: some View {

        HStack(spacing: 8) {

            Image(systemName: "magnifyingglass")
                .foregroundStyle(amber)

            TextField("Песня или исполнитель", text: $searchText)
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { searchCatalog() }
                .accessibilityIdentifier("music.search")

            if !searchText.isEmpty {
                Button {
                    clearSearchField()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .frame(width: 44,height: 44)
                .accessibilityIdentifier("music.search.clear")
            }

            Button("Найти") { searchCatalog() }
                .buttonStyle(.bordered)
                .disabled(searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }

        .padding(.horizontal, 10).frame(minHeight: 44)

        .background(
            Color.white.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 12)
        )

    }

    @ViewBuilder
    private var searchResults: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                switch search.state {
                case .idle:
                    EmptyView()

                case .loading:
                    HStack(spacing: 10) {
                        ProgressView().tint(amber)
                        Text("Ищем в Яндекс Музыке…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 40)

                case .empty:
                    Text("Ничего не найдено. Уточни запрос.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 40)

                case .needsLogin:
                    Text("Нужна авторизация Яндекс Музыки. Войди через «Сайт / Вход в Яндекс».")
                        .foregroundStyle(.secondary)
                        .padding(.top, 40)

                case let .failed(failure):
                    Text(failure.message)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 40)

                case let .results(items):
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {

                            Text(item.title)
                                .font(.headline)
                                .lineLimit(1)

                            if !item.artist.isEmpty {
                                Text(item.artist)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            HStack(spacing: 10) {

                                Button("Включить сейчас") { playCatalogTrack(item) }
                                    .buttonStyle(.borderedProminent)

                                Button("Играть следующим") { playNextCatalogTrack(item) }
                                    .buttonStyle(.bordered)

                                Button("В очередь") { enqueueCatalogTrack(item) }
                                    .buttonStyle(.bordered)
                            }
                            .font(.caption)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            Color.white.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 12)
                        )
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
        .scrollDismissesKeyboard(.interactively)
        // A tap on empty space outside the field and the result buttons closes
        // the keyboard. The gesture is simultaneous, so it never swallows the
        // taps on the result rows or their buttons, and it never clears the
        // results themselves.
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            if searchFocused { searchFocused = false }
        })
    }

    private var musicQueueSheet: some View {

        NavigationStack {

            Form {

                Section("Сейчас") {
                    if let song = currentSong { Text("\(song.artist) — \(song.title)") }
                    else { Text("Воспроизведение не началось") }
                }

                Section("Очередь +ONE") {

                    if musicQueue.tracks.isEmpty {
                        Text("Очередь пуста")
                    }

                    ForEach(musicQueue.tracks, id: \.self) { track in

                        VStack(alignment: .leading, spacing: 2) {

                            Text(metadata(for: track)?.title ?? "Трек Яндекс Музыки")
                                .font(.body)

                            Text(metadata(for: track)?.artist ?? "\(track.albumID):\(track.trackID)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { perform(.playReference(track)) }
                        .accessibilityIdentifier("queue.track")
                        .swipeActions {
                            Button("Удалить", role: .destructive) { perform(.removeQueueItem(track)) }
                        }
                    }
                    .onMove { offsets, destination in
                        guard let from = offsets.first else { return }
                        perform(.moveQueueItem(from: from, to: destination))
                    }
                }

                Section("Автоматический резерв") {
                    if let theme = activeMusicTheme { Text("Тема: " + theme.label) }
                    if preparingSelection || flow.isDiscovering || themeTask != nil { ProgressView("Проверяю каталог") }
                    if autoReserve.isEmpty { Text(activeMusicTheme == nil ? "Резерв пуст" : "Подборка закончилась") }
                    ForEach(autoReserve, id: \.track) { item in
                        Button("\(item.artist ?? "Исполнитель не указан") — \(item.title ?? "Трек")") { perform(.playReference(item.track)) }
                            .swipeActions {
                                Button("Удалить", role: .destructive) { autoReserve.removeAll { $0.track == item.track } }
                            }
                    }
                    if !autoReserve.isEmpty {
                        Button("Очистить автоматический резерв", role: .destructive) { autoReserve = [] }
                    }
                }
                Section("Ссылка на трек") {

                    TextField("Вставь ссылку из «Поделиться»", text: $queueInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("queue.trackLink")

                    if let track = YandexTrackReference(queueInput) {
                        Button("Открыть в плеере") {
                            perform(.playReference(track))
                            queueInput = ""
                        }
                        Button("Добавить в конец очереди") {
                            editQueue { $0.add(track) }
                            queueInput = ""
                        }
                    } else if !queueInput.isEmpty {
                        Text("Нужна ссылка на отдельный трек Яндекс Музыки.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Далее")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { EditButton() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { showsMusicPanel = false }
                }
            }
        }
    }

    // MARK: - Buttons

    private func controlButton(
        _ icon: String,
        _ label: String,
        primary: Bool = false,
        action: @escaping () -> Void
    ) -> some View {

        Button(action: action) {

            OneIcon(name: icon == "backward.end.fill" ? "previous" :
                    icon == "forward.end.fill" ? "next" : icon == "pause.fill" ? "pause" : "play",
                    size: primary ? 32 : 24, state: .active)

                .frame(
                    width: primary ? 58 : 46,
                    height: primary ? 58 : 46
                )

                .foregroundStyle(
                    primary ? wine : amber
                )

                .background(
                    primary ? OneDesign.Palette.surfaceWine : Color.white.opacity(0.06),
                    in: Circle()
                )
        }

        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Local music visual

    private var cover: String {
        let titles = ["MusicCoverNightDrive", "MusicCoverSummerNights", "MusicCoverNightParty", "MusicCoverOldSchool"]
        let seed = currentSong?.title.utf8.reduce(0) { ($0 + Int($1)) % titles.count } ?? 1
        return titles[seed]
    }

    private var mascot: String {
        if voice.captureEngineRunning && voice.isCapturing { return "listening" }
        if voice.state == .thinking { return "thinking" }
        if voice.state == .speaking && voice.diagnostics.synthesis.hasPrefix("started") {
            return "speaking"
        }
        if case .error = voice.state { return "confused" }
        if !reaction.isEmpty { return reaction }
        if screen == .entertainment { return entertainment.phase == .playing ? "host" : "party" }
        if test.isPlaying {
            switch cover {
            case "MusicCoverNightParty": return "dancing"
            case "MusicCoverOldSchool": return "dj"
            default: return "music"
            }
        }
        return "idle"
    }

    private var sceneBackdrop: some View {
        let name = screen == .karaoke ? "background-karaoke" :
            (screen == .entertainment ? "background-entertainment" : "background-music")
        return wine.overlay {
            GeometryReader { size in
                Image(name).resizable().scaledToFill()
                    .frame(width: size.size.width, height: size.size.height)
                    .clipped().opacity(screen == .karaoke ? 0.14 : 0.31)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    private func endEvening() {
        wakeWord.setEnabled(false)
        hostProactive = false
        voice.finishEvening()
        roster.end()
        entertainment = EntertainmentEngine()
        screen = .music
        clearSearchField()
        test.showOriginal = false
        reaction = "goodbye"
    }

    // MARK: - Favorite button

    private var likeButton: some View {

        Button {
            perform(.setTrackPreference(liked: currentPreference != .liked))

        } label: {

            OneIcon(name: currentPreference == .liked ? "heart-fill" : "heart", size: 28,
                    state: currentPreference == .liked ? .active : .normal)
            .frame(width: 44, height: 44)
        }

        .buttonStyle(.plain)

        .disabled(currentSong == nil)

        .accessibilityLabel(
            currentPreference == .liked
                ? "Убрать лайк +ONE"
                : "Поставить лайк +ONE"
        )
    }

    private var dislikeButton: some View {
        let excluded = currentPreference == .disliked
        return Button {
            guard let song = currentSong else { return }
            if excluded { preferences.clearExclusion(track: preferenceTrack, song: song) }
            else { perform(.dislike) }
        } label: {
            Image(systemName: excluded ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                .font(.title2)
                .foregroundStyle(excluded ? Color(red: 0.72, green: 0.34, blue: 0.43) : Color.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(currentSong == nil)
        .accessibilityLabel(excluded ? "Снять дизлайк +ONE" : "Поставить дизлайк +ONE")
        .accessibilityIdentifier("music.dislike")
    }

    // MARK: - Music screen

    /// A clear, honest recording indicator: a static ring around the
    /// microphone while +ONE is listening. It deliberately avoids a looping
    /// animation, which would keep the UI busy and is not a real "AI" signal.
    private var voiceListeningRing: some View {
        Circle()
            .stroke(amber.opacity(0.7), lineWidth: 3)
            .frame(width: 72, height: 72)
            .allowsHitTesting(false)
    }

    /// The Plusik area. It shows the host name, the honest voice state, the
    /// microphone button, the interim recognized phrase and the short answer.
    private var displayedReply: String {
        #if DEBUG && targetEnvironment(simulator)
        if OneMusicLoginTest.usesMockPlayback && ProcessInfo.processInfo.arguments.contains("--short-player") {
            return String(repeating: "Длинный ответ ведущего. ", count: 15)
        }
        #endif
        if voice.state == .cancelled || voice.isCapturing || voice.state == .thinking { return "" }
        #if DEBUG && targetEnvironment(simulator)
        if OneMusicLoginTest.usesMockPlayback { return voice.answer }
        #endif
        if voice.answer.isEmpty && reaction == "welcome" { return "Привет! Что послушаем?" }
        return voice.answer
    }

    private var replyBubble: some View {
        VStack(spacing: 0) {
            HStack {
                Text(displayedReply).font(.callout).lineLimit(2)
                    .accessibilityIdentifier("voice.answer")
                if displayedReply.count > 38 {
                    Button { expandedReply = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44,height: 44)
                    }.accessibilityLabel("Прочитать целиком")
                }
            }
            .padding(8).foregroundStyle(OneDesign.Palette.textPrimary)
            .background(OneDesign.Palette.surfaceWine, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(amber.opacity(0.4)))
            Rectangle().fill(OneDesign.Palette.surfaceWine).frame(width: 14,height: 14)
                .rotationEffect(.degrees(45)).offset(y: -7)
        }
        .transition(.opacity)
        .sheet(isPresented: $expandedReply) {
            NavigationStack {
                ScrollView { Text(displayedReply).oneType(.body).padding(24) }
                    .navigationTitle("Плюсик").toolbar { Button("Готово") { expandedReply = false } }
            }
        }
    }

    private var plusikArea: some View {
        VStack(spacing: 6) {
            Text("Плюсик").oneType(.control).foregroundStyle(amber)
            if localTTSEnabled && voice.activeEngine == "Apple" {
                Text("Дмитрий не активен · резервный голос Apple").font(.caption).foregroundStyle(amber)
            }
            if !displayedReply.isEmpty { replyBubble }
            SceneArt(name: "mascot_" + mascot)
                .frame(maxHeight: 280).layoutPriority(-1)
                .shadow(color: amber.opacity(0.24), radius: 14)

            Text(voice.captureEngineRunning && voice.isCapturing ? "● Запись" :
                 (voice.state.isBusy || !wakeWord.enabled ? voice.state.label : voice.partyCapture.label))
                .lineLimit(2)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("voice.state")

            ZStack {
                if voice.isRecognizing { voiceListeningRing }
                Button(action: toggleVoice) {
                    Image(systemName: voice.state.isBusy ? "mic.slash.fill" : "mic.fill")
                        .font(.title2)
                        .foregroundStyle(wine)
                        .frame(width: 58, height: 58)
                        .background(amber, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(voice.buttonLabel)
                .accessibilityIdentifier("voice.button")
            }
            .frame(height: 66)

            if !voice.recognizedText.isEmpty {
                Text(voice.recognizedText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("voice.transcript")
            }

        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: displayedReply)
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var musicPlayerContent: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 0)

            HStack(spacing: 12) {
                Text(
                    test.snapshot?.track ??
                    (
                        test.ready
                            ? (test.isTrackWidget ? "Трек Яндекс Музыки" : "")
                            : "Загрузка…"
                    )
                )
                .oneType(.trackTitle).minimumScaleFactor(0.55)
                .lineLimit(2)
                .accessibilityIdentifier("player.title")
                likeButton
                dislikeButton
            }
            // UX-001/002: the player shows only the real title, artist and
            // controls. The fabricated "Origins"/"Imagine Dragons" placeholder
            // and the always-on descriptive status line ("Музыкальный плеер")
            // were removed as visual noise. A single honest cue remains for the
            // truly empty state, and a widget track whose metadata is not parsed
            // stays label-less.
            if let artist = test.snapshot?.artist, !artist.isEmpty {
                Text(artist)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("player.artist")
            }
            if currentSong == nil && test.ready {
                Text("Найди песню выше или нажми Play.")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var musicScreen: some View {

        GeometryReader { proxy in
            let wide = proxy.size.width >= 720
            Group {
                if search.state != .idle || searchFocused {
                    ZStack {
                        // The music player stays behind, dimmed and slightly
                        // blurred, so it is obvious the music is still playing,
                        // while the field and the results stay sharp on top.
                        // It never intercepts a tap.
                        musicPlayerContent
                            .blur(radius: 3)
                            .opacity(0.3)
                            .allowsHitTesting(false)
                        searchResults
                    }
                } else {
                    HStack(spacing: 0) {
                        // UX-001/002: no track cover and no fallback artwork in
                        // the main player. The title, artist, progress, time and
                        // controls carry the state; the layout no longer reserves
                        // an empty square container for a removed image.
                        VStack(spacing: 8) {
                            musicPlayerContent
                            playerControls.fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                            compactVolume.layoutPriority(1)
                        }
                        .frame(maxWidth: .infinity)
                        Divider().background(Color.white.opacity(0.08))
                        VStack {
                            plusikArea
                            Button {
                                musicPanel = .queue
                                showsMusicPanel = true
                            } label: {
                                Label("Далее · \(musicQueue.tracks.count + autoReserve.count)", systemImage: "list.bullet")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("music.upNext")
                            .layoutPriority(1)
                            .padding(.horizontal, 10)
                        }
                            .frame(width: wide ? proxy.size.width * 0.29 : proxy.size.width * 0.39)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A simultaneous tap on empty space closes the keyboard without
            // swallowing taps on the mic button, the lyrics or any control, and
            // without clearing the visible results.
            .simultaneousGesture(
                TapGesture().onEnded { if searchFocused { searchFocused = false } }
            )
        }
        .padding(.vertical, 12)
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity
        )
    }

    /// The compact system volume control. It is the standard MPVolumeView, so it
    /// reflects the real system volume and follows the hardware buttons, but it
    /// is deliberately narrower than the seek bar so the two are not confused.
    private var compactVolume: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
                .font(.caption)
                .foregroundStyle(.secondary)

            SystemVolumeControl(tint: amber)
                .frame(width: 220, height: 36)

            Image(systemName: "speaker.wave.3.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("music.volume")
    }

    // MARK: - Karaoke content

    @ViewBuilder
    private var karaokeContent: some View {

        if currentSong == nil {

            message(
                "Включи музыку",
                detail: "Текст появится автоматически",
                icon: "music.note"
            )

        } else if karaoke.song != currentSong || karaoke.album != currentAlbum ||
                    karaoke.loading {

            VStack(spacing: 15) {

                ProgressView()
                    .tint(amber)
                    .scaleEffect(1.3)

                Text("Ищем текст песни…")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity
            )

        } else if let error = karaoke.error {

            VStack(spacing: 18) {

                message(
                    "Текст не загрузился",
                    detail: error,
                    icon: "wifi.exclamationmark"
                )

                Button("Повторить запрос") {

                    retryLyrics += 1
                }

                .buttonStyle(.bordered)
                .padding(.bottom, 12)
            }

        } else if let document = karaoke.document {

            switch document.mode {

            case .words, .lines:

                TimelineView(
                    .periodic(from: .now, by: 0.1)
                ) { _ in

                    let position = max(
                        0,
                        (test.clock.current() ?? 0) +
                        karaoke.offset
                    )

                    SyncedLyricsView(
                        document: document,
                        position: position,
                        accent: amber,
                        translations: karaoke.translatedLines
                    )

                    .id(document.recordID)
                }
                .modifier(KaraokeTranslationTask(store: karaoke))

            case .plain:

                PlainLyricsView(
                    document: document,
                    translations: karaoke.translatedLines,
                    translatePending: karaoke.isTranslating
                )
                .modifier(KaraokeTranslationTask(store: karaoke))

            case .instrumental:

                message(
                    "Инструментальная композиция",
                    detail: "В этой записи нет вокального текста",
                    icon: "waveform"
                )

            case .unavailable:
                VStack(spacing: 18) {
                    message(
                        "Текст пока не найден",
                        detail: "Музыка продолжает играть",
                        icon: "text.alignleft"
                    )
                    Button("Повторить запрос") { retryLyrics += 1 }
                        .buttonStyle(.bordered)
                        .padding(.bottom, 12)
                }
            }

        } else {

            message(
                "Ожидаем текст",
                detail: "LRCLIB",
                icon: "text.alignleft"
            )
        }
    }

    private func message(
        _ title: String,
        detail: String,
        icon: String
    ) -> some View {

        VStack(spacing: 14) {

            Image(systemName: icon)
                .font(.system(size: 36))
                .foregroundStyle(amber)

            Text(title)
                .font(.title2.bold())

            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }

        .padding(24)

        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity
        )
    }

    // MARK: - Karaoke screen

    private var karaokeScreen: some View {

        VStack(spacing: 6) {

            HStack {

                Spacer(minLength: 44)

                VStack(spacing: 5) {

                    Text(
                        test.snapshot?.track ??
                        "Караоке"
                    )

                    .font(.title2.bold())
                    .lineLimit(1)

                    Text(
                        test.snapshot?.artist ?? ""
                    )

                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }

                .frame(maxWidth: .infinity)

                likeButton
            }

            .padding(.horizontal, 16)
            .padding(.top, 12)

            if karaoke.song == currentSong,
               karaoke.album == currentAlbum,
               let document = karaoke.document {

                HStack(spacing: 8) {

                    Text(document.mode.rawValue)
                        .font(.caption2)
                        .foregroundStyle(amber)

                    if karaoke.isTranslating {
                        Text("· Переводим…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            karaokeContent

            // Technical calibration only.
            // Positive offset advances the lyrics.

            HStack(spacing: 14) {

                Button {

                    karaoke.adjustOffset(-0.25)

                } label: {

                    Label(
                        "Позже",
                        systemImage: "minus.circle"
                    )
                }

                Text(
                    String(
                        format: "%+.2f с",
                        karaoke.offset
                    )
                )

                .font(.caption.monospacedDigit())

                Button {

                    karaoke.adjustOffset(0.25)

                } label: {

                    Label(
                        "Раньше",
                        systemImage: "plus.circle"
                    )
                }

                Button("Сброс") {

                    karaoke.resetOffset()
                }

                .font(.caption)
            }

            .font(.caption)
            .buttonStyle(.bordered)
            .padding(.bottom, 6)
        }

        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity
        )

    }

    // MARK: - Shared playback controls

    private var playerControls: some View {

        VStack(spacing: 8) {

            OneSeekBar(
                clock: test.clock,
                song: currentSong,
                pendingPosition: test.pendingPosition,
                enabled: test.canSeek,
                accent: amber,

                onSeek: { position, song in
                    transportRevision += 1
                    test.seek(
                        to: position,
                        song: song
                    )
                }
            )

            .id(currentSong)
            .frame(maxWidth: 620)

            if test.pendingPosition != nil {

                Text("Ожидаем новую позицию…")
                    .font(.caption2)
                    .foregroundStyle(amber)
            }

            // BUG-012: the transport button reflects the real, confirmed state.
            // A pause glyph appears only after WebKit confirms a playing track.
            // While a start is merely pending (requested but not yet confirmed)
            // the control honestly offers to cancel/repeat instead of pretending
            // there is something to pause.
            let confirmedPlaying = test.isPlaying
            let pendingStart = queueNavigation.pending != nil || flow.intent != nil
            let transportIcon = confirmedPlaying ? "pause.fill" : (pendingStart ? "stop.fill" : "play.fill")
            let transportLabel = confirmedPlaying
                ? "Пауза"
                : (pendingStart
                    ? "Запуск не подтверждён. Отменить"
                    : (test.failedWidgetStart != nil ? "Повторить запуск" : "Воспроизвести"))

            HStack(spacing: 26) {

                controlButton(
                    "backward.end.fill",
                    "Предыдущий трек"
                ) {

                    perform(.previous)
                }

                controlButton(
                    transportIcon,
                    transportLabel,
                    primary: true
                ) {

                    recoveryNotice = nil
                    handlePlayButton()
                }

                controlButton(
                    "forward.end.fill",
                    "Следующий трек"
                ) {
                    perform(.next)
                }
            }

            .disabled(
                (flow.intent == nil && queueNavigation.pending == nil) &&
                test.failedWidgetStart == nil && test.attempt?.result != .cancelled && (!test.ready || !test.isPlaybackReady || test.busy)
            )

            if let message = flowStatusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let wave {
                Text(wave.sourceLabel)
                    .font(.caption2)
                    .foregroundStyle(amber)
                    .accessibilityIdentifier("wave.source")
            }
            if test.snapshot?.mediaVolume == 0, test.snapshot?.mediaMuted == false,
               test.snapshot?.mediaPaused == false, stopReason != "pause", stopReason != "stopped" {
                Button("Восстановить звук") { test.repairLevel() }
                    .accessibilityIdentifier("music.repair")
            }
            if wave != nil && waveStartState != "position-moving" && stopReason != "pause" && stopReason != "stopped" {
                Button("Подтвердить запуск в Яндексе") { test.showOriginal = true }
                Button("Стабильный режим") {
                    useStableMode(reason: "wave-unconfirmed")
                    localSelection()
                }
            }
            if let recoveryNotice {
                Text(recoveryNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        .padding(.horizontal, 20)
    }

    // MARK: - Navigation tabs

    private var tabBar: some View {

        HStack(spacing: 12) {

            ForEach(
                OneScreen.allCases,
                id: \.self
            ) { tab in

                Button {

                    if tab == .music { clearSearchField() }
                    if tab == .entertainment {
                        test.showOriginal = false
                        showSearchPreview = false
                    }
                    screen = tab

                } label: {

                    HStack(spacing: 8) {

                        OneIcon(name: tab == .music ? "music" : tab == .karaoke ? "karaoke" : "games", size: 26, state: screen == tab ? .active : .off)

                        Text(tab.rawValue)
                            .oneType(.control)
                    }

                    .foregroundStyle(
                        screen == tab
                            ? amber
                            : Color.white.opacity(0.45)
                    )

                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)

                    .background(

                        screen == tab
                            ? amber.opacity(0.13)
                            : Color.white.opacity(0.035),

                        in: RoundedRectangle(
                            cornerRadius: 14
                        )
                    )
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(screen == tab ? amber : OneDesign.Palette.border))
                    .contentShape(Rectangle())
                }

                .buttonStyle(.plain)
                .accessibilityIdentifier(tab == .music ? "tab.music" : (tab == .karaoke ? "tab.karaoke" : "tab.entertainment"))
            }
        }
    }

    // MARK: - Settings

    private var topBar: some View {

        HStack {

            Image("BrandLogo").resizable().scaledToFit().frame(maxWidth: 122, maxHeight: 48)
                .shadow(color: amber.opacity(0.25), radius: 8)
                .accessibilityLabel("+ONE 11.0.1")
            Button { guestsOpen = true } label: {
                HStack(spacing: -9) {
                    ForEach(roster.guests.prefix(3)) { guest in
                        GuestBadge(guest: guest, photo: roster.photos[guest.id])
                    }
                    Image(systemName: "person.badge.plus").frame(width: 44, height: 44)
                }
            }.accessibilityLabel("Гости").accessibilityIdentifier("evening.guests")
            if voice.state.isBusy { voiceStrip }
            else if !roster.active {
                Button("Начать вечер") {
                    roster.active = true
                    reaction = "welcome"
                    if !test.isPlaying && screen == .music && flow.intent == nil && queueNavigation.pending == nil { handlePlayButton() }
                }.buttonStyle(.bordered)
            }
            if inlineSearch { searchBar.frame(minWidth: 270) } else { Spacer(minLength: 0) }
            Button { historyOpen = true } label: {
                OneIcon(name: "history").frame(width: 44, height: 44)
            }.accessibilityLabel("История")
            Button { musicPanel = .queue; showsMusicPanel = true } label: {
                OneIcon(name: "queue").frame(width: 44, height: 44)
            }.accessibilityLabel("Очередь").accessibilityIdentifier("topbar.queue")

            Button(action: toggleVoice) {
                OneIcon(name: voice.state.isBusy ? "mic-off" : "mic", size: 28,
                        state: voice.captureEngineRunning ? .active : .normal)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(voice.buttonLabel)
            .accessibilityIdentifier("topbar.voice")



            if wakeWord.enabled && !voice.state.isBusy {
                Label(voice.state.isBusy ? voice.state.label : voice.partyCapture.label,
                      systemImage: voice.partyCapture == .wakeReady || voice.partyCapture == .followUp || voice.isCapturing
                        ? "mic.fill" : "mic.slash")
                    .font(.caption)
                    .foregroundStyle(amber)
            }

            Button(
                test.showOriginal
                    ? "Скрыть Яндекс"
                    : "Открыть Яндекс"
            ) {

                test.toggleOriginal()
            }

            .font(.caption)
            .buttonStyle(.bordered)
            .tint(amber)

            Button {
                musicPanel = .settings
                showsMusicPanel = true
            } label: {
                OneIcon(name: "settings").frame(width: 44, height: 44)
            }
            .foregroundStyle(amber)
            .accessibilityLabel("Настройки")
            .accessibilityIdentifier("settings.menu")
        }
    }

    private var playbackStatus: String {
        if voiceRecovering { return "Возобновление" }
        if recoveryNotice != nil { return "Проверь плеер" }
        if !test.ready { return "Загрузка" }
        switch test.playbackObservation {
        case .playing: return "Играет"
        case .paused: return "Пауза"
        case .buffering: return "Буферизация"
        case .seeking: return "Перемотка"
        case .ended: return "Завершено"
        case .uncertain: return "Проверка плеера"
        default: return "Готово"
        }
    }

    private var settingsPanel: some View {
        NavigationStack {
            Form {
                Button("Сайт / Вход в Яндекс") {
                    showsMusicPanel = false
                    queueNavigation.leaveWidget()
                    test.openMusic()
                }
                Button("Поиск и очередь") { musicPanel = .queue }
                NavigationLink("Резервная копия") { LocalBackupView(snapshot: localBackup, apply: importBackup) }
                Button("Тестовый альбом") {
                    showsMusicPanel = false
                    queueNavigation.leaveWidget()
                    test.openAlbum()
                }
                Button("Назад") {
                    showsMusicPanel = false
                    queueNavigation.leaveWidget()
                    test.back()
                }
                .disabled(!test.canGoBack)
                Button("Обновить Яндекс") {
                    showsMusicPanel = false
                    queueNavigation.cancelPending()
                    test.reload()
                }
                Button(showDiagnostics ? "Скрыть диагностику" : "Показать диагностику") {
                    showsMusicPanel = false
                    showDiagnostics.toggle()
                    if !showDiagnostics { showSearchPreview = false }
                }
                Button("Повторить загрузку текста") {
                    showsMusicPanel = false
                    retryLyrics += 1
                }
                diagnosticExportSection
                Section("Музыкальный режим") {
                    Picker("Режим", selection: Binding(get: { experimentalWave }, set: { value in
                        if value { experimentalWave = true }
                        else { useStableMode(reason: "settings") }
                    })) {
                        Text("Стабильный").tag(false)
                        Text("Яндекс Волна · эксперимент").tag(true)
                    }
                    .accessibilityIdentifier("music.mode")
                    Text(waveStatusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(experimentalWave ? "Волна по текущей песне" : "Подборка по текущей песне") {
                        showsMusicPanel = false
                        perform(.waveByTrack)
                    }
                    .accessibilityIdentifier("wave.byTrack")
                    Button(experimentalWave ? "Моя волна" : "Моя подборка") {
                        showsMusicPanel = false
                        perform(.wavePersonal)
                    }
                    .accessibilityIdentifier("wave.personal")
                    Button(experimentalWave ? "Волна компании" : "Подборка компании") {
                        showsMusicPanel = false
                        perform(.waveCompany)
                    }
                    .accessibilityIdentifier("wave.company")
                    Button(experimentalWave ? "Волна по эпохе (90-е)" : "Подборка 90-х") {
                        showsMusicPanel = false
                        perform(.waveEra("музыка 90-х"))
                    }
                    .accessibilityIdentifier("wave.era")
                    if deferredOrder != nil {
                        Text("Отложенный заказ: \(deferredOrder?.artist ?? "") — \(deferredOrder?.title ?? "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if wave != nil {
                        Button("Вернуться к локальной подборке") {
                            showsMusicPanel = false
                            perform(.leaveWave)
                        }
                        .accessibilityIdentifier("wave.leave")
                    }
                }
                Section("Голос Плюсика") {
                    NavigationLink("Интеллект Плюсика") { aiConfiguration }
                    NavigationLink("Характер Плюсика") { personalityConfiguration }
                    NavigationLink("Голос и продолжение разговора") { speechConfiguration }
                    wakeWordSection
                    Button("Проверить голос") {
                        showsMusicPanel = false
                        voice.testVoice()
                    }
                    .disabled(voice.state.isBusy || voiceRecovering)
                    Toggle("Разрешить сетевую обработку речи", isOn: $allowNetworkRecognition)
                        .onChange(of: allowNetworkRecognition) { _, value in
                            UserDefaults.standard.set(value, forKey: "plusone.voice.networkConsent")
                        }
                    Picker("Микрофон", selection: $microphoneProcessing) {
                        ForEach(MicrophoneProcessing.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .onChange(of: microphoneProcessing) { _, value in
                        value.store()
                    }
                    .accessibilityIdentifier("voice.microphoneProcessing")
                    Text(microphoneProcessing.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Скопировать отчёт голоса") {
                        UIPasteboard.general.string = voice.report
                    }
                }
                Section("Исключённые композиции (\(preferences.exclusions.count))") {
                    if preferences.exclusions.isEmpty {
                        Text("Исключённых композиций пока нет")
                    }
                    ForEach(preferences.exclusions.keys.sorted(), id: \.self) { key in
                        if let item = preferences.exclusions[key] {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(item.title)
                                    Text(item.artist).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Вернуть в подбор") { preferences.removeExclusion(key) }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Вернуть в подбор: \(item.title)")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Настройки")
            .fileExporter(isPresented: $exportingDiagnostics, document: diagnosticDocument,
                          contentType: .json, defaultFilename: diagnosticFilename) { result in
                diagnosticDocument = nil
                if case .failure = result { diagnosticExportFailed = true }
            }
            .alert("Не удалось сохранить диагностику", isPresented: $diagnosticExportFailed) {
                Button("OK", role: .cancel) {}
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { showsMusicPanel = false }
                }
            }
        }
    }

    private var speechConfiguration: some View {
        Form {
            Section("Продолжение разговора") {
                Picker("Ожидание после ответа", selection: $followUpSeconds) {
                    ForEach([5, 10, 15, 20], id: \.self) { Text("\($0) сек.").tag($0) }
                }
            }
            Section("Ведущий вечера") {
                Text("Озвучка · " + voice.activeEngine)
                Toggle("Плюсик может предложить тост, шутку или игру", isOn: $hostProactive)
                Text("Плюсик сам предложит тост, шутку или игру примерно через час активного вечера, а дальше — каждые 20–30 минут, всегда в паузе и без фоновых запросов к модели. Молчание просто пропускает момент, отказ отключает предложения до конца вечера. Прямой запрос «предложи тост» работает сразу.")
                    .font(.footnote)
            }
            Section("Русские голоса на iPad") {
                Picker("Голос", selection: $selectedVoice) {
                    Text("Автоматически").tag("")
                    ForEach(SpeechSynthesisService.russianVoices, id: \.identifier) {
                        Text(SpeechSynthesisService.voiceLabel($0)).tag($0.identifier)
                    }
                    if !selectedVoice.isEmpty && !SpeechSynthesisService.russianVoices.contains(where: { $0.identifier == selectedVoice }) {
                        Text("Недоступен · используется системный голос").tag(selectedVoice)
                    }
                }
                Slider(value: $speechRate, in: 0.85...1.2, step: 0.05) { Text("Скорость речи") }
                Slider(value: $speechPitch, in: 0.9...1.15, step: 0.05) { Text("Высота голоса") }
                if let label = voice.activeVoiceLabel { Text(label).font(.caption) }
                Button("Прослушать фразу") { voice.previewVoice() }.disabled(voice.state.isBusy)
                Button("Сбросить настройки голоса") { selectedVoice = ""; speechRate = 1; speechPitch = 1 }
                Text("Дополнительные голоса можно загрузить в системных настройках Универсального доступа, если они доступны для русского языка.").font(.footnote)
            }
            Section("Локальный голос Дмитрий") {
                Toggle("Использовать локальный голос", isOn: $localTTSEnabled)
                Text(localVoiceStatus).font(.footnote)
                Text("Голос Дмитрий работает на устройстве без сети. Переключатель применяется после перезапуска приложения.").font(.caption)
            }
        }
        .navigationTitle("Голос Плюсика")
    }

    private var localVoiceStatus: String {
        switch LocalVoiceSynthesis.availability() {
        case .ready:
            return voice.activeEngine == "Apple" ? "Сейчас говорит Apple. Для смены голоса перезапусти приложение." : "Дмитрий готов · \(LocalVoiceSpec.dmitri.voiceIdentifier)"
        case .unavailable(let reason):
            switch reason {
            case "runtime-missing": return "Локальный движок не собран в этой сборке. Используется системный голос."
            case "model-missing": return "Модель Дмитрия не найдена в приложении. Используется системный голос."
            default: return "Модель Дмитрия не совпадает с утверждённой (\(reason)). Используется системный голос."
            }
        }
    }

    private var aiConfiguration: some View {
        Form {
            Section("Провайдер") {
                Picker("Режим", selection: $aiSettings.enabled) {
                    Text("Без облачного ИИ").tag(false)
                    Text("RouterAI · свой ключ").tag(true)
                }
                if aiSettings.enabled {
                    Text("После обращения сложный запрос и короткий контекст передаются в RouterAI. Запросы оплачиваются из твоего баланса.")
                        .font(.footnote)
                }
            }
            Section("Ключ RouterAI") {
                Text(aiSettings.hasKey ? "Ключ сохранён в Связке ключей" : "Ключ не сохранён")
                Group {
                    if showAIKey { TextField("Введи новый ключ", text: $aiKeyDraft) }
                    else { SecureField("Введи новый ключ", text: $aiKeyDraft) }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
                Toggle("Показать при редактировании", isOn: $showAIKey)
                HStack {
                    Button("Сохранить") {
                        aiSettings.save(aiKeyDraft)
                        aiKeyDraft = ""
                        showAIKey = false
                    }.disabled(aiKeyDraft.isEmpty)
                    Button("Удалить", role: .destructive) {
                        aiSettings.remove()
                        aiKeyDraft = ""
                        showAIKey = false
                    }.disabled(!aiSettings.hasKey)
                }
                .buttonStyle(.borderless)
                Text("Для +ONE подойдёт отдельный ключ с ограничением расходов в RouterAI.").font(.footnote)
            }
            Section("Основная модель") {
                Text("Активная: " + aiSettings.activeModelLabel)
                Picker("Основная", selection: $aiSettings.model) {
                    ForEach(PlusikModelCatalog.builtIn) { Text($0.title).tag($0.id) }
                }
                TextField("Идентификатор модели", text: $aiSettings.model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !aiSettings.recentModels.isEmpty {
                    Menu("Недавно использованные") {
                        ForEach(aiSettings.recentModels, id: \.self) { id in Button(id) { aiSettings.model = id } }
                    }
                }
                Button(aiSettings.checking ? "Проверяю…" : "Загрузить каталог моделей") {
                    aiSettings.check()
                }
                .disabled(!aiSettings.hasKey || aiSettings.checking)
                Text(aiSettings.status)
                Button("Проверить выбранную модель") { showModelProbeConsent = true }
                    .disabled(!aiSettings.configured || aiSettings.checking)
            }
            Section("Резервная модель") {
                Picker("Резерв", selection: $aiSettings.fallbackModel) {
                    Text("Не переключать").tag("")
                    ForEach(PlusikModelCatalog.fallbackOptions, id: \.self) { id in
                        Text(PlusikModelCatalog.title(id)).tag(id)
                    }
                }
                if !aiSettings.fallbackReason.isEmpty {
                    Text(aiSettings.fallbackReason).font(.footnote)
                } else {
                    Text("При сетевой ошибке основной модели один раз отвечает резервная, затем — локальный режим. Запросов в фоне нет.")
                        .font(.footnote)
                }
            }
            .disabled(voice.state.isBusy)
            if !aiSettings.models.isEmpty {
                Section("Каталог RouterAI") {
                    TextField("Найти модель", text: $modelFilter).textInputAutocapitalization(.never)
                    ForEach(AISettings.filteredModels(aiSettings.models, search: modelFilter), id: \.self) { id in
                        Button(id) { aiSettings.model = id }
                    }
                }
            }
            Section("Расход") {
                Text("Сеанс. " + aiSettings.sessionUsage.summary)
                Text("Месяц. " + aiSettings.monthUsage.summary)
                Text("Стоимость недоступна. Серверный лимит задаётся в RouterAI.")
            }
        }
        .navigationTitle("Интеллект Плюсика")
        .tint(amber)
        .confirmationDialog("Проверить модель RouterAI?", isPresented: $showModelProbeConsent, titleVisibility: .visible) {
            Button("Отправить тестовый запрос") { aiSettings.checkModel() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Будет отправлен один короткий запрос. RouterAI может списать стоимость из твоего баланса.")
        }
        .onDisappear { aiKeyDraft = ""; showAIKey = false }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { aiKeyDraft = ""; showAIKey = false }
        }
        .overlay {
            if scenePhase != .active { Color.black.ignoresSafeArea().accessibilityHidden(true) }
        }
    }

    private var personalityConfiguration: some View {
        Form {
            Section("Характер") {
                Picker("Характер", selection: Binding(
                    get: { aiSettings.personality.character },
                    set: { aiSettings.setCharacter($0) })) {
                    ForEach(PlusikCharacter.allCases) { Text($0.title).tag($0) }
                }
                Text(aiSettings.personality.character.summary).font(.footnote)
            }
            Section("Ненормативная лексика") {
                Picker("Мат", selection: Binding(
                    get: { aiSettings.personality.profanity },
                    set: { aiSettings.setProfanity($0) })) {
                    ForEach(PlusikProfanity.allCases) { Text($0.title).tag($0) }
                }
                Text("Отдельно от характера. Мат усиливает эмоцию и юмор, а не заменяет разговор, и никогда не служит травлей, угрозой или унижением. При детях переключись на «Без мата».")
                    .font(.footnote)
            }
            Section("Инициативность ведущего") {
                Slider(value: Binding(
                    get: { Double(aiSettings.personality.initiative) },
                    set: { aiSettings.setInitiative(Int($0.rounded())) }), in: 0...100, step: 5) {
                    Text("Инициативность")
                }
                Text(InitiativeLevel.label(for: aiSettings.personality.initiative)).font(.footnote)
                Text("Процент — это уровень поведения, а не вероятность запроса. Фоновых платных запросов нет.").font(.footnote)
            }
            Section("Сброс") {
                Button("Вернуть настройки личной версии") {
                    aiSettings.setCharacter(.boldFriend)
                    aiSettings.setProfanity(.free)
                    aiSettings.setInitiative(60)
                }
            }
        }
        .navigationTitle("Характер Плюсика")
        .tint(amber)
    }

    @ViewBuilder
    private var musicPanelContent: some View {
        switch musicPanel {
        case .settings:
            settingsPanel
        case .queue:
            musicQueueSheet
        }
    }

    // MARK: - Diagnostics

    private var playbackDiagnostic: String {
        func id(_ track: YandexTrackReference?) -> String {
            track.map { "\($0.albumID):\($0.trackID)" } ?? "—"
        }
        let sample = test.snapshot
        let played = test.playedSong
        let flow = flowStatusSnapshot()
        return [
            "+ONE v11.0.1 · воспроизведение",
            "requested=\(id(test.requestedTrack)) webkit=\(String(describing: test.webState)) webkitCode=\(test.webState.rawValue)",
            "mediaSession=\(sample?.state ?? "—") handlers=\(sample?.actions.joined(separator: ",") ?? "—")",
            "playback=\(test.playbackObservation.rawValue) source=\(sample?.mediaIdentity == nil ? "session+webkit" : "current-element") media=\(sample?.mediaSeconds ?? -1) clock=\(test.clock.current() ?? -1) paused=\(sample?.mediaPaused.map { String($0) } ?? "unknown") ready=\(sample?.mediaReadyState ?? -1) snapshot=\(test.snapshotSequence) error=\(test.snapshotReadError)",
            "hook=\(sample?.actionHook?.description ?? "—") audioObserver=\(sample?.playHook?.description ?? "—") nativePlay=\(sample?.mediaPlayOutcome ?? "—")",
            "playButtons row=\(sample?.trackPlayCandidates ?? 0) header=\(sample?.albumPlayCandidates ?? 0)",
            "confirmed=\(id(test.confirmedWidgetTrack)) title=\(played?.title ?? "—") artist=\(played?.artist ?? "—") duration=\(played?.durationSeconds ?? 0)",
            "last \(test.endReport)",
            "pageEnded=\(sample?.endedEvents ?? 0) pageEndStatus=\(sample?.endStatus ?? "not-seen")",
            "queue current=\(id(queueNavigation.current)) pending=\(id(queueNavigation.pending)) next=\(id(musicQueue.tracks.first)) count=\(musicQueue.tracks.count) history=\(queueNavigation.history.count)",
            "queueEnd=\(queueEndDecision) completed=\(test.completedSongs)",
            "flow state=\(flow.state) origin=\(flow.currentOrigin) manual=\(flow.manualQueued) reserve=\(flow.reserve) refill=\(flow.refill)",
            "flow intent=\(self.flow.intent?.rawValue ?? "—") launchIntent=\(launchIntent?.rawValue ?? "—") selected=\(id(test.requestedTrack)) launchFailures=\(self.flow.launchFailures)",
            "flow lastReason=\(flow.lastReason) confirmed=\(flow.lastConfirmed) stop=\(flow.stopReason) error=\(flow.errorCategory)",
            "flow manualPlays=\(manualPlayCount) autoQueued=\(autoReserve.filter { $0.origin == .automatic }.count)",
            "preferences likes=\(test.favorites.count) dislikes=\(preferences.exclusions.count) filters=\(reserveFilterSummary)",
            "flow reserve=\(autoReserve.map { "\($0.track.albumID):\($0.track.trackID)" }.joined(separator: ","))",
            "flow recent=\(playbackLog.recent.map { "\($0.albumID):\($0.trackID)" }.suffix(5).joined(separator: ","))",
            "attempts:\n\(test.startAttempts.joined(separator: "\n"))",
            "automaticSearch current=\(self.flow.lastQuery ?? "—")\n\(search.automaticReport.text)",
            "automaticSearch recent:\n\(flowAttemptLog.joined(separator: "\n\n"))",
            "automaticCandidates:\n\(recentContentReview.joined(separator: "\n"))",
        ].joined(separator: "\n")
    }

    private var diagnosticRoute: DiagnosticTimeline.Route { Self.outputRoute }
    private static var outputRoute: DiagnosticTimeline.Route {
        let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        if ports.contains(where: { [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP].contains($0) }) { return .bluetooth }
        if ports.contains(.airPlay) { return .airPlay }
        if ports.contains(.headphones) || ports.contains(.usbAudio) { return .wired }
        if ports.contains(.builtInSpeaker) || ports.contains(.builtInReceiver) { return .builtIn }
        return .other
    }

    private var voiceHealth: VoiceHealth {
        var health = voice.healthSnapshot
        health.quizPercent = test.quizPercent
        health.selectedEngine = localTTSEnabled ? "Дмитрий" : "Apple"
        if localTTSEnabled && voice.activeEngine == "Apple" {
            switch LocalVoiceSynthesis.availability() {
            case .ready: health.fallbackReason = "restart-required"
            case .unavailable(let reason): health.fallbackReason = String(reason.prefix(while: { $0 != ":" }))
            }
        }
        health.ttsEngine = voice.activeEngine
        let session = AVAudioSession.sharedInstance()
        health.audioMode = session.mode.rawValue
        health.outputPorts = session.currentRoute.outputs.map { $0.portType.rawValue }
        health.inputPorts = session.currentRoute.inputs.map { $0.portType.rawValue }
        let ports = AVAudioSession.sharedInstance().currentRoute.inputs.map(\.portType)
        if ports.contains(.builtInMic) { health.input = .builtIn }
        else if ports.contains(.bluetoothHFP) || ports.contains(.bluetoothLE) { health.input = .bluetooth }
        else if ports.contains(.headsetMic) || ports.contains(.usbAudio) { health.input = .wired }
        else { health.input = ports.isEmpty ? .absent : .other }
        return health
    }

    private var eveningReport: DiagnosticReport.Evening {
        let duck = test.snapshot?.ducking
        var owners: [String] = []
        if test.quizPercent != nil { owners.append("quiz") }
        if duckingTurn != nil { owners.append("speech") }
        return .init(started: gamesStarted, ended: gamesEnded, people: entertainment.players.count,
                     phase: String(describing: entertainment.phase), game: entertainment.game.rawValue,
                     camera: String(describing: AVCaptureDevice.authorizationStatus(for: .video)),
                     volumeReason: test.volumeReason, activeLeases: owners,
                     target: test.quizPercent == nil ? duck?.requested : (duck?.base).map { $0 * 0.1 },
                     confirmed: duck?.readback, sessionFailure: test.failureReason,
                     questionSource: entertainment.batch?.source, generated: entertainment.batch?.lines.count ?? 0,
                     rejectedRepeats: entertainment.batch?.rejected ?? 0, inputTokens: entertainment.usage.promptTokens,
                     outputTokens: entertainment.usage.completionTokens)
    }

    private var diagnosticReport: DiagnosticReport {
        let speech = voice.diagnostics
        let timeline = voice.diagnosticTimeline
        return DiagnosticReport(
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "11.0.1",
            build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "28",
            system: UIDevice.current.systemVersion,
            deviceFamily: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "other",
            capture: .init(microphoneAvailable: AVAudioApplication.shared.recordPermission == .granted,
                           recognitionActive: voice.partyCapture == .wakeReady || voice.partyCapture == .followUp || speech.recognitionTaskActive,
                           engineRunning: voice.captureEngineRunning,
                           awaitingName: voice.partyCapture == .wakeReady, awaitingReply: voice.partyCapture == .followUp,
                           route: diagnosticRoute, health: voiceHealth),
            playback: .init(playing: test.isPlaying, queueCount: musicQueue.tracks.count,
                            reserveCount: autoReserve.count, artistCount: playbackLog.recentArtists.count,
                            completedSongs: test.completedSongs, launchFailures: flow.launchFailures,
                            navigationPending: queueNavigation.pending != nil, sessionTrace: test.sessionTrace,
                            sessionStarts: test.sessionStarts, sessionFailures: test.sessionFailures,
                            waveOwner: wave?.owner.rawValue ?? "local", waveSource: wave?.sourceLabel,
                            waveEvidence: wave?.evidence.rawValue, waveGeneration: wave?.generation,
                            waveSeed: wave?.seedLabel, waveLocalLaunches: wave?.localLaunches,
                            waveTransitions: wave?.confirmedTransitions,
                            waveTrace: waveTrace.isEmpty ? nil : waveTrace,
                            stableReason: experimentalWave ? nil : stableReason,
                            autoplay: waveStartState, metadataPresent: test.snapshot?.songKey != nil,
                            audibility: "physical-check"),
            router: .init(aiSettings.sessionUsage), completedGames: gamesFinished, wake: timeline.counters,
            session: timeline.session, events: timeline.events, evening: eveningReport)
    }

    private var diagnosticExportSection: some View {
        let timeline = voice.diagnosticTimeline
        let active = timeline.session != nil && timeline.session?.endedAt == nil
        return Section("Диагностика") {
            if active {
                if timeline.counters.attempts == 0 && voice.addressCheckCount == nil {
                    Button("Проверка голоса · 5 обращений") { voice.beginFiveAddresses() }
                }
                if let count = voice.addressCheckCount {
                    Text("Скажи «Плюсик, что сейчас играет?» пять раз с паузами. Подтверждено имён — \(count).")
                }
                Button("Отметить попытку (\(timeline.counters.attempts)/20)") {
                    voice.diagnosticTimeline.record(.attempt)
                }
                .disabled(timeline.counters.attempts >= 20 || voice.addressCheckCount != nil)
                Button("Завершить тестовую сессию") {
                    voice.finishAddressCheck()
                    voice.diagnosticTimeline.finish(router: .init(aiSettings.sessionUsage))
                }
            } else {
                Picker("Условия", selection: $diagnosticConditions) {
                    ForEach(DiagnosticTimeline.Conditions.allCases) { Text($0.label).tag($0) }
                }
                Button("Начать тестовую сессию") {
                    voice.resetAddressCheck()
                    voice.diagnosticTimeline.start(route: diagnosticRoute, conditions: diagnosticConditions, router: .init(aiSettings.sessionUsage))
                }
            }
            Button("Сохранить диагностику в Файлы") {
                do {
                    let report = diagnosticReport
                    diagnosticDocument = try DiagnosticDocument(report: report)
                    diagnosticFilename = report.filename()
                    exportingDiagnostics = true
                } catch {
                    diagnosticExportFailed = true
                }
            }
            .accessibilityIdentifier("diagnostics.export")
            Button("Очистить диагностику", role: .destructive) { voice.diagnosticTimeline = .init() }
        }
    }

    private var canChangeAudioMode: Bool {
        !voice.state.isBusy && !voiceRecovering && !test.busy && !test.isPlaying && queueNavigation.pending == nil
    }

    private func invalidateVoiceRecovery(reason: String) {
        if let owner = voiceRecoveryOwner {
            voice.noteDucking(turn: owner, "recoveryOwnership=invalidated reason=\(reason)")
            voiceRecoveryOwner = nil
            voiceRecovering = false
        } else if voiceRecovering {
            // Preserve the existing temporary-pause recovery cancellation.
            transportRevision += 1
        }
    }

    private var diagnosticPanel: some View {

        VStack(spacing: 6) {

            HStack {

                Button("Плеер") {

                    test.control("inspect")
                }

                Button("WebKit") {

                    test.stateTest()
                }

                Button(showSearchPreview ? "Выдача +ONE" : "Страница поиска") {
                    test.showOriginal = false
                    screen = .music
                    showSearchPreview.toggle()
                }
                .disabled(!showSearchPreview && (search.report.id == nil || search.pageOrigin != .manual))

                Button("Скопировать отчёт поиска") {
                    UIPasteboard.general.string = search.report.text
                }
                .disabled(search.report.id == nil)

                Button("Скопировать отчёт плеера") {
                    UIPasteboard.general.string = playbackDiagnostic
                }

                Button("Скопировать отчёт голоса") {
                    UIPasteboard.general.string = voice.report
                }
                .accessibilityIdentifier("diagnostics.copy.voice")

                Button("Закрыть") {

                    showDiagnostics = false
                    showSearchPreview = false
                }

                Spacer()

                Text("Лайков: \(test.favorites.count)")
                    .font(.caption)
            }

            Toggle("Экспериментальное приглушение музыки", isOn: $experimentalMusicDucking)
                .toggleStyle(.switch)
                .disabled(!canChangeAudioMode)
                .accessibilityIdentifier("diagnostics.musicDucking")
            Toggle("Единая аудиосессия", isOn: $persistentAudioSession)
                .disabled(!canChangeAudioMode || !experimentalMusicDucking)
                .accessibilityIdentifier("diagnostics.persistentAudioSession")

            wakeWordSection

            .buttonStyle(.bordered)

            ScrollView {

                Text(
                    voice.musicAudioReport + "\n" + voice.report +
                    "\n\n" +
                    search.report.text +
                    "\n\n" +
                    playbackDiagnostic +
                    "\n\n" +
                    test.report +
                    "\n\n" +
                    karaoke.diagnostics +
                    "\n\n" +
                    wakeWord.diagnostics.reportText
                )

                .font(
                    .system(
                        size: 11,
                        design: .monospaced
                    )
                )

                .textSelection(.enabled)

                .frame(
                    maxWidth: .infinity,
                    alignment: .leading
                )
            }

            .frame(height: 125)
        }
    }

    /// The honest, opt-in local wake-word panel (§8). It is off by default, only
    /// offers the switch after the asynchronous probe reports a usable Russian
    /// locale, can be disabled in one action, and never claims the feature works
    /// before a physical measurement.
    private var wakeWordSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Активация по имени «Плюсик»")
                    .font(.caption.bold())
                Spacer()
                Button("Проверить") {
                    Task { await wakeWord.refresh() }
                }
                .font(.caption)
                .accessibilityIdentifier("diagnostics.wakeWord.probe")
            }
            HStack(spacing: 8) {
                Toggle("Слушать имя", isOn: Binding(
                    get: { wakeWord.enabled },
                    set: { if $0 { showPartyConsent = true } else { wakeWord.setEnabled(false) } }))
                    .toggleStyle(.switch)
                    .font(.caption)
                    .disabled(!wakeWord.enabled &&
                              (!wakeWord.diagnostics.primary.isUsable || !persistentAudioSession || !experimentalMusicDucking))
                    .accessibilityIdentifier("diagnostics.wakeWord.toggle")
                if wakeWord.enabled {
                    Button("Выключить") { wakeWord.setEnabled(false) }
                        .font(.caption)
                        .accessibilityIdentifier("diagnostics.wakeWord.disable")
                }
            }
            Text(wakeWord.diagnostics.reportText + "\nПоследняя активация: \(wakeWord.lastActivation)")
                .font(.system(size: 11, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .accessibilityIdentifier("diagnostics.wakeWord.report")
            Text(voice.partyCapture.label).font(.caption)
        }
        .padding(8)
        .background(.black.opacity(0.15))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .confirmationDialog("Включить режим вечеринки?", isPresented: $showPartyConsent, titleVisibility: .visible) {
            Button("Все согласны · включить") { wakeWord.setEnabled(true) }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("В активном +ONE микрофон локально ожидает имя «Плюсик». Сообщи об этом участникам. В ожидании звук не записывается на диск и не передаётся в ИИ. Режим можно выключить в любой момент.")
        }
    }

    /// The pinned header: the +ONE top bar and, on the music screen, the search
    /// field. It is attached to the top safe area so the keyboard can never push
    /// it under the clock/date area.
    private var inlineSearch: Bool { !test.showOriginal && screen == .music && headerWidth >= 1050 && !wakeWord.enabled && roster.guests.count < 3 }
    private var header: some View {
        VStack(spacing: 4) {
            topBar.frame(height: 48)
            if !inlineSearch && !test.showOriginal && screen == .music { searchBar }
        }
        .background(GeometryReader { geo in
            Color.clear.onChange(of: geo.size.width, initial: true) { _, width in headerWidth = width }
        })
        .padding(.horizontal, 14).padding(.vertical, 4)
        .background(wine)
    }

    private var voiceStrip: some View {
        HStack {
            Text(voice.state.label).font(.caption).accessibilityIdentifier("voice.header.state")
            if voice.isCapturing { Button("Готово") { voice.stopListening() }.frame(minHeight: 44) }
            Button("Отменить") { voice.cancel() }.frame(minHeight: 44)
        }.buttonStyle(.bordered)
    }

    @ViewBuilder
    private var selectedScreen: some View {
        if !test.showOriginal {
            switch screen {
            case .music:
                if !showSearchPreview { musicScreen }
            case .karaoke:
                karaokeScreen
            case .entertainment:
                VStack(spacing: 4) {
                    HStack {
                        SceneArt(name: "mascot_" + mascot).frame(width: 66, height: 66)
                        Text(currentSong?.title ?? "Музыка").lineLimit(1).oneType(.metadata)
                        Spacer()
                        controlButton(test.isPlaying ? "pause.fill" : "play.fill", test.isPlaying ? "Пауза" : "Воспроизвести") {
                            handlePlayButton()
                        }
                        controlButton("forward.end.fill", "Следующий трек") { perform(.next) }
                    }.padding(.horizontal)
                    EntertainmentView(engine: $entertainment, roster: roster, settings: aiSettings, speak: voice.presentGameSpeech,
                                  stopVoice: voice.stopGameSpeech, voiceBusy: { voice.state.isBusy },
                                  waitingForAnswer: voice.waitingForGameAnswer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private var playerLayout: some View {

        // The header (top bar + search field) is attached to the top safe area
        // with `safeAreaInset`, so when the keyboard opens the field can never
        // be scrolled up into the clock/date area and the top bar never leaves
        // the screen. The same persistent music WebView stays mounted, so the
        // music never stops.
        VStack(spacing: 10) {

            // The same WebView remains mounted
            // when switching between tabs.

            ZStack {

                // The music/catalog WebViews form the background player. They
                // keep running: the music never stops and the WebView is never
                // re-created. The blur/dim while searching happens in
                // `musicScreen`, on the player copy, not on these live views.
                CatalogSearchWeb(web: search.web, exposesPage: showSearchPreview && !test.showOriginal && screen == .music)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(!(showSearchPreview && !test.showOriginal && screen == .music))

                MusicLoginWeb(web: test.web)

                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity
                    )

                    .allowsHitTesting(
                        test.showOriginal
                    )

                    .accessibilityHidden(
                        !test.showOriginal
                    )
                    .opacity(showSearchPreview && !test.showOriginal && screen == .music ? 0 : 1)

                if !test.showOriginal && !(screen == .music && showSearchPreview) {
                    sceneBackdrop
                }
                selectedScreen
            }

            .background(wine)

            .clipShape(
                RoundedRectangle(cornerRadius: 16)
            )

            // The flexible music/karaoke area absorbs any height change and
            // clips, so the pinned header above never shifts.

            .clipped()

            if !searchFocused {
                if screen == .karaoke || test.showOriginal || showSearchPreview || search.state != .idle {
                    playerControls
                }
                tabBar
                if showDiagnostics { diagnosticPanel }
            }
        }

        .padding(14)

        .background(wine)
        .tint(amber)
        .preferredColorScheme(.dark)

        // The header is pinned inside the top safe area. When the search field
        // is focused the player controls and the tab bar step aside (compact
        // mode), so the field, the typed text and "Найти" always fit above the
        // keyboard and below the status bar.

        .safeAreaInset(edge: .top, spacing: 0) {
            header
        }

        .ignoresSafeArea(.keyboard, edges: .bottom)

        .sheet(isPresented: $guestsOpen) {
            EveningPanel(roster: $roster, host: $hostProactive, end: endEvening)
        }
        .sheet(isPresented: $historyOpen) {
            NavigationStack {
                List {
                    if playbackLog.recent.isEmpty { Text("История пока пуста") }
                    ForEach(Array(playbackLog.recent.reversed()), id: \.shareLink) { track in
                        let title = preferences.title(for: track)
                        Button(title.isEmpty ? "Трек \(track.trackID)" : "\(preferences.artist(for: track)) — \(title)") {
                            historyOpen = false
                            perform(.playReference(track))
                        }
                    }
                }
                .navigationTitle("История")
                .toolbar { Button("Готово") { historyOpen = false } }
            }
        }
        .sheet(isPresented: $showsMusicPanel) {
            musicPanelContent
        }
    }

    private var playerHeightLimit: CGFloat {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--short-player") { return 640 }
        #endif
        return .infinity
    }

    private var quizLevel: Int? {
        QuizLevel.target(visible: screen == .entertainment || entertainment.phase == .playing, quiz: entertainment.game == .quiz,
                         playing: entertainment.phase == .playing,
                         results: entertainment.phase == .finished && voice.state.isBusy,
                         speaking: voice.state == .speaking)
    }

    private var playbackObservers: some View {
        playerLayout
        .frame(maxHeight: playerHeightLimit)
        .foregroundStyle(OneDesign.Palette.textPrimary)
        .oneType(.body)
        .onChange(of: voice.state.isBusy) { wasBusy, busy in
            if wasBusy && !busy && !voice.answer.isEmpty && reaction != "goodbye" { roster.active = true }
        }
        .onChange(of: guestsOpen) { _, open in
            if !open { pruneExcludedReserve() }
        }
        .onChange(of: roster.profiles) { _, _ in roster.persist() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !voice.state.isBusy && screen == .music { reaction = "welcome" }
        }
        .onChange(of: screen) { _, next in
            reaction = ""
            if next != .music { voice.dismissOffer() }
            if next == .karaoke { searchFocused = false; test.showOriginal = false }
        }
        .onChange(of: entertainment.selection) { _, value in
            if let value { reaction = value == entertainment.card?.correct ? "laughing" : "surprised" }
        }
        .task(id: reaction) {
            guard !reaction.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(1600))
            if !Task.isCancelled { reaction = "" }
        }
        .onChange(of: test.isPlaying) { _, playing in
            if playing { recoveryNotice = nil }
        }
        .onChange(of: quizLevel, initial: true) { _, level in test.updateQuizLevel(level) }
        .onChange(of: entertainment.phase) { previous, next in
            if next == .playing { gamesStarted += 1; roster.active = true; voice.dismissOffer(); voice.diagnosticTimeline.record(.gameStarted) }
            if previous == .playing { gamesEnded += 1; voice.diagnosticTimeline.record(.gameEnded) }
            if previous == .playing, next == .finished { gamesFinished = min(100_000, gamesFinished + 1) }
        }
        .onChange(of: test.snapshotSequence) { _, _ in
            observeMusicDucking()
            observeWave(test.snapshot)
        }
        .onChange(of: test.attempt) { _, ticket in
            guard let ticket, ticket == test.attempt, !ticket.completed, let result = ticket.result else { return }
            let track = ticket.track
            guard result == .moving else {
                guard track == queueNavigation.pending else { return }
                diagnosticLaunchTime = nil
                queueNavigation.cancelPending()
                flow.cancelPlayback()
                flowReason = "playing-unconfirmed"
                flowErrorCategory = "widget-start"
                return
            }
            guard stopReason != "pause", stopReason != "stopped",
                  track == queueNavigation.pending else { return }
            flowErrorCategory = "none"
            if let started = diagnosticLaunchTime {
                voice.diagnosticTimeline.record(.musicLaunch, durationMs: Int((ProcessInfo.processInfo.systemUptime - started) * 1000))
                diagnosticLaunchTime = nil
            }
            // A real start is confirmed by WebKit, not by the request.
            lastConfirmedStart = true
            trackEnded = false
            stopReason = "none"
            recordPlayed(track)
            if let song = currentSong {
                knownCatalog.remember(track, song: song)
                setQueueMetadata(track, title: song.title, artist: song.artist)
            }
            if queueNavigation.shouldSeed(track) { commitTrackDirection(track) }
            // The origin is decided when the track is requested, not re-derived
            // here, so a manual play of a song that also sits in the reserve is
            // still a manual play.
            autoReserve.removeAll { $0.track.trackID == track.trackID }
            editQueue { queueNavigation.confirm(track, queue: &$0) }
            flowReason = "playing-confirmed"
            finishFlowIfReady()
            // Top the reserve up early, while the current track still plays, so
            // the music never stops between tracks.
            refillIfNeeded()
        }
        .onChange(of: search.state) { _, state in
            // If the flow was waiting for a free search field, it resumes as
            // soon as the person's search finishes. It never touches the visible
            // results and never cancels the manual search.
            guard state != .loading else { return }
            if flow.intent != nil {
                finishFlowIfReady()
                if flow.intent != nil { discoverReserve() }
            } else if test.isPlaying { refillIfNeeded() }
        }
        .onChange(of: showSearchPreview) { _, showing in
            guard !showing else { return }
            if flow.intent != nil { discoverReserve() }
            else if test.isPlaying { refillIfNeeded() }
        }
        .onChange(of: searchText) { _, _ in
            // UX-003: typing schedules a debounced automatic catalog search. It
            // never interrupts the music and never runs before two characters.
            scheduleAutomaticSearch()
        }
        .onChange(of: test.completedSongs) { _, _ in
            guard stopReason != "pause", stopReason != "stopped",
                  test.attempt?.completed != false, queueNavigation.pending == nil else {
                queueEndDecision = "pending-launch"
                return
            }
            trackEnded = true
            // P1: finish the one deferred order. After B the original wave is
            // restored; while B waits, a natural end is its moment to start.
            if DeferredOrderPlan.needsReturn(deferredOrder) {
                queueEndDecision = "deferred-return"
                returnToWaveAfterDeferred()
                return
            }
            if launchDeferredOrderIfPossible() {
                queueEndDecision = "deferred-start"
                return
            }
            // Build 31 (P0): in a real Yandex wave the web player owns the next
            // track. +ONE records the transition and must not request its own.
            if WaveGate.shouldRequestLocalPlayback(onNaturalEnd: wave) {
                queueEndDecision = "natural-end"
                requestFlowPlayback(.naturalEnd, explicit: false)
            } else {
                queueEndDecision = "yandex-wave"
                noteWaveNaturalEnd()
            }
        }
    }

    var body: some View {
        playbackObservers
        .onAppear {

            test.routeType = { Self.outputRoute }
            configureVoice()
            voice.loadDiagnostics(from: .standard)
            LegacyMusicGain.remove(from: .standard)
            voice.setParty(enabled: wakeWord.enabled, foreground: scenePhase == .active, module: wakeWord.diagnostics.primary.module)
            applyIdleTimerPolicy(active: scenePhase == .active)
            test.startOnce()
        }

        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            // A phone call or another app taking the session aborts the turn
            // safely; +ONE never keeps listening across an interruption.
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if kind == .began {
                invalidateVoiceRecovery(reason: "system-interruption")
                voice.handleInterruption(reason: "system-interruption")
            } else if scenePhase == .active {
                voice.partyInterruptionEnded()
            }
        }

        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            // A Bluetooth speaker or headset disappearing mid-turn must stop the
            // voice turn rather than leave the microphone open. A newly
            // available device is ignored on purpose: activating the record
            // session legitimately makes the built-in microphone available, and
            // aborting on that would break the turn immediately.
            let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let outputsChanged = previous.map {
                $0.outputs.map(\.uid) != AVAudioSession.sharedInstance().currentRoute.outputs.map(\.uid)
            } ?? (reason == .oldDeviceUnavailable)
            let deviceChanged = outputsChanged && (reason == .oldDeviceUnavailable || reason == .newDeviceAvailable)
            if outputsChanged { test.routeChanged() }
            if deviceChanged { invalidateVoiceRecovery(reason: "output-route-changed") }
            voice.recordRouteChange(String(reason.rawValue), abort: deviceChanged && reason == .oldDeviceUnavailable,
                                    deviceChanged: deviceChanged)
        }
        .onChange(of: scenePhase) { _, phase in
            voice.setParty(enabled: wakeWord.enabled, foreground: phase == .active, module: wakeWord.diagnostics.primary.module)
            applyIdleTimerPolicy(active: phase == .active)
            if phase == .background {
                voice.saveDiagnostics()
                aiSettings.cancelCheck()
                invalidateVoiceRecovery(reason: "background")
                voice.handleInterruption(reason: "background")
                if !test.isPlaying, test.snapshot?.mediaPaused != false {
                    voice.endMusicAudio(reason: "background-idle")
                }
            }
        }
        .onChange(of: wakeWord.enabled) { _, enabled in
            voice.setParty(enabled: enabled, foreground: scenePhase == .active, module: wakeWord.diagnostics.primary.module)
        }
        .onChange(of: followUpSeconds) { _, value in
            voice.followUpSeconds = [5, 10, 15, 20].contains(value) ? value : 10
        }
        .onChange(of: hostProactive, initial: true) { _, enabled in
            voice.hostEnabled = enabled
        }
        .onChange(of: aiSettings.personality, initial: true) { _, value in
            let factor = InitiativeLevel.delayFactor(for: value.initiative)
            voice.hostInitiativeActive = factor.isFinite
            if factor.isFinite { voice.hostPauseSeconds = min(60, max(4, 12 * factor)) }
        }
        .onChange(of: experimentalMusicDucking) { _, _ in
            if !experimentalMusicDucking {
                voice.setParty(enabled: false, foreground: scenePhase == .active, module: .none)
                wakeWord.setEnabled(false)
            }
            voice.endMusicAudio(reason: "ducking-mode-changed")
        }
        .onChange(of: persistentAudioSession) { _, _ in
            if !persistentAudioSession {
                voice.setParty(enabled: false, foreground: scenePhase == .active, module: .none)
                wakeWord.setEnabled(false)
            }
            voice.endMusicAudio(reason: "audio-strategy-changed")
        }

        .onReceive(tick) { _ in

            test.refreshSnapshot()
            if entertainment.deadline != nil { entertainment.tick() }
        }

        .task(id: lyricsTaskKey) { [key = lyricsTaskKey] in
            await karaoke.load(key.song, album: key.album, retry: key.retry)
        }
    }
}
