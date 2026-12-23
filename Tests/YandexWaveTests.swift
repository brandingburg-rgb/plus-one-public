import Foundation
import XCTest
@testable import PlusOne

/// Build 31 (P0): the single-owner policy of a real Yandex wave. These tests are
/// pure — no live Yandex page and no device are needed — so they cover the one
/// rule that must never break: in a Yandex wave only Yandex chooses the next
/// track, and an honest source label never calls an unproven source a wave.
final class YandexWaveTests: XCTestCase {

    private func session(_ owner: NextTrackOwner, generation: Int = 1) -> WaveSession {
        WaveSession(owner: owner, generation: generation, initiator: "manual",
                    seedLabel: "2Pac — Changes", startedAt: 100)
    }

    func testLocalModeStillOwnsTheNextTrackAndIsNeverSuspended() {
        XCTAssertTrue(WaveGate.allowsLocalSelection(nil))
        XCTAssertTrue(WaveGate.shouldRequestLocalPlayback(onNaturalEnd: nil))
        XCTAssertFalse(WaveGate.nextKeepsWave(nil))
        XCTAssertTrue(WaveGate.allowsLocalSelection(session(.local)))
        XCTAssertTrue(WaveGate.shouldRequestLocalPlayback(onNaturalEnd: session(.local)))
    }

    func testAYandexWaveSuspendsEveryLocalSelectionPath() {
        for owner in [NextTrackOwner.yandexTrack, .yandexPersonal, .yandexCompany] {
            let wave = session(owner)
            XCTAssertFalse(WaveGate.allowsLocalSelection(wave), "\(owner) must forbid local selection")
            XCTAssertFalse(WaveGate.shouldRequestLocalPlayback(onNaturalEnd: wave),
                           "\(owner) must not request a local next track on a natural end")
            XCTAssertTrue(WaveGate.nextKeepsWave(wave), "\(owner) keeps the wave on next")
        }
    }

    func testAnUnprovenSourceIsNeverCalledAWave() {
        var wave = session(.yandexTrack)
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · источник не подтверждён")
        wave.evidence = .firstSound
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · источник не подтверждён")
        wave.evidence = .transition
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · волна по треку")
        wave.evidence = .sourceConfirmed
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · волна по треку")
    }

    func testAConfirmedTransitionIsTheStepThatNamesTheSource() {
        var wave = session(.yandexPersonal)
        XCTAssertEqual(wave.evidence, .requested)
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · источник не подтверждён")
        wave.confirmedTransitions += 1
        wave.evidence = .transition
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · моя волна")
    }

    func testOnlyTheNewestGenerationMayMutateTheWave() {
        let wave = session(.yandexTrack, generation: 4)
        XCTAssertTrue(WaveGate.isCurrent(wave, generation: 4))
        XCTAssertFalse(WaveGate.isCurrent(wave, generation: 3))
        XCTAssertFalse(WaveGate.isCurrent(nil, generation: 4))
    }

    func testLocalLaunchCounterStartsAtZeroForEveryWave() {
        XCTAssertEqual(session(.yandexCompany).localLaunches, 0)
    }

    func testSpokenWaveCommandsAreRecognisedAsLocalCommands() {
        XCTAssertEqual(VoiceIntentParser.parse("Включи мою волну"), .wave(.yandexPersonal))
        XCTAssertEqual(VoiceIntentParser.parse("Включи волну компании"), .wave(.yandexCompany))
        XCTAssertEqual(VoiceIntentParser.parse("Включи волну по этой песне"), .wave(.yandexTrack))
        XCTAssertEqual(VoiceIntentParser.parse("Вернись к локальной подборке"), .leaveWave)
        XCTAssertEqual(IntentRouter.route("включи мою волну"), .local(.wave(.yandexPersonal)))
        XCTAssertEqual(IntentRouter.route("включи волну компании"), .local(.wave(.yandexCompany)))
    }

    func testANegatedOrQuotedWaveCommandNeverStartsAWave() {
        XCTAssertEqual(VoiceIntentParser.parse("не включай мою волну"), .unknown)
        XCTAssertEqual(VoiceIntentParser.parse("скажи «включи мою волну»"), .unknown)
    }

    // MARK: - P0.1 company wave (synthetic guest data)

    /// A small fictitious company: two guests, one shared and one excluded
    /// artist each. No real person or profile is involved.
    private func company() -> EveningRoster {
        var roster = EveningRoster()
        roster.join(EveningGuest(name: "Гость A", artists: "Ария, Кино", excluded: "Мираж"))
        roster.join(EveningGuest(name: "Гость B", artists: "Кино, Наутилус"))
        return roster
    }

    func testTheCompanyOpeningSeedIsTheFirstGuestsFirstRealTaste() {
        let tastes = company().tasteOrder()
        XCTAssertEqual(tastes, ["Ария", "Кино", "Наутилус"])
        XCTAssertEqual(CompanyWavePlan.seedIndex(completedSongs: 0, tasteCount: tastes.count), 0)
    }

    func testTheCompanyWaveRotatesAfterEveryTwoNaturallyCompletedSongs() {
        let count = company().tasteOrder().count
        XCTAssertFalse(CompanyWavePlan.shouldRotate(completedSongs: 1))
        XCTAssertTrue(CompanyWavePlan.shouldRotate(completedSongs: 2))
        XCTAssertEqual(CompanyWavePlan.seedIndex(completedSongs: 2, tasteCount: count), 1)
        XCTAssertEqual(CompanyWavePlan.seedIndex(completedSongs: 4, tasteCount: count), 2)
        // After the last taste the rotation cycles back to the first guest.
        XCTAssertEqual(CompanyWavePlan.seedIndex(completedSongs: 6, tasteCount: count), 0)
    }

    func testAnExcludedArtistIsNeverUsedAsACompanySeed() {
        let excluded = company().artists(\.excluded)
        let tastes = company().tasteOrder().filter { !excluded.contains(MusicRecommender.normalize($0)) }
        XCTAssertFalse(tastes.contains("Мираж"))
        XCTAssertEqual(tastes, ["Ария", "Кино", "Наутилус"])
    }

    func testACompanyWithoutAnyTasteFallsBackToAPersonalWave() {
        var roster = EveningRoster()
        roster.join(EveningGuest(name: "Гость без вкусов"))
        XCTAssertTrue(roster.tasteOrder().isEmpty)
        XCTAssertNil(CompanyWavePlan.seedIndex(completedSongs: 0, tasteCount: 0))
    }
}
