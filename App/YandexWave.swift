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

    var isYandex: Bool { self != .local }

    /// The label for an *evidenced* source. It is never shown when the source
    /// has not been proven — see `WaveSession.sourceLabel`.
    var requestedLabel: String {
        switch self {
        case .local: return "Локальная подборка +ONE"
        case .yandexTrack: return "Яндекс Музыка · волна по треку"
        case .yandexPersonal: return "Яндекс Музыка · моя волна"
        case .yandexCompany: return "Яндекс Музыка · волна компании"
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
