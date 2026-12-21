import Foundation
import XCTest
@testable import PlusOne

final class LyricsTests: XCTestCase {
    private let song = SongKey(title: "Cool Out", artist: "Imagine Dragons", durationSeconds: 218)

    // The live search returned several 218-second releases with different timing.
    // These records reproduce the collision with synthetic text only.
    private func record(_ id: Int, album: String = "Origins", duration: Double = 218,
                        artist: String = "Imagine Dragons", lrc: String? = "[00:02.00] Test line",
                        plain: String? = nil, yaml: String? = nil) -> [String: Any] {
        ["id": id, "trackName": "Cool Out", "artistName": artist, "albumName": album,
         "duration": duration, "instrumental": false, "hasWordSync": yaml != nil,
         "syncedLyrics": lrc as Any? ?? NSNull(), "plainLyrics": plain as Any? ?? NSNull(),
         "lyricsfile": yaml as Any? ?? NSNull()]
    }

    private func reply(_ request: URLRequest, _ status: Int, _ body: Any) throws -> (Data, URLResponse) {
        let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                                                   httpVersion: nil, headerFields: nil))
        return (try JSONSerialization.data(withJSONObject: body, options: [.fragmentsAllowed]), response)
    }

    func testExactSignatureResolvesPreviouslyRejectedCoolOut() async throws {
        let result = try await LyricsAPI.fetch(song: song, album: "Origins") { request in
            let url = try XCTUnwrap(request.url)
            let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            if url.path == "/api/search" {
                return try self.reply(request, 200, [self.record(996417), self.record(9, album: "Origins Deluxe", lrc: "[00:03.00] Test line")])
            }
            XCTAssertEqual(url.path, "/api/get")
            XCTAssertEqual(query.first { $0.name == "album_name" }?.value, "Origins")
            XCTAssertEqual(query.first { $0.name == "duration" }?.value, "218")
            return try self.reply(request, 200, self.record(996417))
        }
        XCTAssertEqual(result.recordID, 996417)
        XCTAssertEqual(result.mode, .lines)
        XCTAssertEqual(result.activeIndex(at: 2), 0)
    }

    func testUnknownAlbumIsOmittedAndExactMetadataIsValidated() async throws {
        let result = try await LyricsAPI.fetch(song: song) { request in
            let url = try XCTUnwrap(request.url)
            let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertFalse(query.contains { $0.name == "album_name" })
            if url.path == "/api/get" {
                return try self.reply(request, 200, self.record(1, duration: 29))
            }
            return try self.reply(request, 200, [self.record(2, artist: "Other Artist"),
                                                 self.record(3, duration: 219, artist: "IMAGINE DRÁGONS")])
        }
        XCTAssertEqual(result.recordID, 3)
    }

    func testAmbiguityAndHTTPFailuresAreDistinct() async throws {
        do {
            _ = try await LyricsAPI.fetch(song: song) { request in
                if request.url?.path == "/api/get" { return try self.reply(request, 404, [:]) }
                return try self.reply(request, 200, [self.record(1), self.record(2, album: "Origins Deluxe", lrc: "[00:03.00] Test line")])
            }
            XCTFail("Expected an ambiguous version")
        } catch LyricsRequestError.ambiguous { }

        for status in [429, 500] {
            do {
                _ = try await LyricsAPI.fetch(song: song) { request in
                    XCTAssertEqual(request.url?.path, "/api/get")
                    return try self.reply(request, status, [:])
                }
                XCTFail("Expected HTTP failure")
            } catch LyricsRequestError.rateLimited { XCTAssertEqual(status, 429) }
              catch LyricsRequestError.http(let code) { XCTAssertEqual(code, status) }
        }
        let missing = try await LyricsAPI.fetch(song: song) { request in
            if request.url?.path == "/api/get" { return try self.reply(request, 404, [:]) }
            return try self.reply(request, 200, [])
        }
        XCTAssertEqual(missing.mode, .unavailable)
    }

    func testDecodeTimeoutAndInvalidTimingAreDistinct() async throws {
        do {
            _ = try await LyricsAPI.fetch(song: song) { try self.reply($0, 200, [:]) }
            XCTFail("Expected invalid JSON shape")
        } catch LyricsRequestError.decode { }
        do {
            _ = try await LyricsAPI.fetch(song: song) { _ in throw URLError(.timedOut) }
            XCTFail("Expected transport error")
        } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        do {
            _ = try await LyricsAPI.fetch(song: song) { request in
                try self.reply(request, 200, self.record(1, lrc: "[00:90] invalid"))
            }
            XCTFail("Expected invalid timing")
        } catch LyricsRequestError.invalidLyrics { }
    }

    func testMetadataOnlySearchResultIsHydratedByID() async throws {
        let document = try await LyricsAPI.fetch(song: song, album: "Origins") { request in
            switch request.url?.path {
            case "/api/get": return try self.reply(request, 404, [:])
            case "/api/search": return try self.reply(request, 200, [self.record(996417, lrc: nil)])
            case "/api/get/996417": return try self.reply(request, 200, self.record(996417))
            default: XCTFail("Unexpected endpoint"); throw URLError(.badURL)
            }
        }
        XCTAssertEqual(document.mode, .lines)
    }

    func testBUG010NoAccessibleTextWhenTheExactVersionHasNoneAndNoAlbumIsKnown() async throws {
        // The version-matching record (exact title/artist/duration) carries no
        // text. Without a known album a broad search must not put another
        // version's text (here a longer, different album release) under this
        // track: the app reports honestly that the text is unavailable.
        let document = try await LyricsAPI.fetch(song: song) { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/api/get" { return try self.reply(request, 200, self.record(1, lrc: nil)) }
            if url.path == "/api/search" {
                return try self.reply(request, 200, [
                    self.record(1, lrc: nil),
                    self.record(2, album: "Origins Deluxe", lrc: "[00:03.00] Deluxe line"),
                ])
            }
            XCTFail("No other endpoint is expected"); throw URLError(.badURL)
        }
        XCTAssertEqual(document.mode, .unavailable)
        XCTAssertNil(document.recordID)
    }

    func testBUG010WithAKnownAlbumAnAlbumSearchIsStillAllowed() async throws {
        // When the album is known the search is scoped to that album, so an
        // album release whose exact-duration record lacked text can still be
        // resolved from the same album's listing.
        let document = try await LyricsAPI.fetch(song: song, album: "Origins") { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/api/get" { return try self.reply(request, 200, self.record(1, lrc: nil)) }
            if url.path == "/api/search" {
                let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                XCTAssertEqual(query.first { $0.name == "album_name" }?.value, "Origins")
                return try self.reply(request, 200, [self.record(1, album: "Origins", lrc: "[00:03.00] Test line")])
            }
            XCTFail("No other endpoint is expected"); throw URLError(.badURL)
        }
        XCTAssertEqual(document.mode, .lines)
    }

    func testLRCOffsetUnicodeRepeatedTimestampsAndPause() {
        let lines = LyricsParser.parseLRC("[00:04][00:01.50]  Слово 🎵\n[00:03]\n[offset:250]\n[00:60] invalid")
        XCTAssertEqual(lines.map(\.start), [1.75, 3.25, 4.25])
        XCTAssertEqual(lines.map(\.text), ["Слово 🎵", "", "Слово 🎵"])
        XCTAssertEqual(lines.first?.end, 3.25)
    }

    func testLyricsfileQuotesIntervalsAndLRCFallback() throws {
        let yaml = """
        version: '1.0'
        lines:
        - text: "It's a test"
          start_ms: 2000
          end_ms: 4000
          words:
          - text: 'It''s a '
            start_ms: 2000
          - text: test
            start_ms: 3000
        """
        let decode = { (fields: [String: Any]) in
            try JSONDecoder().decode(LyricsRecord.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let document = LyricsParser.document(from: try decode(record(1, yaml: yaml)))
        XCTAssertEqual(document.mode, .words)
        XCTAssertEqual(document.lines.first?.words.map(\.text), ["It's a ", "test"])
        XCTAssertEqual(document.lines.first?.end, 4)
        XCTAssertNil(document.activeIndex(at: 4))
        let invalidYAML = yaml.replacingOccurrences(of: "start_ms: 2000", with: "start_ms: -1")
        let fallback = LyricsParser.document(from: try decode(record(2, yaml: invalidYAML)))
        XCTAssertEqual(fallback.mode, .lines)
        let plain = LyricsParser.document(from: try decode(record(3, lrc: nil, plain: "A test")))
        XCTAssertEqual(plain.mode, .plain)
        XCTAssertTrue(plain.lines.isEmpty)
    }

    @MainActor
    func testRetryReplacesNegativeAndPositiveCache() async {
        var calls = 0
        let store = KaraokeStore(debounceNanoseconds: 0) { _, _ in
            calls += 1
            return calls == 1 ? .unavailable : Self.document(id: calls)
        }
        await store.load(song)
        XCTAssertEqual(store.document?.mode, .unavailable)
        await store.load(song, retry: 1)
        XCTAssertEqual(store.document?.recordID, 2)
        await store.load(song, retry: 1)
        XCTAssertEqual(calls, 2)
        await store.load(song, retry: 2)
        XCTAssertEqual(store.document?.recordID, 3)
    }

    @MainActor
    func testTemporaryFailureDoesNotPoisonCacheAndAlbumVersionsStaySeparate() async {
        var calls = 0
        let store = KaraokeStore(debounceNanoseconds: 0) { _, album in
            calls += 1
            if calls == 1 { throw LyricsRequestError.http(500) }
            return Self.document(id: album == "Origins" ? 2 : 3)
        }
        await store.load(song, album: "Origins")
        XCTAssertNil(store.document)
        XCTAssertNotNil(store.error)
        await store.load(song, album: "Origins")
        XCTAssertEqual(store.document?.recordID, 2)
        XCTAssertNil(store.error)
        await store.load(song, album: "Origins Deluxe")
        XCTAssertEqual(store.document?.recordID, 3)
        await store.load(song, album: "Origins")
        XCTAssertEqual(store.document?.recordID, 2)
        XCTAssertEqual(calls, 3)
    }

    @MainActor
    func testOlderLoadsCannotPublishAcrossTrackChanges() async {
        let second = SongKey(title: "Second", artist: "Test", durationSeconds: 218)
        let third = SongKey(title: "Third", artist: "Test", durationSeconds: 218)
        let startedA = expectation(description: "first load started")
        let startedB = expectation(description: "second load started")
        var pending: [SongKey: CheckedContinuation<KaraokeDocument, Never>] = [:]
        let store = KaraokeStore(debounceNanoseconds: 0) { song, _ in
            if song == third { return Self.document(id: 3) }
            return await withCheckedContinuation { continuation in
                pending[song] = continuation
                if song == second { startedB.fulfill() } else { startedA.fulfill() }
            }
        }
        let firstLoad = Task { await store.load(song) }
        await fulfillment(of: [startedA], timeout: 2)
        let secondLoad = Task { await store.load(second) }
        await fulfillment(of: [startedB], timeout: 2)
        firstLoad.cancel()
        await store.load(third)
        pending[second]?.resume(returning: Self.document(id: 2))
        pending[song]?.resume(returning: Self.document(id: 1))
        if pending.count == 2 {
            await firstLoad.value
            await secondLoad.value
        }
        XCTAssertEqual(store.song, third)
        XCTAssertEqual(store.document?.recordID, 3)
        XCTAssertFalse(store.loading)
    }

    private static func document(id: Int) -> KaraokeDocument {
        KaraokeDocument(recordID: id, mode: .plain, lines: [], plain: "Test", matchedDuration: 218)
    }
}

final class KaraokeWindowTests: XCTestCase {
    private func document(_ lrc: String) -> KaraokeDocument {
        KaraokeDocument(recordID: 1, mode: .lines, lines: LyricsParser.parseLRC(lrc),
                        plain: "", matchedDuration: 60)
    }

    func testWindowKeepsPreviousCurrentAndNextOnly() {
        let doc = document("""
        [00:00] One
        [00:10] Two
        [00:20] Three
        [00:30] Four
        """)
        let window = doc.window(at: 22)
        // The current line is the last one that has started; neighbours are exact.
        XCTAssertEqual(window.current?.text, "Three")
        XCTAssertEqual(window.previous?.text, "Two")
        XCTAssertEqual(window.next?.text, "Four")
        // Never more than three lines are ever exposed at once.
        XCTAssertEqual([window.previous, window.current, window.next].compactMap { $0 }.count, 3)
    }

    func testFirstAndLastFragmentHaveOneSidedNeighbours() {
        let doc = document("[00:00] First\n[00:10] Second\n[00:20] Last")
        let first = doc.window(at: 0)
        XCTAssertNil(first.previous)
        XCTAssertEqual(first.current?.text, "First")
        XCTAssertEqual(first.next?.text, "Second")

        let last = doc.window(at: 25)
        XCTAssertEqual(last.previous?.text, "Second")
        XCTAssertEqual(last.current?.text, "Last")
        XCTAssertNil(last.next)
    }

    func testBeforeTheFirstLineShowsItAsNextWithoutCurrent() {
        let doc = document("[00:05] Opening\n[00:15] Second")
        let window = doc.window(at: 0)
        XCTAssertNil(window.previous)
        XCTAssertNil(window.current)
        XCTAssertEqual(window.next?.text, "Opening")
    }

    func testActiveLineAdvancesWhenPositionCrossesTheTimestamp() {
        let doc = document("[00:00] A\n[00:10] B\n[00:20] C")
        XCTAssertEqual(doc.window(at: 4).current?.text, "A")
        XCTAssertEqual(doc.window(at: 11).current?.text, "B")
        XCTAssertEqual(doc.window(at: 21).current?.text, "C")
    }

    func testEmptyDocumentHasAnEmptyWindow() {
        let doc = KaraokeDocument(recordID: nil, mode: .unavailable, lines: [], plain: "", matchedDuration: nil)
        let window = doc.window(at: 12)
        XCTAssertNil(window.previous)
        XCTAssertNil(window.current)
        XCTAssertNil(window.next)
    }

    func testVerticalScrollCentreRowKeepsLineIdentity() {
        let doc = document("[00:00] A\n[00:10] B\n[00:20] C\n[00:30] D")
        // Before the first timestamp the centre is one row above the strip, so
        // the first line is shown one row below and the singer can prepare.
        XCTAssertEqual(SyncedLyricsView.activeIndex(in: doc, at: 0), 0)
        XCTAssertEqual(SyncedLyricsView.activeIndex(in: doc, at: -3), -1)
        // Each crossing moves the strip by exactly one row; the line identity is
        // the row's own index, so the previous line keeps its id as it scrolls up.
        XCTAssertEqual(SyncedLyricsView.activeIndex(in: doc, at: 4), 0)
        XCTAssertEqual(SyncedLyricsView.activeIndex(in: doc, at: 11), 1)
        XCTAssertEqual(SyncedLyricsView.activeIndex(in: doc, at: 21), 2)
        XCTAssertEqual(SyncedLyricsView.activeIndex(in: doc, at: 31), 3)
        // Seeking backwards moves the strip back without recreating the rows.
        XCTAssertEqual(SyncedLyricsView.activeIndex(in: doc, at: 12), 1)
    }

    func testVerticalScrollActiveIndexIsStableDuringASeek() {
        let doc = document("[00:00] A\n[00:10] B\n[00:20] C")
        // Sampling inside one line never changes the centre row, so the animation
        // is not restarted by the periodic clock tick.
        let samples = stride(from: 10.0, to: 12.0, by: 0.1).map {
            SyncedLyricsView.activeIndex(in: doc, at: $0)
        }
        XCTAssertEqual(Set(samples), [1])
        // A word-position change on the current line does not move the strip.
        XCTAssertEqual(SyncedLyricsView.activeIndex(in: doc, at: 19.9), 1)
        XCTAssertEqual(SyncedLyricsView.activeIndex(in: doc, at: 20.0), 2)
    }

    func testPlainTextHasNoTimedWindow() {
        let doc = KaraokeDocument(recordID: 3, mode: .plain, lines: [], plain: "Line one\nLine two", matchedDuration: 30)
        XCTAssertEqual(doc.mode, .plain)
        XCTAssertEqual(doc.plainLines.count, 2)
        let window = doc.window(at: 5)
        XCTAssertNil(window.current)
        XCTAssertNil(window.next)
    }

    func testWindowPreservesWordTimingForTheCurrentLine() throws {
        let yaml = """
        lines:
        - text: "Together now"
          start_ms: 1000
          end_ms: 3000
          words:
          - text: 'Together '
            start_ms: 1000
          - text: now
            start_ms: 2000
        """
        let fields: [String: Any] = ["id": 7, "trackName": "Test", "artistName": "Test",
                                     "albumName": "Album", "duration": 40, "instrumental": false,
                                     "hasWordSync": true, "syncedLyrics": NSNull(),
                                     "plainLyrics": NSNull(), "lyricsfile": yaml]
        let record = try JSONDecoder().decode(LyricsRecord.self, from: JSONSerialization.data(withJSONObject: fields))
        let doc = LyricsParser.document(from: record)
        XCTAssertEqual(doc.mode, .words)
        let window = doc.window(at: 1.5)
        let current = try XCTUnwrap(window.current)
        // The word timings survive windowing; timestamps are never invented.
        XCTAssertEqual(current.words.map(\.text), ["Together ", "now"])
        XCTAssertEqual(current.words.map(\.start), [1, 2])
    }
}

final class LyricsTranslationTests: XCTestCase {
    private func document(_ lines: String) -> KaraokeDocument {
        KaraokeDocument(recordID: 1, mode: .lines, lines: LyricsParser.parseLRC(lines),
                        plain: "", matchedDuration: 20)
    }

    func testRussianAndInstrumentalLinesDoNotNeedTranslation() {
        XCTAssertNil(LyricsTranslationPlan(document: document("""
        [00:01.00] Сегодня мы отправимся на прогулку по нашему прекрасному городу.
        [00:03.00] Вчера на этой улице тоже было очень много людей и машин.
        """)))
        XCTAssertNil(LyricsTranslationPlan(document: document("[00:02.00] ")))
    }

    func testPlainLyricsKeepsEmptyRowsAndHasNoTiming() throws {
        let lyrics = KaraokeDocument(recordID: 2, mode: .plain, lines: [], plain: """
        Tomorrow we will walk together beside the old river.

        The morning is quiet and the sunlight falls through the trees.
        """, matchedDuration: 20)
        let plan = try XCTUnwrap(LyricsTranslationPlan(document: lyrics))
        XCTAssertEqual(plan.lines.map(\.id), [0, 2])
        XCTAssertEqual(lyrics.plainLines.count, 3)
        XCTAssertTrue(lyrics.lines.isEmpty)
    }

    @MainActor
    func testBatchMapsUnorderedResponsesAndReusesCacheAcrossTrackLoads() async throws {
        let lyrics = document("""
        [00:01.00] Tomorrow we will walk together beside the old river.
        [00:02.00]
        [00:03.00] The morning is quiet and the sunlight falls through the trees.
        """)
        let song = SongKey(title: "Test", artist: "Test", durationSeconds: 20)
        let store = KaraokeStore(debounceNanoseconds: 0) { _, _ in lyrics }
        await store.load(song)
        let plan = try XCTUnwrap(store.translationPlan)
        XCTAssertEqual(plan.language, "en")
        XCTAssertEqual(plan.lines.map(\.id), [0, 2])
        var batches = 0
        await store.translate(plan) {
            batches += 1
            return plan.match([("2", "Вторая строка"), ("99", "Ошибка"), ("0", "Первая строка")])
        }
        await store.load(nil)
        XCTAssertTrue(store.translatedLines.isEmpty)
        await store.load(song)
        await store.translate(plan) {
            batches += 1
            return [:]
        }
        XCTAssertEqual(batches, 1)
        XCTAssertEqual(store.translatedLines, [0: "Первая строка", 2: "Вторая строка"])
        XCTAssertEqual(store.document?.lines.map(\.start), [1, 2, 3])
    }
}
