import Combine
import Foundation
import WebKit
import XCTest
@testable import PlusOne

final class PlaybackClockTests: XCTestCase {
    private func sample(_ track: String, position: Double, serial: Int = 1,
                        positionTrack: String? = nil, stamp: Double = 1000) -> MusicSnapshot {
        MusicSnapshot(track: track, artist: "Test", album: nil, state: nil, actions: ["seekto"],
                      lastReportedPosition: .init(duration: 120, position: position,
                                                  playbackRate: 1, reportedAt: stamp, serial: serial),
                      positionTrack: positionTrack ?? track, positionArtist: "Test",
                      visualProgressPercent: nil, albumPlayCandidates: nil, lastSeekOutcome: nil)
    }

    func testBridgeProgressCommitsQueueOnceButSilenceCannotConfirmVoice() throws {
        let raw = #"{"track":"A","artist":"Test","actions":[],"positionTrack":"A","positionArtist":"Test","lastReportedPosition":{"duration":120,"position":2,"playbackRate":1,"reportedAt":1000,"serial":1},"mediaIdentity":7,"mediaSeconds":2,"mediaPaused":false,"mediaReadyState":4,"mediaMuted":true,"mediaVolume":0.8}"#
        let first = try JSONDecoder().decode(MusicSnapshot.self, from: Data(raw.utf8))
        var next = first
        next.mediaSeconds = 3
        XCTAssertEqual(PlaybackObservation.reconcile(next, previous: first, native: .playing), .playing)
        let track = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/9/track/15"))
        var queue = MusicQueue(links: track.shareLink)
        var nav = QueueNavigation()
        nav.request(track, previous: false)
        var start = PlayerAttempt(id: 3, track: track, kind: .manual, deadline: 17)
        XCTAssertFalse(start.resolve(.moving, id: 1, now: 1))
        XCTAssertEqual(queue.nextUp, track)
        XCTAssertTrue(start.resolve(.moving, id: 3, now: 2))
        nav.confirm(start.track, queue: &queue)
        XCTAssertNil(queue.nextUp)
        XCTAssertEqual(nav.current, track)
        XCTAssertEqual(start.voiceOutcome(next, systemVolume: 1, playing: true), .failed)
        next.mediaMuted = false
        next.mediaVolume = 0
        XCTAssertEqual(start.voiceOutcome(next, systemVolume: 1, playing: true), .failed)
        next.mediaVolume = 0.8
        XCTAssertEqual(start.voiceOutcome(next, systemVolume: 0, playing: true), .failed)
        XCTAssertEqual(start.voiceOutcome(next, systemVolume: 1, playing: true), .confirmed)
        XCTAssertEqual(PlaybackObservation.reconcile(next, previous: next, native: .playing), .buffering)
        next.mediaSeeking = true
        XCTAssertEqual(PlaybackObservation.reconcile(next, previous: first, native: .playing), .seeking)
        next.mediaSeeking = false
        next.mediaIdentity = 8
        XCTAssertEqual(PlaybackObservation.reconcile(next, previous: first, native: .playing), .uncertain)
        XCTAssertFalse(start.resolve(.moving, id: 3, now: 3))
        XCTAssertTrue(start.consumeEnd(id: 3))
        XCTAssertFalse(start.consumeEnd(id: 3))
    }

    func testLateProgressAndCancellationAreTerminal() throws {
        let track = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/9/track/15"))
        for cause in [PlayerAttempt.Result.cancelled, .denied, .handlerError, .timeout] {
            var start = PlayerAttempt(id: 2, track: track, kind: .automatic, deadline: 17)
            XCTAssertTrue(start.resolve(cause == .timeout ? .moving : cause, id: 2, now: cause == .timeout ? 17 : 1))
            XCTAssertEqual(start.result, cause)
            XCTAssertFalse(start.resolve(.moving, id: 2, now: 18))
            XCTAssertFalse(start.consumeEnd(id: 2))
            XCTAssertEqual(start.voiceOutcome(nil, systemVolume: 1, playing: false), .failed)
        }
    }

    func testPauseResumeAndStalePollPreservePosition() throws {
        var clock = PlaybackClock()
        let first = sample("A", position: 10)
        clock.update(first, playing: true, at: 10, wallMS: 1000)
        XCTAssertEqual(try XCTUnwrap(clock.current(at: 11)), 11, accuracy: 0.001)
        clock.update(first, playing: true, at: 11, wallMS: 2000)
        clock.freeze(at: 12)
        XCTAssertEqual(try XCTUnwrap(clock.current(at: 50)), 12, accuracy: 0.001)
        clock.update(first, playing: true, at: 50, wallMS: 3000)
        XCTAssertEqual(try XCTUnwrap(clock.current(at: 51)), 13, accuracy: 0.001)
    }

    func testBUG009ClockInterpolatesContinuouslyPastThreeSeconds() throws {
        // BUG-009: a slow snapshot read must not stall the karaoke clock. A
        // confirmed anchor plus a later read more than three seconds apart used
        // to be clamped to 3 s, so the lyrics froze and then jumped. The clock
        // now advances smoothly across the whole gap while the audio is playing.
        var clock = PlaybackClock()
        clock.update(sample("A", position: 10, stamp: 1000), playing: true, at: 10, wallMS: 1000)
        XCTAssertEqual(try XCTUnwrap(clock.current(at: 10.5)), 10.5, accuracy: 0.001)
        // A gap of five seconds between confirmed reads advances five seconds,
        // not three; nothing is frozen and nothing jumps.
        XCTAssertEqual(try XCTUnwrap(clock.current(at: 15)), 15, accuracy: 0.001)
        clock.update(sample("A", position: 15, stamp: 2000), playing: true, at: 15, wallMS: 2000)
        XCTAssertEqual(try XCTUnwrap(clock.current(at: 15.2)), 15.2, accuracy: 0.001)
        // A stopped observation must not keep the independent clock running.
        clock.freeze(at: 16)
        XCTAssertEqual(try XCTUnwrap(clock.current(at: 40)), 16, accuracy: 0.001)
    }

