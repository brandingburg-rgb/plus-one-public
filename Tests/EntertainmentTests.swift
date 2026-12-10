import Foundation
import XCTest
@testable import PlusOne

final class EntertainmentTests: XCTestCase {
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
    func testDiagnosticFileContainsOnlyExplicitFieldsAndCanBeRemoved() throws {
        let report = DiagnosticReport(version: "10.6.3", build: "18", system: "26.2", deviceFamily: "iPad",
            capture: .init(microphoneAvailable: true, recognitionActive: false, engineRunning: false,
                           awaitingName: false, awaitingReply: false, route: .builtIn),
            playback: .init(playing: false, queueCount: 2, reserveCount: 0, artistCount: 0,
                            completedSongs: 0, launchFailures: 0, navigationPending: false),
            router: .init(), completedGames: 1, wake: .init(), session: nil, events: [])
        let file = try report.makeFile()
        defer { DiagnosticShare.clean(file) }
        XCTAssertTrue(file.lastPathComponent.hasPrefix("PLUSONE_Diagnostics_v10.6.3_"))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["schema", "version", "build", "system", "deviceFamily", "capture",
                                          "playback", "router", "completedGames", "wake", "events"])
        XCTAssertEqual((payload["router"] as? [String: Any])?["costKnown"] as? Bool, false)
        DiagnosticShare.clean(file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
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
        engine.advance()
        XCTAssertEqual(engine.phase, .finished)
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
}
