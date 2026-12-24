import Foundation

struct ThemeRefill {
    enum Query {
        case candidate(MusicSelection.Candidate)
        case artist(String)
        case topic(String)

        var text: String {
            switch self {
            case let .candidate(candidate): return candidate.query
            case let .artist(name), let .topic(name): return name
            }
        }

        func confirmed(in tracks: [CatalogTrack]) -> [CatalogTrack] {
            switch self {
            case let .candidate(candidate): return ThemeRefill.match(candidate, in: tracks).map { [$0] } ?? []
            case .topic: return tracks
            case let .artist(name): return tracks.filter { $0.matchesArtist(name) }
            }
        }
    }

    var catalogTopic: String?
    var pending: [MusicSelection.Candidate] = []
    var verifiedBacklog: [CatalogTrack] = []
    private(set) var artists: [String] = []
    private var searched: Set<String> = []
    private var nextGeneration: [String] = []
    private var excludedArtist: String?

    var hasArtistQuery: Bool {
        artists.contains { !searched.contains(VoiceIntentParser.normalize($0)) }
    }

    var hasWork: Bool {
        catalogTopic != nil || !verifiedBacklog.isEmpty || !pending.isEmpty ||
            !nextGeneration.isEmpty || artists.contains { !searched.contains(VoiceIntentParser.normalize($0)) }
    }

    mutating func seed(_ selection: MusicSelection, sourceArtist: String?) {
        guard selection.kind != .artist else { return }
        if selection.kind == .similar { excludedArtist = sourceArtist.map(VoiceIntentParser.normalize) }
        var distinct = Set<String>()
        nextGeneration = (selection.relatedArtists ?? []).filter {
            let normalized = VoiceIntentParser.normalize($0)
            return normalized != excludedArtist && distinct.insert(normalized).inserted
        }
    }

    mutating func seedTrack(_ artist: String, credits: [String]) {
        self = ThemeRefill()
        var unique = Set<String>()
        for name in credits + [artist] where artists.count < 8 {
            if MusicSelection.safe(name, limit: 80), unique.insert(VoiceIntentParser.normalize(name)).inserted {
                artists.append(name)
            }
        }
    }

    // Expand only through verified collaborations, never an unrelated starter list.
    mutating func expandTrack(_ rows: [CatalogTrack], favorites: Set<String>, history: [String]) {
        let recent = Set(history.map(VoiceIntentParser.normalize))
        let preferred = Set(favorites.map(VoiceIntentParser.normalize))
        var known = Set(artists.map(VoiceIntentParser.normalize))
        let names = rows.filter { $0.automaticContent.kind.isAllowed }.flatMap { $0.creditedArtists }.filter {
            MusicSelection.safe($0, limit: 80) && known.insert(VoiceIntentParser.normalize($0)).inserted
        }
        func score(_ name: String) -> Int {
            let key = VoiceIntentParser.normalize(name)
            return (preferred.contains(key) ? 2 : 0) - (recent.contains(key) ? 1 : 0)
        }
        artists.append(contentsOf: names.sorted { score($0) > score($1) }.prefix(max(0, 16 - artists.count)))
    }

    mutating func useOnlyArtist(_ artist: String) {
        artists = MusicSelection.safe(artist, limit: 80) ? [artist] : []
    }

    mutating func remember(_ tracks: [CatalogTrack], favorites: Set<String>) {
        let known = Set(artists.map(VoiceIntentParser.normalize))
        var queued = known
        // Only artists independently seen in a candidate chosen for the
        // theme can seed local refill. Collaborators do not broaden the theme.
        let incoming = tracks.flatMap { track in
            if let first = track.artistCredits?.first { return [first] }
            return track.artist.contains(",") ? [] : [track.artist]
        }.filter {
            let normalized = VoiceIntentParser.normalize($0)
            return normalized != excludedArtist && MusicSelection.safe($0, limit: 80) && queued.insert(normalized).inserted
        }
        let preferred = Set(favorites.map(VoiceIntentParser.normalize))
        artists.append(contentsOf: incoming.filter { preferred.contains(VoiceIntentParser.normalize($0)) })
        artists.append(contentsOf: incoming.filter { !preferred.contains(VoiceIntentParser.normalize($0)) })
        artists = Array(artists.prefix(24))
    }

    mutating func next() -> Query? {
        if let topic = catalogTopic { catalogTopic = nil; return .topic(topic) }
        if !pending.isEmpty { return .candidate(pending.removeFirst()) }
        if let direction = nextGeneration.first {
            nextGeneration.removeFirst()
            if searched.insert(VoiceIntentParser.normalize(direction)).inserted { return .artist(direction) }
            return next()
        }
        guard let artist = artists.first(where: { !searched.contains(VoiceIntentParser.normalize($0)) }) else { return nil }
        searched.insert(VoiceIntentParser.normalize(artist))
        return .artist(artist)
    }

    static func match(_ candidate: MusicSelection.Candidate, in tracks: [CatalogTrack]) -> CatalogTrack? {
        let spoken = CatalogContent.spokenSeries(in: tracks)
        let exact = tracks.filter {
            candidate.matches($0) && $0.automaticContent.kind.isAllowed && !spoken.contains($0.trackID)
        }
        return Set(exact.map(\.trackID)).count == 1 ? exact.first : nil
    }
}