    func testBUG009InterpolationNeverPassesTheTrackDuration() throws {
        var clock = PlaybackClock()
        clock.update(sample("A", position: 118), playing: true, at: 1, wallMS: 1000)
        XCTAssertEqual(try XCTUnwrap(clock.current(at: 100)), 120, accuracy: 0.001)
    }

    func testTrackChangeAndConfirmedSeekForwardAndBack() throws {
        var clock = PlaybackClock()
        clock.update(sample("A", position: 80), playing: true, at: 1, wallMS: 1000)
        clock.update(sample("B", position: 80, positionTrack: "A"), playing: true, at: 2, wallMS: 1000)
        XCTAssertNil(clock.current(at: 2))
        clock.update(sample("B", position: 0, serial: 2), playing: false, at: 3, wallMS: 1000)
        XCTAssertEqual(clock.current(at: 3), 0)
        clock.update(sample("B", position: 60, serial: 3), playing: false, at: 4, wallMS: 1000)
        XCTAssertEqual(clock.current(at: 4), 60)
        clock.update(sample("B", position: 10, serial: 4), playing: false, at: 5, wallMS: 1000)
        XCTAssertEqual(clock.current(at: 5), 10)
    }

    func testFreshActualPauseOverridesStaleWebKitAndReanchorsClock() throws {
        var earlier = sample("A", position: 8.45)
        earlier.mediaIdentity = 7
        earlier.mediaSeconds = 8.45
        earlier.mediaPaused = false
        var paused = sample("A", position: 17, serial: 2)
        paused.mediaIdentity = 7
        paused.mediaSeconds = 8.86
        paused.mediaPaused = true
        paused.mediaReadyState = 4
        let state = PlaybackObservation.reconcile(paused, previous: earlier, native: .playing)
        XCTAssertEqual(state, .paused)
        XCTAssertEqual(PlaybackObservation.reconcile(paused, previous: earlier, native: .playing, age: 3), .uncertain)
        var clock = PlaybackClock()
        clock.update(earlier, playing: true, at: 10, wallMS: 1000)
        clock.update(paused, playing: state == .playing, at: 20, wallMS: 2000)
        XCTAssertEqual(try XCTUnwrap(clock.current(at: 40)), 8.86, accuracy: 0.001)
        var buffering = paused
        buffering.mediaPaused = false
        XCTAssertEqual(PlaybackObservation.reconcile(buffering, previous: paused, native: .playing), .buffering)
        buffering.mediaSeconds = 9.1
        XCTAssertEqual(PlaybackObservation.reconcile(buffering, previous: paused, native: .playing), .playing)
        buffering.mediaIdentity = 8
        XCTAssertEqual(PlaybackObservation.reconcile(buffering, previous: paused, native: .playing), .uncertain)
    }

    func testCompletionIsConsumedOnceAndRejectsStaleAndSeekingSignals() {
        var status = sample("A", position: 110)
        var gate = MusicEndGate()
        let song = status.songKey
        status.naturalEnd = MusicEndSignal(serial: 1, title: "A", artist: "Test", reportedAt: 1000, duration: 120, position: 120)
        XCTAssertEqual(gate.decision(status, playedSong: song, seeking: true, nowMS: 1000), .seeking)
        XCTAssertEqual(gate.decision(status, playedSong: song, seeking: false, nowMS: 1000), .duplicate)
        status.naturalEnd = MusicEndSignal(serial: 2, title: "A", artist: "Test", reportedAt: 1000, duration: 120, position: 120)
        XCTAssertEqual(gate.decision(status, playedSong: song, seeking: false, nowMS: 5000), .stale)
        status.naturalEnd = MusicEndSignal(serial: 3, title: "A", artist: "Test", reportedAt: 6000, duration: 120, position: 120)
        XCTAssertEqual(gate.decision(status, playedSong: song, seeking: false, nowMS: 6500), .accepted)
        XCTAssertEqual(gate.decision(status, playedSong: song, seeking: false, nowMS: 6500), .duplicate)
        status.naturalEnd = MusicEndSignal(serial: 4, title: "A", artist: "Test", reportedAt: 6000, duration: 30, position: 30)
        XCTAssertEqual(gate.decision(status, playedSong: song, seeking: false, nowMS: 6500), .invalidPosition)
        status.naturalEnd = MusicEndSignal(serial: 5, title: "B", artist: "Test", reportedAt: 6000, duration: 120, position: 120)
        XCTAssertEqual(gate.decision(status, playedSong: song, seeking: false, nowMS: 6500), .wrongTrack)
    }
}

final class MusicQueueTests: XCTestCase {
    func testOfficialLinkFormatsProduceTheSameTrackAndStripQuery() throws {
        let share = try XCTUnwrap(YandexTrackReference(" https://music.yandex.ru/album/9/track/15?utm_source=share "))
        XCTAssertEqual(share, YandexTrackReference("https://music.yandex.ru/iframe/#track/15/9"))
        XCTAssertEqual(share, YandexTrackReference("https://music.yandex.ru/iframe/track/15/9"))
        XCTAssertEqual(share, YandexTrackReference("https://music.yandex.ru/iframe/album/9/track/15"))
        XCTAssertEqual(share.shareLink, "https://music.yandex.ru/album/9/track/15")
        XCTAssertEqual(share.widgetLink, "https://music.yandex.ru/iframe/album/9/track/15")
    }

    func testUnsupportedLinksCannotBecomePlaybackURLs() {
        for link in [
            "http://music.yandex.ru/album/9/track/15",
            "https://music.yandex.ru.invalid/album/9/track/15",
            "https://user@music.yandex.ru/album/9/track/15",
            "https://music.yandex.ru/album/9",
            "https://music.yandex.ru/album/0/track/15",
            "https://music.yandex.ru/album/9/track/١",
            "https://music.yandex.ru/album/9/track/18446744073709551616"
        ] {
            XCTAssertNil(YandexTrackReference(link), link)
        }
    }

