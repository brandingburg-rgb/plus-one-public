import Foundation
import XCTest
@testable import PlusOne

final class EntertainmentTests: XCTestCase {
    func testEveningStorageAndWithdrawal() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var party = EveningRoster()
        party.add()
        party.add()
        XCTAssertEqual(party.guests.map(\.name), ["Гость 1", "Гость 2"])
        var guest = try XCTUnwrap(party.current)
        guest.artists = "Aurora, Friday"
        guest.note = "Только на вечер"
        party.save(guest)
        XCTAssertTrue(party.profiles[0].artists.isEmpty)
        guest.memory = true
        party.save(guest)
        party.photos[guest.id] = Data([1])
        party.end()
        XCTAssertTrue(party.guests.isEmpty && party.photos.isEmpty && !party.active)
        party.persist(defaults)
        var restored = EveningRoster.restore(defaults)
        XCTAssertEqual(restored.profiles, [guest])
        XCTAssertTrue(restored.guests.isEmpty)
        restored.join(guest)
        XCTAssertTrue(restored.artists(\.artists).contains(MusicRecommender.normalize("Friday")))
        guest.memory = false
        restored.save(guest)
        restored.persist(defaults)
        XCTAssertEqual(EveningRoster.restore(defaults).profiles[0].note, "")
    }

    func testProfileBackupRejectsDuplicatesAndDisabledMemoryData() throws {
        var guest = EveningGuest(name: "Гость 1", artists: "Friday", memory: true)
        var backup = LocalBackup(schema: 1, queue: [], favorites: [], dislikes: [], duckingPercent: 15,
                                 followUpSeconds: 10, gamesFinished: 0, profiles: [guest])
        XCTAssertEqual(try LocalBackup.decode(backup.encode()), backup)
        backup.profiles = [guest, guest]
        XCTAssertThrowsError(try backup.encode())
        guest.memory = false
        backup.profiles = [guest]
        XCTAssertThrowsError(try backup.encode())
    }

    func testCharadesNeverRepeatsSecret() {
        var game = EntertainmentEngine()
        game.start(.charades, category: 0, people: 2)
        game.reveal()
        XCTAssertNotNil(game.card)
        XCTAssertNil(game.repeatableQuestion)
    }

    func testQuizNavigationDoesNotStartOrResetGame() {
        var engine = EntertainmentEngine()
        engine.setupGame = .charades
        for command in ["давай сыграем в викторину", "давай сыграем викторину", "давай викторину",
                        "хочу сыграть в викторину", "хочу поиграть в викторину", "открой викторину",
                        "запусти викторину"] {
            XCTAssertEqual(EntertainmentEngine.requestedGame(command), .quiz)
            _ = engine.openQuizSetup()
            XCTAssertEqual(engine.phase, .setup)
            XCTAssertEqual(engine.setupGame, .quiz)
        }
        engine.start(.quiz, category: 8, people: 2, length: 10)
        let question = engine.activeQuestion
        _ = engine.openQuizSetup()
        XCTAssertEqual(engine.activeQuestion, question)
        XCTAssertEqual(engine.phase, .playing)
    }

    func testQuizMaintainsAbsoluteLevelsThroughResultsAndExit() throws {
        var game = EntertainmentEngine()
        func level(_ speaking: Bool, result: Bool = false) -> Int {
            QuizLevel.target(visible: true, quiz: game.game == .quiz, playing: game.phase == .playing,
                             results: result, speaking: speaking) ?? 100
        }
        XCTAssertEqual(level(false), 100)
        game.start(.quiz, category: 8, people: 2, length: 5, shuffled: false)
        for _ in 0..<5 {
            XCTAssertEqual(level(false), 10)
            XCTAssertEqual(level(true), 10)
            let correct = try XCTUnwrap(game.card?.correct)
            game.answer(correct)
            XCTAssertEqual(level(false), 10)
            game.advance()
        }
        XCTAssertEqual(game.phase, .finished)
        XCTAssertEqual(level(true, result: true), 10)
        XCTAssertEqual(level(false), 100)
        XCTAssertNil(QuizLevel.target(visible: false, quiz: true, playing: true, results: false, speaking: false))
        XCTAssertNil(QuizLevel.target(visible: true, quiz: false, playing: true, results: false, speaking: false))
    }

    func testMixedQuizHasThirtyDistinctQuestionsAndRejectsAStaleAnswer() throws {
        var engine = EntertainmentEngine()
        engine.start(.quiz, category: 8, people: 2, length: 30)
        XCTAssertEqual(engine.deck.count, 30)
        XCTAssertEqual(Set(engine.deck.compactMap(\.id)).count, 30)
        let previous = try XCTUnwrap(engine.question)
        engine.advance()
        let current = try XCTUnwrap(engine.question)
        let index = try XCTUnwrap(engine.card?.correct)
        engine.answer(index, expected: previous)
        XCTAssertEqual(engine.scores, [0, 0])
        engine.answer(index, expected: current)
        engine.answer(index, expected: current)
        XCTAssertEqual(engine.scores, [0, 1])
        let card = PartyCard(text: "Сколько?", choices: ["Четыре", "Три", "Шесть"], correct: 2)
        XCTAssertEqual(card.voiceChoice("Правильный ответ шесть"), 2)
        XCTAssertEqual(card.voiceChoice("Ответ 6"), 2)
        XCTAssertEqual(card.voiceChoice("Вариант Б"), 1)
        XCTAssertNil(card.voiceChoice("Ответ неизвестен"))
    }

    func testDiagnosticTimelineBoundsEventsAndSeparatesManualAttempts() throws {
        var timeline = DiagnosticTimeline()
        timeline.start(route: .bluetooth, conditions: .threeMeters, router: .init())
        for _ in 0..<300 { timeline.record(.routed) }
        timeline.record(.attempt)
        timeline.record(.wakeCandidate, durationMs: 0)
        timeline.record(.wakeConfirmed, durationMs: 240)
        var usage = BYOKUsage()
        usage.record(.init(promptTokens: 20, completionTokens: 12), success: true)
        timeline.finish(router: .init(usage))
        timeline.record(.attempt)
        XCTAssertEqual(timeline.events.count, 256)
        XCTAssertEqual(timeline.counters.attempts, 1)
        XCTAssertEqual(timeline.counters.confirmed, 1)
        XCTAssertEqual(timeline.session?.difference?.requests, 1)
        let json = String(decoding: try JSONEncoder().encode(timeline.events), as: UTF8.self)
        XCTAssertTrue(json.contains("wakeConfirmed"))
        XCTAssertFalse(json.contains("transcript"))
    }

    @MainActor
    func testDiagnosticDocumentContainsOnlyExplicitFields() throws {
        let report = DiagnosticReport(version: "10.6.4", build: "19", system: "26.2", deviceFamily: "iPad",
            capture: .init(microphoneAvailable: true, recognitionActive: false, engineRunning: false,
                           awaitingName: false, awaitingReply: false, route: .builtIn),
            playback: .init(playing: false, queueCount: 2, reserveCount: 0, artistCount: 0,
                            completedSongs: 0, launchFailures: 0, navigationPending: false),
            router: .init(), completedGames: 1, wake: .init(), session: nil, events: [])
        XCTAssertTrue(report.filename().hasPrefix("PLUSONE_Diagnostics_v10.6.4_"))
        let document = try DiagnosticDocument(report: report)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["schema", "version", "build", "system", "deviceFamily", "capture",
                                          "playback", "router", "completedGames", "wake", "events"])
        XCTAssertEqual((payload["router"] as? [String: Any])?["costKnown"] as? Bool, false)
    }

    func testDiagnosticHistoryRestoresBoundedEventsFromLocalStorage() throws {
        let name = "plusone.test.diagnostics." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var timeline = DiagnosticTimeline()
        for _ in 0..<300 { timeline.record(.wakeCandidate) }
        timeline.save(to: defaults)
        let restored = DiagnosticTimeline.restore(from: defaults)
        XCTAssertEqual(restored.events.count, 256)
        XCTAssertEqual(restored.counters.candidates, 300)
        DiagnosticTimeline().save(to: defaults)
        XCTAssertTrue(DiagnosticTimeline.restore(from: defaults).events.isEmpty)
    }

    func testSimilarThemeSearchesNewDirectionsAfterItsFirstCandidates() {
        let candidate = MusicSelection.Candidate(title: "First", artist: "Artist B")
        let selection = MusicSelection(kind: .similar, label: "West Coast", candidates: [candidate],
                                       relatedArtists: ["Artist A", "Artist C", "Artist D", "artist c"])
        var flow = ThemeRefill()
        flow.pending = [candidate]
        flow.seed(selection, sourceArtist: "Artist A")
        XCTAssertEqual(flow.next()?.text, "Artist B First")
        XCTAssertEqual(flow.next()?.text, "Artist C")
        XCTAssertEqual(flow.next()?.text, "Artist D")
        XCTAssertFalse(flow.hasWork)
    }
    func testQuizScoresOnceAndRotatesParticipants() {
        var engine = EntertainmentEngine()
        engine.start(.quiz, category: 0, people: 2, shuffled: false)
        engine.answer(1)
        engine.answer(1)
        XCTAssertEqual(engine.scores, [1, 0])
        engine.advance()
        XCTAssertEqual(engine.player, 1)
        engine.answer(2)
        XCTAssertEqual(engine.scores, [1, 1])
        engine.finish()
        XCTAssertEqual(engine.phase, .finished)
    }

    func testCharadesHidesWordAndRejectsLateGuess() {
        var engine = EntertainmentEngine()
        engine.start(.charades, category: 0, people: 2, shuffled: false)
        engine.reveal()
        XCTAssertTrue(engine.revealed)
        let start = Date(timeIntervalSince1970: 100)
        engine.startTimer(now: start)
        XCTAssertFalse(engine.revealed)
        engine.guessed(now: start.addingTimeInterval(46))
        XCTAssertTrue(engine.roundComplete)
        XCTAssertEqual(engine.scores, [0, 0])
        engine.advance()
        engine.startTimer(now: start)
        engine.guessed(now: start.addingTimeInterval(2))
        XCTAssertEqual(engine.scores, [0, 1])
    }

    func testConversationCardsAdvanceAndHaveNoAnswerStore() {
        var engine = EntertainmentEngine()
        engine.start(.conversation, category: 5, people: 2, shuffled: false)
        let first = engine.card
        engine.advance()
        XCTAssertNotEqual(first, engine.card)
        XCTAssertEqual(engine.deck.count, 5)
        for _ in 1..<5 { engine.advance() }
        XCTAssertEqual(engine.phase, .finished)
    }

    func testHistoryAndFivePerCategory() throws {
        let suite = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        for category in PartyGame.conversation.categories.indices {
            XCTAssertGreaterThanOrEqual(Set(TableRound.bank[category]).count, 30)
            var seen = Set<String>()
            for _ in 0..<6 {
                let round = TableRound.pick(category, past: TableRound.history(category, db), generated: nil)
                XCTAssertEqual(round.lines.count, 5)
                for line in round.lines {
                    XCTAssertTrue(seen.insert(line).inserted)
                    TableRound.show(line, category, db)
                }
            }
            for i in 0..<55 { TableRound.show("Вопрос \(i)?", category, db) }
            XCTAssertEqual(TableRound.history(category, db).count, 50)
        }
    }

    func testBadAndRepeatedBatches() {
        let lines = Array(TableRound.bank[0].prefix(5))
        XCTAssertEqual(TableRound.pick(0, past: [], generated: lines).source, "LLM")
        for invalid in [[], [" "], Array(repeating: lines[0], count: 5), lines + ["Лишний вопрос?"]] {
            XCTAssertEqual(TableRound.pick(0, past: [], generated: invalid).source, "local")
        }
        let next = TableRound.pick(0, past: lines, generated: lines)
        XCTAssertTrue(Set(next.lines).isDisjoint(with: lines))
        XCTAssertGreaterThan(next.rejected, 0)
        XCTAssertTrue(TableRound.similar("Какую смешную историю из детства ты помнишь?", "Какую забавную историю из детства ты помнишь?"))
    }

    func testStablePlayersAndTie() {
        for n in [2,3,6] {
            let guests = (0..<n).map { _ in EveningGuest(name: "Саша") }
            var engine = EntertainmentEngine()
            engine.start(.quiz, category: 8, people: n, participants: guests)
            for guest in guests {
                XCTAssertEqual(engine.players[engine.player].id, guest.id)
                engine.answer(engine.card!.correct!)
                engine.advance()
                XCTAssertEqual(engine.points[guest.id], 1)
            }
            XCTAssertEqual(engine.leaders.count, n)
        }
    }

    @MainActor
    func testQuizOwnsMusicLevelUntilExit() {
        let music = OneMusicLoginTest()
        music.updateQuizLevel(10)
        let first = music.duckingLease
        XCTAssertNotNil(first)
        let speech = music.reserveDuckingLease(percent: 15)
        music.releaseDuckingLease(speech)
        XCTAssertEqual(music.duckingLease, first)
        XCTAssertEqual(music.quizPercent,10)
        music.updateQuizLevel(nil)
        XCTAssertNil(music.duckingLease)
    }

    func testAvatarFileLifecycle() throws {
        let id = UUID()
        let data = Data([4,5,6])
        try AvatarStorage.write(data,id:id)
        XCTAssertEqual(try Data(contentsOf: AvatarStorage.url(id)), data)
        try AvatarStorage.write(nil,id:id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: AvatarStorage.url(id).path))
    }

    func testArtistCreditsDistinguishGroupAndCollaboration() {
        let group = CatalogTrack(albumID: 1, trackID: 1, title: "Fixture", artist: "Example, The Band", artistCredits: ["Example, The Band"])
        let duet = CatalogTrack(albumID: 1, trackID: 2, title: "Duet", artist: "Баста, Гость", artistCredits: ["Баста", "Гость"])
        let hit = CatalogTrack(albumID: 1, trackID: 3, title: "Hit", artist: "Баста")
        let titleOnly = CatalogTrack(albumID: 1, trackID: 4, title: "БАСТА", artist: "Другой артист")
        XCTAssertTrue(group.matchesArtist("Example, The Band"))
        XCTAssertFalse(group.matchesArtist("Example"))
        XCTAssertTrue(duet.matchesArtist("Баста"))
        XCTAssertEqual(VoiceIntentParser.voicedCatalogMatch(query: "басту", in: [titleOnly, duet, hit]),
                       .artistSelection("Баста", [duet, hit]))
        var refill = ThemeRefill()
        refill.remember([group, duet], favorites: [])
        XCTAssertEqual(refill.next()?.text, "Example, The Band")
        XCTAssertEqual(refill.next()?.text, "Баста")
        XCTAssertFalse(refill.hasWork)
        var specific = ThemeRefill()
        specific.useOnlyArtist("Гость")
        XCTAssertEqual(specific.next()?.text, "Гость")
        XCTAssertFalse(specific.hasWork)
    }

    func testHostSuggestsOnceFromTheEveningAndStopsAfterRefusal() {
        var evening = EveningContext()
        XCTAssertNil(ProactiveHost.offer(for: evening, alreadyOffered: false, declined: false))
        evening.record(person: "Расскажи про BMW")
        evening.record(person: "А какая у них самая быстрая?")
        evening.gameActive = false
        let car = ProactiveHost.offer(for: evening, alreadyOffered: false, declined: false)
        XCTAssertEqual(car?.kind, .game)
        XCTAssertEqual(car?.line.contains("автомобильную викторину"), true)
        XCTAssertNil(ProactiveHost.offer(for: evening, alreadyOffered: true, declined: false))
        XCTAssertNil(ProactiveHost.offer(for: evening, alreadyOffered: false, declined: true))
        evening.gameActive = true
        XCTAssertNil(ProactiveHost.offer(for: evening, alreadyOffered: false, declined: false))
        evening.gameActive = false
        // A quiet evening with only a generic turn: a joke fits, and playing
        // music lifts it to a toast. The host still needs one explicit turn —
        // it never speaks into a completely empty evening.
        evening.personTurns = []
        evening.record(person: "Спасибо за вечер")
        evening.musicPlaying = false
        XCTAssertEqual(ProactiveHost.offer(for: evening, alreadyOffered: false, declined: false)?.kind, .joke)
        evening.musicPlaying = true
        XCTAssertEqual(ProactiveHost.offer(for: evening, alreadyOffered: false, declined: false)?.kind, .toast)
    }

    func testHostToastReserveIsVariedAndNeverRepeatsBackToBack() {
        // AI-003: the accepted-offer line must not be one fixed sentence. The
        // reserve rotates so two consecutive offers never say the same thing,
        // and a direct toast/joke request is recognised.
        var evening = EveningContext()
        evening.record(person: "спасибо")
        evening.musicPlaying = true
        var seen: [String] = []
        for index in 0..<HostMaterial.toasts.count {
            let offer = ProactiveHost.offer(for: evening, alreadyOffered: false,
                                            declined: false, index: index)
            XCTAssertEqual(offer?.kind, .toast)
            seen.append(offer?.onAccept ?? "")
        }
        XCTAssertEqual(Set(seen).count, seen.count, "toasts must rotate, not repeat")
        XCTAssertGreaterThanOrEqual(HostMaterial.toasts.count, 4)
        XCTAssertGreaterThanOrEqual(HostMaterial.jokes.count, 4)
        XCTAssertTrue(HostMaterial.toasts.allSatisfy { !$0.isEmpty && $0.count <= 120 })
        XCTAssertEqual(HostMaterial.directRequest("предложи тост"), .toast)
        XCTAssertEqual(HostMaterial.directRequest("давай тост"), .toast)
        XCTAssertEqual(HostMaterial.directRequest("расскажи шутку"), .joke)
        XCTAssertEqual(HostMaterial.directRequest("давай анекдот"), .joke)
        XCTAssertNil(HostMaterial.directRequest("включи музыку"))
    }

    func testHostCadenceWaitsAnHourThenRandomTwentyToThirtyMinutes() {
        // P3: the first suggestion waits a real hour of active evening; after a
        // spoken suggestion the next one waits a random 20–30 minutes.
        let gap = HostCadence.nextGap(roll: 0.5)
        XCTAssertEqual(gap, 25 * 60, accuracy: 0.001)
        XCTAssertEqual(HostCadence.nextGap(roll: -1), 20 * 60, accuracy: 0.001)
        XCTAssertEqual(HostCadence.nextGap(roll: 2), 30 * 60, accuracy: 0.001)
        XCTAssertFalse(HostCadence.due(activeSeconds: 3599, lastSpokenAt: nil, gap: gap))
        XCTAssertTrue(HostCadence.due(activeSeconds: 3600, lastSpokenAt: nil, gap: gap))
        // Just one minute after the previous suggestion is not enough.
        XCTAssertFalse(HostCadence.due(activeSeconds: 3660, lastSpokenAt: 3600, gap: gap))
        XCTAssertTrue(HostCadence.due(activeSeconds: 3600 + gap, lastSpokenAt: 3600, gap: gap))
    }

    func testHostCadenceNeverAccumulatesMissedMinutes() {
        // A long background gap is not banked: the remaining wait is measured
        // from the clock, never from how many moments were skipped.
        let gap: Double = 20 * 60
        XCTAssertEqual(HostCadence.remaining(activeSeconds: 600, lastSpokenAt: nil, gap: gap), 3000)
        XCTAssertEqual(HostCadence.remaining(activeSeconds: 3600, lastSpokenAt: nil, gap: gap), 0)
        XCTAssertEqual(HostCadence.remaining(activeSeconds: 3600, lastSpokenAt: 3600, gap: gap), gap)
        XCTAssertEqual(HostCadence.remaining(activeSeconds: 3600 + gap, lastSpokenAt: 3600, gap: gap), 0)
        // A test may lower the first delay; the rule stays the same.
        XCTAssertTrue(HostCadence.due(activeSeconds: 0, lastSpokenAt: nil, firstDelay: 0, gap: gap))
    }

    /// The TZ asks for the cadence to be checked with a virtual clock at
    /// 59:59 / 60:00 / 80:00 / 110:00, then a deferred moment and a new evening.
    func testHostCadenceOnAVirtualClock() {
        // 20 minutes exactly, so the numbers are readable.
        let gap = HostCadence.nextGap(roll: 0)
        XCTAssertEqual(gap, 20 * 60, accuracy: 0.001)
        // Before the hour: nothing.
        XCTAssertFalse(HostCadence.due(activeSeconds: 59 * 60 + 59, lastSpokenAt: nil, gap: gap))
        // The first suggestion is due exactly at one hour.
        XCTAssertTrue(HostCadence.due(activeSeconds: 60 * 60, lastSpokenAt: nil, gap: gap))
        // Spoken at 60:00, so the next is due at 80:00, not before.
        XCTAssertFalse(HostCadence.due(activeSeconds: 79 * 60 + 59, lastSpokenAt: 3600, gap: gap))
        XCTAssertTrue(HostCadence.due(activeSeconds: 80 * 60, lastSpokenAt: 3600, gap: gap))
        // Spoken at 80:00 and again at 110:00 (a 30-minute gap): each is due on
        // its own boundary, so a skipped moment never shifts the next one.
        XCTAssertTrue(HostCadence.due(activeSeconds: 110 * 60, lastSpokenAt: 80 * 60, gap: 30 * 60))
        XCTAssertFalse(HostCadence.due(activeSeconds: 109 * 60 + 59, lastSpokenAt: 80 * 60, gap: 30 * 60))
        // A new evening resets the clock and the last-spoken mark.
        XCTAssertFalse(HostCadence.due(activeSeconds: 0, lastSpokenAt: nil, gap: gap))
    }

    func testHostEveningContextStaysBoundedAndClassifiesReplies() {
        var evening = EveningContext()
        for index in 0..<20 { evening.record(person: "фраза \(index)") }
        XCTAssertEqual(evening.personTurns.count, evening.limit)
        XCTAssertEqual(evening.personTurns.last, "фраза 19")
        evening.record(person: "   ")
        XCTAssertEqual(evening.personTurns.count, evening.limit)
        XCTAssertEqual(ProactiveHost.answer(to: "нет"), .decline)
        XCTAssertEqual(ProactiveHost.answer(to: "давай"), .accept)
        XCTAssertEqual(ProactiveHost.answer(to: "расскажи шутку"), .accept)
        XCTAssertEqual(ProactiveHost.answer(to: "поставь музыку"), .dismiss)
    }

    func testBackupStrictSchemaAndAppFolderBoundary() async throws {
        let value = LocalBackup(schema: 1, queue: ["https://music.yandex.ru/album/1/track/2"],
                                favorites: [], dislikes: [], duckingPercent: 15, followUpSeconds: 10, gamesFinished: 1)
        let data = try value.encode()
        XCTAssertEqual(try LocalBackup.decode(data), value)
        let provider = YandexDiskStorageProvider { request in
            switch request {
            case let .read(path): XCTAssertEqual(path, "app:/plusone-backup.json"); return data
            case let .write(path, payload):
                XCTAssertEqual(path, "app:/plusone-backup.json")
                XCTAssertEqual(try LocalBackup.decode(payload), value)
                return Data()
            }
        }
        try await provider.backup(value)
        let result = try await provider.restore()
        XCTAssertEqual(result, value)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["extra"] = "fixture"
        XCTAssertThrowsError(try LocalBackup.decode(JSONSerialization.data(withJSONObject: fields)))
        fields.removeValue(forKey: "extra")
        fields["queue"] = ["https://example.org/asset"]
        XCTAssertThrowsError(try LocalBackup.decode(JSONSerialization.data(withJSONObject: fields)))
        XCTAssertThrowsError(try LocalBackup.decode(Data(count: LocalBackup.limit + 1)))
    }

    // MARK: - Quiz bank, round floor and draw

    func testEveryQuizCategoryIsPlayableAndNeverStartsAnEmptyRound() {
        // Every concrete category the picker offers must produce a round.
        for category in 0..<8 {
            XCTAssertFalse(PartyCard.deck(for: .quiz, category: category).isEmpty,
                           "quiz category \(category) has no questions")
            var engine = EntertainmentEngine()
            engine.start(.quiz, category: category, people: 2)
            XCTAssertEqual(engine.phase, .playing, "category \(category) must start a round")
            XCTAssertFalse(engine.deck.isEmpty)
        }
        // An out-of-range category is refused, never an empty round.
        var engine = EntertainmentEngine()
        engine.start(.quiz, category: 9, people: 2)
        XCTAssertEqual(engine.phase, .setup)
        XCTAssertTrue(engine.deck.isEmpty)
    }

    func testQuizRoundHasDistinctQuestionsAndABoundedDeck() {
        let bank = PartyCard.deck(for: .quiz, category: 8)
        XCTAssertGreaterThanOrEqual(bank.count, 37)
        XCTAssertEqual(Set(bank.compactMap(\.id)).count, bank.count, "bank ids must be unique")
        var engine = EntertainmentEngine()
        engine.start(.quiz, category: 8, people: 2, length: 30)
        XCTAssertEqual(engine.deck.count, 30)
        XCTAssertEqual(Set(engine.deck.compactMap(\.id)).count, 30, "a round must not repeat a question")
        // The deck never exceeds the bank: a request for more than exists is
        // clamped instead of looping forever looking for a fresh question.
        engine.start(.quiz, category: 8, people: 2, length: 500)
        XCTAssertEqual(engine.deck.count, bank.count)
        XCTAssertEqual(Set(engine.deck.compactMap(\.id)).count, bank.count)
    }

    // MARK: - Long-term memory view, edit and delete

    func testGuestTasteOrderKeepsEachGuestAndDropsExcludedArtists() {
        // BUG-005: the taste order reflects the real company — first guest
        // first, both guests represented, each guest's exclusions removed.
        var roster = EveningRoster()
        roster.join(EveningGuest(name: "Аня", artists: "Мираж, Кино", excluded: "Кино"))
        roster.join(EveningGuest(name: "Пётр", artists: "Сплин"))
        XCTAssertEqual(roster.tasteOrder(), ["Мираж", "Сплин"])
        // With no known tastes the order stays empty so the flow falls back to
        // the neutral starter rotation rather than a fixed artist.
        XCTAssertTrue(EveningRoster().tasteOrder().isEmpty)
    }

    func testMemoryProfileCanBeEditedDeletedAndPersisted() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var roster = EveningRoster()
        var guest = EveningGuest(name: "Саша", artists: "Friday", memory: true)
        roster.save(guest)
        XCTAssertEqual(roster.profiles.count, 1)

        // Editing the voluntary interests is kept.
        guest.artists = "Zivert"
        guest.note = "любит викторину про кино"
        roster.save(guest)
        XCTAssertEqual(roster.profiles.first?.artists, "Zivert")
        XCTAssertEqual(roster.profiles.first?.note, "любит викторину про кино")

        // Persisting and restoring keeps the long-term memory, not a transcript.
        roster.persist(defaults)
        let restored = EveningRoster.restore(defaults)
        XCTAssertEqual(restored.profiles.first?.memory, true)
        XCTAssertEqual(restored.profiles.first?.artists, "Zivert")

        // Turning memory off must drop interests while the name and avatar stay.
        var off = guest
        off.memory = false
        XCTAssertFalse(off.note.isEmpty, "the raw value still carries the note")
        XCTAssertEqual(off.permanent.artists, "")
        XCTAssertEqual(off.permanent.note, "")
        XCTAssertEqual(off.permanent.name, "Саша")

        // Leaving the company drops the active guest but keeps the saved profile.
        roster.remove(guest.id)
        XCTAssertTrue(roster.guests.isEmpty)
        XCTAssertTrue(roster.profiles.contains { $0.id == guest.id }, "a saved profile survives leaving the company")

        // Deleting the profile removes it for good.
        roster.profiles.removeAll { $0.id == guest.id }
        roster.persist(defaults)
        XCTAssertTrue(EveningRoster.restore(defaults).profiles.isEmpty)
    }

    func testQuizDrawAndWinnerUseStableIds() {
        var engine = EntertainmentEngine()
        let guests = [EveningGuest(name: "Саша"), EveningGuest(name: "Саша"), EveningGuest(name: "Женя")]
        engine.start(.quiz, category: 0, people: 3, shuffled: false, participants: guests)
        // Duplicate display names must not merge two distinct players.
        XCTAssertEqual(Set(engine.players.map(\.id)).count, 3)
        for _ in 0..<3 {
            engine.answer(engine.card!.correct!)
            engine.advance()
        }
        // Two correct answers, one wrong: a single leader, not a tie.
        engine.answer(engine.card!.correct!)
        engine.advance()
        engine.answer((engine.card!.correct! + 1) % engine.card!.choices.count)
        engine.finish()
        XCTAssertFalse(engine.leadsTied)
        XCTAssertEqual(engine.leaders.count, 1)

        // An even split is an honest draw.
        var tie = EntertainmentEngine()
        tie.start(.quiz, category: 0, people: 2, shuffled: false)
        for _ in 0..<4 {
            tie.answer(tie.card!.correct!)
            tie.advance()
        }
        tie.finish()
        XCTAssertTrue(tie.leadsTied)
        XCTAssertEqual(tie.leaders.count, 2)
        XCTAssertEqual(tie.summary, "Ничья! Отличная игра.")
    }
}
