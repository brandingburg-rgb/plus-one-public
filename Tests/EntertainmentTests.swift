import Foundation
import XCTest
@testable import PlusOne

final class EntertainmentTests: XCTestCase {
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