    func testQueuePreservesOrderAcrossAlbumsAndRoundTrip() throws {
        let first = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/9/track/15"))
        let second = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/10/track/15"))
        var queue = MusicQueue(links: "")
        queue.add(first)
        queue.add(second)
        queue.add(first)
        XCTAssertEqual(queue.tracks, [first, second])
        var restored = MusicQueue(links: queue.links + "\ninvalid")
        XCTAssertEqual(restored.tracks, [first, second])
        restored.remove(first)
        XCTAssertEqual(restored.tracks, [second])
    }

    func testSearchPreservesTheOriginalQueryAsOneParameter() throws {
        XCTAssertNil(YandexTrackReference.searchURL("  "))
        let term = "Daft Punk + Песня & #1"
        let url = try XCTUnwrap(YandexTrackReference.searchURL(term))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "music.yandex.ru")
        XCTAssertEqual(components.path, "/search")
        XCTAssertEqual(components.queryItems, [
            URLQueryItem(name: "text", value: term),
            URLQueryItem(name: "type", value: "tracks"),
        ])
        XCTAssertTrue(url.absoluteString.contains("%2B"))
    }

    func testQueueOnlyConsumesConfirmedTracksAndCanReturnToThePreviousTrack() throws {
        let first = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/9/track/15"))
        let second = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/10/track/16"))
        var queue = MusicQueue(links: "\(second.shareLink)\n\(first.shareLink)")
        queue.move(from: IndexSet(integer: 1), to: 0)
        XCTAssertEqual(queue.tracks, [first, second])
        var session = QueueNavigation()
        session.request(first, previous: false)
        session.confirm(second, queue: &queue)
        XCTAssertEqual(queue.tracks, [first, second])
        session.confirm(first, queue: &queue)
        XCTAssertEqual(queue.tracks, [second])
        session.request(second, previous: false)
        session.confirm(second, queue: &queue)
        XCTAssertEqual(session.history, [first])
        session.request(first, previous: true)
        session.confirm(first, queue: &queue)
        XCTAssertEqual(session.current, first)
        XCTAssertEqual(queue.tracks, [second])
        XCTAssertTrue(session.history.isEmpty)
    }

    func testEmptyQueueHasNoNextAndPreviousOnlyFromHistory() throws {
        let first = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/9/track/15"))
        let second = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/10/track/16"))

        // An empty queue must not pretend Next succeeded.
        let empty = MusicQueue(links: "")
        XCTAssertNil(empty.nextUp)

        var queue = MusicQueue(links: "\(first.shareLink)\n\(second.shareLink)")
        XCTAssertEqual(queue.nextUp, first)
        queue.remove(first)
        XCTAssertEqual(queue.nextUp, second)
        queue.remove(second)
        XCTAssertNil(queue.nextUp)

        // Previous is driven by history and never invents a track.
        var session = QueueNavigation()
        XCTAssertNil(session.previousTrack)
        session.request(second, previous: false)
        session.confirm(second, queue: &queue)
        XCTAssertNil(session.previousTrack)
        session.request(first, previous: false)
        session.confirm(first, queue: &queue)
        XCTAssertEqual(session.previousTrack, second)
    }

    func testKnownCatalogOnlyAutomaticallySelectsAnUnambiguousMatch() throws {
        let first = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/9/track/15"))
        let second = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/10/track/16"))
        var catalog = KnownMusicCatalog()
        let song = SongKey(title: "Test Song", artist: "Test Artist", durationSeconds: 120)
        catalog.remember(first, song: song)
        XCTAssertEqual(catalog.exactMatch(title: " TEST  song ", artist: "test artist"), first)
        XCTAssertNil(catalog.exactMatch(title: "Test Song", artist: "Other Artist"))
        catalog.remember(second, song: song)
        XCTAssertNil(catalog.exactMatch(title: "Test Song", artist: "Test Artist"))
    }

    func testCatalogTrackBuildsAPlayableWidgetReference() throws {
        let track = CatalogTrack(albumID: 209459, trackID: 2121907,
                                 title: "Lose Yourself", artist: "Eminem")
        XCTAssertEqual(track.id, "209459:2121907")
        let reference = try XCTUnwrap(track.reference)
        XCTAssertEqual(reference, YandexTrackReference("https://music.yandex.ru/album/209459/track/2121907"))
        XCTAssertEqual(reference.widgetLink,
                       "https://music.yandex.ru/iframe/album/209459/track/2121907")
    }

    func testCatalogSearchDecodeKeepsOnlyCompleteEntries() throws {
        let json = """
        {"width":820,"height":620,"readyState":"complete","parserAvailable":true,"parserError":false,
         "linkCount":4,"empty":false,"needsLogin":false,"tracks":[
          {"albumID":"4846","trackID":"18860","title":"Lose Yourself","artist":"Eminem"},
          {"albumID":"0","trackID":"1","title":"Bad","artist":"X"},
          {"albumID":"1","trackID":"2","title":"","artist":"Y"},
          {"albumID":"6017186","trackID":"44856623","title":"Cool Out","artist":"Imagine Dragons"}]}
        """
        let sample = try JSONDecoder().decode(CatalogPageSample.self, from: Data(json.utf8))
        guard case let .results(tracks) = sample.outcome else { return XCTFail("Expected results") }
        XCTAssertEqual(tracks.map(\.id), ["4846:18860", "6017186:44856623"])
        XCTAssertEqual(tracks.first?.title, "Lose Yourself")
        XCTAssertEqual(tracks.first?.artist, "Eminem")
    }

    @MainActor
    func testCatalogErrorsDoNotBecomeEmptyResults() async {
        let javascript = CatalogSearch(timeout: 60, probeScript: "throw new Error('fixture')")
        loadCatalogFixture(javascript, html: "<h1>Test fixture</h1>")
        await waitForCatalog(javascript)
        XCTAssertEqual(javascript.state, .failed(.javascript))
        XCTAssertNotNil(javascript.report.code)

        let parser = CatalogSearch(timeout: 60, probeScript: "'invalid JSON'")
        loadCatalogFixture(parser, html: "<h1>Test fixture</h1>")
        await waitForCatalog(parser)
        XCTAssertEqual(parser.state, .failed(.parser))
    }

    @MainActor
    func testCatalogExplicitEmptyAndUnknownPageHaveDifferentOutcomes() async {
        let empty = CatalogSearch(timeout: 5)
        loadCatalogFixture(empty, html: "<h1>Ничего не найдено</h1>")
        await waitForCatalog(empty)
        XCTAssertEqual(empty.state, .empty)

        let pending = CatalogSearch(timeout: 1.5)
        loadCatalogFixture(pending, html: "<h1>Loading</h1>")
        await waitForCatalog(pending)
        XCTAssertEqual(pending.state, .failed(.timeout))
    }

    @MainActor
    func testCatalogIgnoresStaleNavigationAndCancelledExtraction() async {
        let search = CatalogSearch(timeout: 5)
        let first = loadCatalogFixture(search, html: "<h1>Loading</h1>")
        for _ in 0..<80 where search.report.stage != "waitingForResults" && search.state == .loading {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(search.report.stage, "waitingForResults")
        let oldID = search.report.id
        let second = loadCatalogFixture(search, html: """
        <div class="Meta_root__fixture">
          <a href="/album/6017186/track/44856623"><span class="Meta_title__fixture">Cool Out</span></a>
          <span class="Meta_artistCaption__fixture">Imagine Dragons</span>
        </div>
        """)
        XCTAssertNotEqual(search.report.id, oldID)
        search.webView(search.web, didFail: first, withError: URLError(.notConnectedToInternet))
        search.webView(search.web, didFinish: first)
        XCTAssertEqual(search.state, .loading)
        await waitForCatalog(search)
        guard case let .results(tracks) = search.state else { return XCTFail("Expected latest results") }
        XCTAssertEqual(tracks.first?.id, "6017186:44856623")
        try? await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(search.state, .results(tracks))

        let cancelled = loadCatalogFixture(search, html: "<h1>Loading</h1>")
        search.reset()
        search.webView(search.web, didFinish: cancelled)
        search.webView(search.web, didFail: second, withError: URLError(.cancelled))
        XCTAssertEqual(search.state, .idle)
        XCTAssertEqual(search.report.stage, "cancelled")
        XCTAssertEqual(search.report.address, "https://music.yandex.ru/search")
        XCTAssertFalse(search.report.text.contains("fixture-secret-query"))
    }

    @MainActor
    func testExplicitPausePreventsColdStartRetries() async throws {
        let player = OneMusicLoginTest()
        player.web.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let track = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/4846/track/18860"))
        // Do not measure a cold simulator WebContent process as player latency.
        _ = try await player.web.evaluateJavaScript("1")
        let loaded = expectation(description: "Widget ready")
        let token = player.$ready.filter { $0 }.prefix(1).sink { _ in loaded.fulfill() }
        player.openTrack(track, start: true) { web, url in
            web.loadHTMLString("""
            <!doctype html><button class="_iframe-play-track_fixture" type="button"
              onclick="window.playClicks = (window.playClicks || 0) + 1">Play</button>
            """, baseURL: url)
        }
        await fulfillment(of: [loaded], timeout: 17)
        token.cancel()
        XCTAssertTrue(player.ready)
        var clicks = 0
        for _ in 0..<30 where clicks == 0 {
            clicks = (try await player.web.evaluateJavaScript("window.playClicks || 0") as? Int) ?? 0
            if clicks == 0 { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssertGreaterThan(clicks, 0)
        player.togglePlayback(playing: false)
        try await Task.sleep(for: .milliseconds(1_300))
        let clicksAfterPause = try await player.web.evaluateJavaScript("window.playClicks || 0") as? Int
        XCTAssertEqual(clicksAfterPause, clicks)
        XCTAssertEqual(player.attempt?.result, .cancelled)
    }

    @MainActor
    @discardableResult
    private func loadCatalogFixture(
        _ search: CatalogSearch,
        origin: SearchOrigin = .manual,
        html: String
    ) -> WKNavigation? {
        var navigation: WKNavigation?
        search.run("fixture-secret-query", origin: origin) { web, url in
            navigation = web.loadHTMLString("<!doctype html><html lang='ru'><body>\(html)</body></html>", baseURL: url)
            return navigation
        }
        return navigation
    }

    @MainActor
    private func waitForCatalog(_ search: CatalogSearch) async {
        let done = expectation(description: "Catalog reached a terminal state")
        let token = search.$state.filter { $0 != .loading }.prefix(1).sink { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 65)
        token.cancel()
    }

    // MARK: - Smart Music Flow

    @MainActor
    func testAutomaticSearchWaitsForHydration() async throws {
        let search = CatalogSearch(timeout: 60)
        let done = expectation(description: "Hydration callback")
        search.web.frame = CGRect(x: 0, y: 0, width: 900, height: 500)
        var tracks: [CatalogTrack] = []
        var failed = false
        search.run("fixture", origin: .automatic, onResults: { tracks = $0; done.fulfill() }, onFailure: { failed = true; done.fulfill() }) { web, url in
            web.loadHTMLString("""
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
            <body><script>
            setTimeout(() => { document.body.innerHTML =
              '<div class="Meta_root__fixture"><a href="/album/8/track/9"><span class="Meta_title__fixture">Fixture</span></a><span class="Meta_artistCaption__fixture">Artist</span></div>';
            }, 800);
            </script></body>
            """, baseURL: url)
        }
        await fulfillment(of: [done], timeout: 65)
        XCTAssertFalse(failed)
        let reserve = MusicRecommender.recommend(from: tracks, excluding: [], recentArtists: [],
                                                 favoriteArtists: [], limit: SmartFlow.reserveTarget)
        XCTAssertEqual(reserve.map(\.id), ["8:9"])
        XCTAssertEqual(search.state, .idle)
        XCTAssertEqual(search.automaticReport.stage, "results")
    }

    @MainActor
    func testAutomaticSearchReportsEmptyAndJavaScriptFailuresSeparately() async throws {
        let empty = CatalogSearch()
        empty.web.frame = CGRect(x: 0, y: 0, width: 900, height: 500)
        empty.run("fixture", origin: .automatic) { web, url in
            web.loadHTMLString("<h1>Ничего не нашли</h1>", baseURL: url)
        }
        // The web content process can be slow to launch on a cold CI runner, so
        // allow a generous window before declaring the search still in progress.
        for _ in 0..<400 where empty.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(empty.automaticReport.stage, "empty")
        XCTAssertNil(empty.automaticReport.failure)
        XCTAssertEqual(empty.state, .idle)

        let broken = CatalogSearch(probeScript: "throw new Error('fixture')")
        broken.web.frame = CGRect(x: 0, y: 0, width: 900, height: 500)
        broken.run("fixture", origin: .automatic) { web, url in
            web.loadHTMLString("<h1>Loading</h1>", baseURL: url)
        }
        for _ in 0..<400 where broken.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(broken.automaticReport.failure, .javascript)
        XCTAssertNotNil(broken.automaticReport.code)
        XCTAssertEqual(broken.state, .idle)
    }

    @MainActor
    func testAutomaticSearchNeverBecomesVisibleResultsOrClobbersManualReport() async {
        let search = CatalogSearch(timeout: 5)
        loadCatalogFixture(search, origin: .automatic, html: """
        <div class="Meta_root__fixture">
          <a href="/album/6017186/track/44856623"><span class="Meta_title__fixture">Auto Pick</span></a>
          <span class="Meta_artistCaption__fixture">Auto Artist</span>
        </div>
        """)
        try? await Task.sleep(for: .milliseconds(120))
        // The background search never changes the person's visible state and
        // never writes into the visible report.
        XCTAssertEqual(search.state, .idle)
        XCTAssertEqual(search.report.origin, .manual)
        XCTAssertNil(search.report.id)
        XCTAssertNotEqual(search.report.stage, "results")
    }

    @MainActor
    func testAutomaticSearchIsIgnoredWhileAManualSearchIsRunning() async {
        let search = CatalogSearch(timeout: 5)
        loadCatalogFixture(search, origin: .manual, html: "<h1>Loading</h1>")
        XCTAssertTrue(search.busy)
        let reportBefore = search.report.text
        // A background attempt must not take over while the person is searching.
        search.run("auto-secret", origin: .automatic) { _, _ in nil }
        XCTAssertEqual(search.state, .loading)
        XCTAssertEqual(search.report.text, reportBefore)
        XCTAssertFalse(search.report.text.contains("auto-secret"))
    }

    @MainActor
    func testManualSearchCancelsAutomaticStartAndClearsStaleReport() async {
        let search = CatalogSearch(timeout: 5)
        loadCatalogFixture(search, origin: .automatic, html: "<p>auto</p>")
        try? await Task.sleep(for: .milliseconds(80))
        // A fresh manual search always produces a fresh visible report instead of
        // resurfacing any stale one.
        loadCatalogFixture(search, origin: .manual, html: "<h1>Loading</h1>")
        XCTAssertEqual(search.report.origin, .manual)
        XCTAssertEqual(search.report.stage, "loading")
        XCTAssertNotNil(search.report.id)
        XCTAssertTrue(search.busy)
        XCTAssertEqual(search.automaticReport.stage, "cancelled")
        let activeID = search.report.id
        try? await Task.sleep(for: .milliseconds(750))
        XCTAssertEqual(search.report.id, activeID)
        XCTAssertEqual(search.state, .loading)
    }
}

final class SmartMusicFlowTests: XCTestCase {
    func testExplicitWaveRejectsStaleStartsAndPreservesManualQueue() throws {
        let a = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/1/track/11"))
        let b = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/2/track/22"))
        let c = try XCTUnwrap(YandexTrackReference("https://music.yandex.ru/album/3/track/33"))
        var nav = QueueNavigation()
        var queue = MusicQueue(links: b.shareLink)
        nav.request(a, previous: false, explicit: true)
        nav.cancelPending()
        XCTAssertFalse(nav.shouldSeed(a))
        nav.request(a, previous: false, explicit: true)
        nav.request(b, previous: false, explicit: true)
        nav.request(c, previous: false, explicit: true)
        XCTAssertFalse(nav.shouldSeed(a))
        XCTAssertFalse(nav.shouldSeed(b))
        XCTAssertTrue(nav.shouldSeed(c))
        nav.confirm(c, queue: &queue)
        XCTAssertEqual(queue.nextUp, b)
        XCTAssertFalse(nav.shouldSeed(c))
        nav.request(b, previous: false)
        XCTAssertFalse(nav.shouldSeed(b))
        var refill = ThemeRefill()
        refill.useOnlyArtist("Imagine Dragons")
        refill.seedTrack("2Pac", credits: ["2Pac", "Talent"])
        XCTAssertEqual(refill.next()?.text, "2Pac")
        XCTAssertEqual(refill.next()?.text, "Talent")
        refill.seedTrack("Rihanna", credits: ["Rihanna"])
        XCTAssertEqual(refill.next()?.text, "Rihanna")
        XCTAssertNil(refill.next())
    }

    func testSerializedTalkIsExcludedWithoutRejectingPartTitles() {
        let series = "Аркадий Романов. «Это было в России: музыка 2010-х от кальян-рэпа до постпанка». Часть "
        let rows = [6, 10, 11].enumerated().map { index, part in
            CatalogTrack(albumID: 1, trackID: [147640039, 147640043, 147640044][index],
                         title: series + String(part), artist: "Аркадий Романов, Петр Коврижных")
        }
        let music = CatalogTrack(albumID: 2, trackID: 8, title: "Suite: Part 2", artist: "Fixture Band")
        XCTAssertEqual(CatalogContent.spokenSeries(in: rows + [music]), Set(rows.map(\.trackID)))
        XCTAssertEqual(MusicRecommender.recommend(from: rows + [music], excluding: [], recentArtists: [],
                                                  favoriteArtists: [], limit: 4).map(\.trackID), [8])
        XCTAssertNotNil(rows.first?.reference)
    }
    func testCatalogSpeechTypesAndConservativeFallback() {
        let explicitTypes: [(String, CatalogContent)] = [
            ("audiobook", .audiobook), ("podcast", .podcast), ("lecture", .lecture), ("other", .other),
        ]
        for (type, expected) in explicitTypes {
            let result = CatalogContent.classify(type: type, title: "Запись", artist: "Исполнитель")
            XCTAssertEqual(result.kind, expected)
            XCTAssertEqual(result.source, "catalog")
            XCTAssertFalse(result.kind.isAllowed)
        }
        let matchedTitles: [(String, String, CatalogContent)] = [
            ("Глава 1. Начало", "Аудиокниги", .audiobook),
            ("Выпуск 9", "Подкаст для всех", .podcast),
            ("Лекция 12", "Городской лекторий", .lecture),
            ("Интервью с автором", "Разговорное шоу", .other),
        ]
        for (title, artist, expected) in matchedTitles {
            let result = CatalogContent.classify(type: nil, title: title, artist: artist)
            XCTAssertEqual(result.kind, expected)
            XCTAssertEqual(result.source, "heuristic")
        }
        for title in ["Лекция", "История", "Глава первая", "Глава 1", "Выпуск 9"] {
            XCTAssertTrue(CatalogContent.classify(type: nil, title: title, artist: "Группа").kind.isAllowed)
        }
        XCTAssertEqual(CatalogContent.classify(type: "music", title: "Лекция 12", artist: "Лекторий").kind, .music)
    }

    private func track(_ album: UInt64, _ id: UInt64, _ title: String, _ artist: String) -> CatalogTrack {
        CatalogTrack(albumID: album, trackID: id, title: title, artist: artist)
    }

    func testFlowReserveTargetAndRefillThreshold() {
        XCTAssertEqual(SmartFlow.reserveTarget, 6)
        XCTAssertEqual(SmartFlow.reserveLow, 3)
        XCTAssertTrue(SmartFlow.needsRefill(reserveCount: 3))
        XCTAssertFalse(SmartFlow.needsRefill(reserveCount: 4))
    }

    func testPendingNextUsesLateManualPriorityAndConsumesOneIntent() throws {
        let inReserve = try XCTUnwrap(track(9, 1, "Auto", "Artist").reference)
        let inQueue = try XCTUnwrap(track(9, 2, "Manual", "Artist").reference)
        var flow = SmartFlow()
        flow.requestPlayback(.advance, explicit: true)
        flow.beginAttempt()
        XCTAssertNil(flow.takeLaunch(manual: nil, automatic: nil, opening: false))
        XCTAssertEqual(flow.intent, .advance)
        flow.succeed()
        XCTAssertEqual(flow.takeLaunch(manual: inQueue, automatic: inReserve, opening: false), inQueue)
        XCTAssertNil(flow.takeLaunch(manual: nil, automatic: inReserve, opening: false))
    }

    func testPauseNaturalAdvanceAndLaunchFailuresKeepTheirOwnIntent() throws {
        let next = try XCTUnwrap(track(9, 1, "Auto", "Artist").reference)
        var flow = SmartFlow()
        flow.requestPlayback(.start, explicit: true)
        flow.beginAttempt()
        flow.cancelPlayback()
        flow.succeed()
        XCTAssertNil(flow.takeLaunch(manual: nil, automatic: next, opening: false))
        flow.requestPlayback(.naturalEnd, explicit: false)
        XCTAssertNil(flow.takeLaunch(manual: nil, automatic: next, opening: true))
        XCTAssertEqual(flow.takeLaunch(manual: nil, automatic: next, opening: false), next)
        for _ in 1..<SmartFlow.attemptLimit { XCTAssertTrue(flow.retryAfterLaunchFailure(.naturalEnd)) }
        XCTAssertFalse(flow.retryAfterLaunchFailure(.naturalEnd))
        XCTAssertEqual(flow.state, .exhausted)
        flow.requestPlayback(.start, explicit: true)
        XCTAssertTrue(flow.canAttempt)
        XCTAssertEqual(flow.launchFailures, 0)
    }

    func testFlowRotatesStarterQueriesAndStopsAfterTheAttemptLimit() {
        var flow = SmartFlow()
        XCTAssertEqual(flow.nextQuery(), MusicRecommender.starterQueries.first)
        XCTAssertEqual(flow.nextQuery(), MusicRecommender.starterQueries[1])
        for _ in 0..<SmartFlow.attemptLimit { flow.beginAttempt() }
        XCTAssertFalse(flow.canAttempt)
        flow.exhaust()
        XCTAssertEqual(flow.state, .exhausted)
        XCTAssertFalse(flow.canAttempt)
        flow.reset()
        XCTAssertEqual(flow.state, .idle)
        XCTAssertTrue(flow.canAttempt)
    }

    func testFlowUsesDifferentQueryTypesAndRotatesAfterExhaustion() {
        var flow = SmartFlow()
        _ = flow.nextQuery()
        XCTAssertEqual(flow.queryDetail?.artist, "Баста")
        _ = flow.nextQuery()
        XCTAssertEqual(flow.queryDetail?.artist, "Miyagi")
        _ = flow.nextQuery()
        XCTAssertEqual(flow.queryDetail?.group, "discovery")
        XCTAssertNil(flow.queryDetail?.artist)
        _ = flow.nextQuery(favorites: ["Fixture Artist"])
        XCTAssertEqual(flow.queryDetail?.artist, "Fixture Artist")
        flow.exhaust()
        flow.requestPlayback(.advance, explicit: true)
        XCTAssertTrue(flow.canAttempt)
        XCTAssertEqual(flow.nextQuery(), "Eminem")
        flow.exhaust()
        flow.reopen()
        XCTAssertTrue(flow.canAttempt)
        XCTAssertEqual(flow.nextQuery(), "Кино")
    }

    func testRecommenderExcludesCurrentQueueAndRepeats() {
        let candidates = [
            track(9, 1, "One", "Artist A"),
            track(9, 2, "Two", "Artist B"),
            track(9, 3, "Three", "Artist C"),
        ]
        let excluded: Set<YandexTrackReference> = [track(9, 1, "One", "Artist A").reference!]
        let picks = MusicRecommender.recommend(
            from: candidates, excluding: excluded,
            recentArtists: [], favoriteArtists: [], limit: 5
        )
        XCTAssertEqual(picks.map(\.id), ["9:2", "9:3"])
    }

    func testRecommenderPrefersVerifiedMusicAndKeepsEligibleUnknowns() {
        let unknown = CatalogTrack(albumID: 1, trackID: 11, title: "Лекция", artist: "Band")
        let music = CatalogTrack(albumID: 2, trackID: 22, title: "Song", artist: "Artist", catalogType: "category:music")
        let book = CatalogTrack(albumID: 3, trackID: 33, title: "Title", artist: "Author", catalogType: "category:audiobook")
        let picks = MusicRecommender.recommend(from: [unknown, book, music], excluding: [], recentArtists: [],
                                               favoriteArtists: ["band"], limit: 4)
        XCTAssertEqual(picks.map(\.trackID), [22, 11])
    }

    func testRecommenderBlocksTheOwnersDislikedArtistAutomaticallyButAllowsAManualRequest() {
        let seeds = [
            track(9, 1, "Whatever It Takes", "Imagine Dragons"),
            track(9, 2, "Thunder", "Imagine Dragons"),
            track(9, 3, "Синтетическая песня", "Другой исполнитель"),
        ]
        // BUG-011: the owner's own block-list keeps the disliked band out of
        // automatic recommendations entirely.
        let auto = MusicRecommender.recommend(from: seeds, excluding: [], recentArtists: [],
                                              favoriteArtists: [], limit: 5)
        XCTAssertEqual(auto.map(\.id), ["9:3"])
        // An explicit artist request is a manual choice and still finds it.
        let manual = MusicRecommender.recommend(from: seeds, excluding: [], recentArtists: [],
                                                favoriteArtists: [], limit: 5,
                                                queryArtist: "Imagine Dragons")
        XCTAssertEqual(manual.map(\.id), ["9:1", "9:2"])
    }

    func testNewPartyStartsFromTheFirstKnownGuestTaste() {
        var flow = SmartFlow()
        XCTAssertEqual(flow.nextQuery(favorites: ["Мираж"]), "Мираж")
        XCTAssertEqual(flow.queryDetail?.group, "guest-taste")
        // Without any known taste the party falls back to the neutral starter
        // rotation instead of a fixed placeholder artist.
        var fresh = SmartFlow()
        XCTAssertEqual(fresh.nextQuery(), "Баста")
        XCTAssertEqual(fresh.queryDetail?.group, "starter")
    }

    func testEveryActiveGuestTasteIsUsedNotOnlyTheFirst() {
        // BUG-005: the second guest's taste must not be ignored. The ordered
        // taste list rotates through each guest's own choice.
        var flow = SmartFlow()
        let tastes = ["Мираж", "Гражданская Оборона"]
        XCTAssertEqual(flow.nextQuery(tastes: tastes), "Мираж")
        XCTAssertEqual(flow.queryDetail?.group, "guest-taste")
        XCTAssertEqual(flow.nextQuery(tastes: tastes), "Гражданская Оборона")
        XCTAssertEqual(flow.queryDetail?.group, "guest-taste")
    }

    func testRecommenderDropsInstrumentalsAndCovers() {
        let candidates = [
            track(9, 1, "Song (Instrumental)", "Artist A"),
            track(9, 2, "Караоке версия", "Artist B"),
            track(9, 3, "Cover Version", "Artist C"),
            track(9, 4, "Real Song", "Artist D"),
        ]
        let picks = MusicRecommender.recommend(
            from: candidates, excluding: [], recentArtists: [],
            favoriteArtists: [], limit: 5
        )
        XCTAssertEqual(picks.map(\.id), ["9:4"])
    }

    func testRecommenderAvoidsRecentlyPlayedArtistsButStillFillsTheReserve() {
        let candidates = [
            track(9, 1, "Fresh", "Recent"),
            track(9, 2, "Other", "Someone Else"),
        ]
        let guarded = MusicRecommender.recommend(
            from: candidates, excluding: [], recentArtists: ["Recent"],
            favoriteArtists: [], limit: 1
        )
        // The recent artist is skipped while a workable alternative exists and
        // the reserve is already satisfied.
        XCTAssertEqual(guarded.map(\.id), ["9:2"])

        let onlyRecent = [
            track(9, 3, "Again", "Recent"),
        ]
        let relaxed = MusicRecommender.recommend(
            from: onlyRecent, excluding: [], recentArtists: ["Recent"],
            favoriteArtists: [], limit: 1
        )
        // If the artist guard would empty the reserve, it relaxes once instead of
        // stalling forever.
        XCTAssertEqual(relaxed.map(\.id), ["9:3"])
    }

    func testRecommenderLimitsTheReserveAndRanksFavouritesFirst() {
        let candidates = (1...10).map { track(9, UInt64($0), "Title \($0)", "Artist \($0)") }
        let picks = MusicRecommender.recommend(
            from: candidates, excluding: [], recentArtists: [],
            favoriteArtists: [MusicRecommender.normalize("Artist 7")], limit: 4
        )
        XCTAssertEqual(picks.count, 4)
        XCTAssertEqual(picks.first?.id, "9:7")
    }

    /// P0-3 §3: the re-ranking stage must spread artists so a 10-track automatic
    /// tail carries at least 4 distinct artists, and never plays the same artist
    /// back-to-back while a workable alternative exists.
    func testRecommenderSpreadsArtistsAcrossTheAutomaticTail() {
        // Three tracks per artist, four artists: a 10-pick tail must mix them.
        let artists = ["Artist A", "Artist B", "Artist C", "Artist D"]
        var candidates: [CatalogTrack] = []
        var id: UInt64 = 1
        for artist in artists {
            for song in 1...3 {
                candidates.append(track(9, id, "\(artist) Song \(song)", artist))
                id += 1
            }
        }
        let picks = MusicRecommender.recommend(
            from: candidates, excluding: [], recentArtists: [], favoriteArtists: [], limit: 10
        )
        XCTAssertEqual(picks.count, 10, "a large enough pool must fill the whole tail")
        XCTAssertGreaterThanOrEqual(Set(picks.map(\.artist)).count, 4,
                                    "at least 4 distinct artists in 10 automatic tracks")
        for index in 1..<picks.count {
            XCTAssertNotEqual(picks[index].artist, picks[index - 1].artist,
                              "the same artist must not play back-to-back")
        }
    }

    /// P3 §3: with enough distinct artists a reserve must space each artist so at
    /// least five other tracks separate two tracks by the same artist.
    func testRecommenderSpacesArtistRepeatsByFiveOtherTracks() {
        var candidates: [CatalogTrack] = []
        var id: UInt64 = 1
        for artist in ["Artist A", "Artist B", "Artist C", "Artist D",
                       "Artist E", "Artist F", "Artist G", "Artist H"] {
            for song in 1...2 {
                candidates.append(track(9, id, "\(artist) Song \(song)", artist))
                id += 1
            }
        }
        let picks = MusicRecommender.recommend(
            from: candidates, excluding: [], recentArtists: [], favoriteArtists: [], limit: 10
        )
        XCTAssertEqual(picks.count, 10)
        var firstUse: [String: Int] = [:]
        for (index, pick) in picks.enumerated() {
            if let previous = firstUse[pick.artist] {
                XCTAssertGreaterThanOrEqual(index - previous, MusicRecommender.minArtistGap,
                                            "at least five other tracks must separate \(pick.artist)")
            } else {
                firstUse[pick.artist] = index
            }
        }
    }

    /// P3 §3: a pool too small for the spacing must still fill the queue instead
    /// of stalling or returning nothing.
    func testRecommenderStillFillsATinySingleArtistPool() {
        let candidates = (1...3).map { track(9, UInt64($0), "Title \($0)", "Only Artist") }
        let picks = MusicRecommender.recommend(
            from: candidates, excluding: [], recentArtists: [], favoriteArtists: [], limit: 3
        )
        XCTAssertEqual(picks.count, 3)
    }

    /// P3 §3: an explicit artist request is a manual choice that overrides the
    /// diversity pass, so every track of the named artist stays available.
    func testExplicitArtistRequestOverridesDiversity() {
        let candidates = (1...4).map { track(9, UInt64($0), "Song \($0)", "Same Artist") }
        let picks = MusicRecommender.recommend(
            from: candidates, excluding: [], recentArtists: [], favoriteArtists: [],
            limit: 4, queryArtist: "Same Artist"
        )
        XCTAssertEqual(picks.count, 4)
    }

    /// P3 §3: a track already played this evening is excluded from an automatic
    /// reserve, so the same song does not return unless the person asks for it.
    func testEveningPlayedTrackIsNotRecommendedAgain() {
        let played = track(9, 1, "Played", "Artist A")
        let fresh = track(9, 2, "Fresh", "Artist B")
        let reference = YandexTrackReference("https://music.yandex.ru/album/9/track/1")!
        let picks = MusicRecommender.recommend(
            from: [played, fresh], excluding: [reference],
            recentArtists: [], favoriteArtists: [], limit: 2
        )
        XCTAssertEqual(picks.map(\.id), ["9:2"])
    }

    func testRecommenderCountsGuestTasteInScoring() {
        var candidates = (1...4).map { track(9, UInt64($0), "Title \($0)", "Artist \($0)") }
        candidates.reverse()  // catalog order alone would not surface Artist 3
        let picks = MusicRecommender.recommend(
            from: candidates, excluding: [], recentArtists: [],
            favoriteArtists: [], limit: 1,
            guestArtists: ["Artist 3"]
        )
        XCTAssertEqual(picks.first?.artist, "Artist 3")
    }

    func testNormalizeCollapsesWhitespaceAndCase() {
        XCTAssertEqual(MusicRecommender.normalize("  Daft   PUNK "), "daft punk")
    }

    func testArtistConstraintStaysStrictWithCoCreditsAndDislikes() {
        let lookalike = track(9, 1, "Баста", "Другой артист")
        let collaborator = track(9, 2, "Синтетическая песня", "Гость, Баста")
        let alternateAlbum = track(10, 2, "Синтетическая песня", "Гость, Баста")
        let substring = track(9, 3, "Синтетическая песня", "Бастан")
        let candidates = [lookalike, collaborator, alternateAlbum, substring]
        XCTAssertEqual(MusicRecommender.artistHint(for: "Сансара Баста"), "Баста")
        XCTAssertEqual(MusicRecommender.recommend(from: candidates, excluding: [],
                       recentArtists: [], favoriteArtists: [], limit: 4, queryArtist: "Баста"), [collaborator])
        XCTAssertTrue(MusicRecommender.recommend(from: candidates, excluding: [],
                      recentArtists: [], favoriteArtists: [], limit: 4, queryArtist: "Баста", dislikedIDs: [2]).isEmpty)
    }

    func testExistingFavoritesMigrateAndDislikePersistsAcrossAlbumReferences() throws {
        let suite = "PlusOne.trackPreferences.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"favorites":["9:2"],"meta":{"9:2":{"title":"Fixture","artist":"Sample"}}}"#.utf8),
                     forKey: "plusone.smartflow.v1")
        let record = try XCTUnwrap(track(9, 2, "Fixture", "Sample").reference)
        let alternateAlbum = try XCTUnwrap(track(10, 2, "Fixture", "Sample").reference)
        let song = SongKey(title: "Fixture", artist: "Sample", durationSeconds: 125)
        let preferences = MusicPreferences(defaults: defaults)
        XCTAssertEqual(preferences.preference(track: alternateAlbum, song: song, legacyLiked: false), .liked)
        preferences.setDisliked(track: record, song: song)
        let reopened = MusicPreferences(defaults: defaults)
        XCTAssertEqual(reopened.preference(track: alternateAlbum, song: song, legacyLiked: false), .disliked)
        XCTAssertTrue(reopened.isExcluded(alternateAlbum, title: song.title, artist: song.artist))
        XCTAssertFalse(reopened.isFavorite(record))
        reopened.clearExclusion(track: alternateAlbum, song: song)
        XCTAssertFalse(reopened.isExcluded(record, title: song.title, artist: song.artist))
        reopened.setDisliked(track: record, song: song)
        reopened.setFavorite(alternateAlbum, liked: true)
        XCTAssertEqual(reopened.preference(track: record, song: song, legacyLiked: false), .liked)
    }
}
