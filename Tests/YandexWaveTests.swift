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
        for owner in [NextTrackOwner.yandexTrack, .yandexPersonal, .yandexCompany, .yandexEra] {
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
        wave.evidence = .positionMoving
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · источник не подтверждён")
        wave.evidence = .transition
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · источник не подтверждён")
        wave.evidence = .sourceConfirmed
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · волна по треку")
    }

    func testTransitionAloneCannotIdentifyTheSource() {
        var wave = session(.yandexPersonal)
        XCTAssertEqual(wave.evidence, .requested)
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · источник не подтверждён")
        wave.confirmedTransitions += 1
        wave.evidence = .transition
        XCTAssertEqual(wave.sourceLabel, "Яндекс Музыка · источник не подтверждён")
    }

    func testStableEraUsesOneTopicBeforeArtistRefill() {
        var reserve = ThemeRefill()
        reserve.catalogTopic = "музыка 90-х"
        XCTAssertTrue(reserve.hasWork)
        XCTAssertEqual(reserve.next()?.text, "музыка 90-х")
        XCTAssertNil(reserve.next())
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

    // MARK: - P1 era wave

    func testAnEraRequestBecomesItsOwnWaveAndNeverABandDiscography() {
        // The decade is turned into a plain music query. It must never be the
        // discography of a fixed band ("Hi-Fi", "Отпетые мошенники").
        XCTAssertEqual(EraWave.query(for: "поставь музыку 90-х"), "музыка 90-х")
        XCTAssertEqual(EraWave.query(for: "включи 90-е"), "музыка 90-х")
        XCTAssertEqual(EraWave.query(for: "музыка девяностых"), "музыка 90-х")
        XCTAssertEqual(EraWave.query(for: "спокойная музыка 80-х"), "спокойная музыка 80-х")
        XCTAssertEqual(EraWave.query(for: "что-нибудь танцевальное из девяностых"),
                       "танцевальная музыка 90-х")
        for spoken in ["музыка 90-х", "музыка девяностых"] {
            let query = EraWave.query(for: spoken)
            XCTAssertEqual(query?.contains("Hi-Fi"), false)
            XCTAssertEqual(query?.contains("Отпетые"), false)
        }
        XCTAssertNil(EraWave.query(for: "поставь Баста Сансара"))
        // A numeric tail is a title, not an era.
        XCTAssertNil(EraWave.query(for: "поставь трек 90210"))
        XCTAssertEqual(EraWave.query(for: "включи 90ые"), "музыка 90-х")
    }

    func testTheEraWaveOpensTheRealYandexSearch() {
        let url = EraWave.searchURL(for: "музыка 90-х")
        XCTAssertEqual(url?.hasPrefix("https://music.yandex.ru/search?"), true)
        XCTAssertEqual(url?.contains("90"), true)
        XCTAssertNil(EraWave.searchURL(for: "просто песня"))
    }

    func testSpokenEraRequestsAreRecognisedBeforeAGenericTrackSearch() {
        // The parser passes the normalized phrase, the same way it does for a
        // named track request.
        XCTAssertEqual(VoiceIntentParser.parse("Поставь музыку 90-х"), .waveEra("поставь музыку 90 х"))
        XCTAssertEqual(VoiceIntentParser.parse("Включи 90-е"), .waveEra("включи 90 е"))
        // An ordinary named request is still a catalog search, not an era wave.
        XCTAssertEqual(VoiceIntentParser.parse("Поставь Баста Сансара"), .playQuery("баста сансара"))
        XCTAssertEqual(VoiceIntentParser.parse("не включай музыку 90-х"), .unknown)
        XCTAssertEqual(IntentRouter.route("поставь музыку 90-х"),
                       .local(.waveEra("поставь музыку 90 х")))
    }

    // MARK: - P1 one deferred manual order

    private func order(title: String, owner: NextTrackOwner = .yandexTrack) -> DeferredOrder {
        DeferredOrder(track: YandexTrackReference("https://music.yandex.ru/album/1/track/2")!,
                      title: title, artist: "B Artist", returnOwner: owner,
                      returnSeedLabel: "A — Seed", returnURL: "https://music.yandex.ru/album/9/track/8")
    }

    func testTheOrderNeverStartsWhileTheMusicIsPausedOfflineOrDucked() {
        let placed = order(title: "B")
        XCTAssertTrue(DeferredOrderPlan.canStart(placed, paused: false, networkDown: false, ducked: false))
        XCTAssertFalse(DeferredOrderPlan.canStart(placed, paused: true, networkDown: false, ducked: false))
        XCTAssertFalse(DeferredOrderPlan.canStart(placed, paused: false, networkDown: true, ducked: false))
        XCTAssertFalse(DeferredOrderPlan.canStart(placed, paused: false, networkDown: false, ducked: true))
        XCTAssertFalse(DeferredOrderPlan.canStart(nil, paused: false, networkDown: false, ducked: false))
    }

    func testTheOrderStartsOnceAndThenOwesTheOriginalWaveAReturn() {
        var placed = order(title: "B")
        XCTAssertFalse(placed.isSpent)
        XCTAssertFalse(DeferredOrderPlan.needsReturn(placed))
        placed = DeferredOrderPlan.started(placed)
        XCTAssertTrue(placed.isSpent)
        XCTAssertEqual(placed.launches, 1)
        XCTAssertTrue(DeferredOrderPlan.needsReturn(placed))
        // A second natural end never relaunches the spent order.
        XCTAssertFalse(DeferredOrderPlan.canStart(placed, paused: false, networkDown: false, ducked: false))
    }

    func testASecondOrderReplacesBButKeepsTheOriginalReturnTarget() {
        let first = order(title: "B1", owner: .yandexCompany)
        let second = DeferredOrder(track: YandexTrackReference("https://music.yandex.ru/album/3/track/4")!,
                                   title: "B2", artist: "Other", returnOwner: .yandexPersonal,
                                   returnSeedLabel: "personal", returnURL: "https://music.yandex.ru/")
        let replaced = DeferredOrderPlan.place(first, with: second)
        XCTAssertEqual(replaced.track.trackID, 4)
        XCTAssertEqual(replaced.title, "B2")
        // B2 must not become the new base: the return target stays the first wave.
        XCTAssertEqual(replaced.returnOwner, .yandexCompany)
        XCTAssertEqual(replaced.returnSeedLabel, "A — Seed")
        XCTAssertEqual(replaced.returnURL, "https://music.yandex.ru/album/9/track/8")
    }
}
