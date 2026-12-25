import AVFoundation
import XCTest
@testable import PlusOne

@MainActor
final class VoiceIntentParserTests: XCTestCase {

    func testEverySupportedRussianCommandParses() {
        XCTAssertEqual(VoiceIntentParser.parse("Включи музыку"), .playMusic)
        XCTAssertEqual(VoiceIntentParser.parse("Поставь на паузу"), .pause)
        XCTAssertEqual(VoiceIntentParser.parse("Стоп"), .pause)
        XCTAssertEqual(VoiceIntentParser.parse("Продолжай"), .resume)
        XCTAssertEqual(VoiceIntentParser.parse("Следующая песня"), .next)
        XCTAssertEqual(VoiceIntentParser.parse("Дальше"), .next)
        XCTAssertEqual(VoiceIntentParser.parse("Предыдущая песня"), .previous)
        XCTAssertEqual(VoiceIntentParser.parse("Что сейчас играет?"), .nowPlaying)
        XCTAssertEqual(VoiceIntentParser.parse("Мне нравится эта песня"), .like)
        XCTAssertEqual(VoiceIntentParser.parse("Открой караоке"), .openKaraoke)
        XCTAssertEqual(VoiceIntentParser.parse("Вернись к музыке"), .backToMusic)
        XCTAssertEqual(VoiceIntentParser.parse("Привет"), .greeting)
    }

    func testNamedTrackKeepsThePersonsOwnWordsAsQuery() {
        XCTAssertEqual(VoiceIntentParser.parse("Поставь Баста Сансара"), .playQuery("баста сансара"))
        XCTAssertEqual(VoiceIntentParser.parse("Поставь Lose Yourself Eminem"),
                       .playQuery("lose yourself eminem"))
        // A bare verb with no track falls back to starting the music, not an
        // empty search.
        XCTAssertEqual(VoiceIntentParser.parse("Поставь"), .playMusic)
    }

    func testUnclearPhraseIsUnknownAndNeverInventsATrack() {
        XCTAssertEqual(VoiceIntentParser.parse("абракадабра шум ветер"), .unknown)
        XCTAssertEqual(VoiceIntentParser.parse("   "), .unknown)
        XCTAssertEqual(VoiceIntentParser.parse(""), .unknown)
    }

    func testNormalizeFoldsCaseDiacriticsAndPunctuation() {
        XCTAssertEqual(VoiceIntentParser.normalize("  Ёж, Пёс!  "), "еж пес")
    }

    func testSpokenVariantsAndNegativePreference() {
        XCTAssertEqual(VoiceIntentParser.parse("Ставь Баста Сансара"), .playQuery("баста сансара"))
        XCTAssertEqual(VoiceIntentParser.parse("Вруби музыку"), .playMusic)
        XCTAssertEqual(VoiceIntentParser.parse("Включай музыку"), .playMusic)
        XCTAssertEqual(VoiceIntentParser.parse("Сними с паузы"), .resume)
        XCTAssertEqual(VoiceIntentParser.parse("Следующий трек"), .next)
        XCTAssertEqual(VoiceIntentParser.parse("Мне не нравится эта песня"), .dislike)
        XCTAssertEqual(VoiceIntentParser.parse("Поставь дизлайк"), .dislike)
        XCTAssertEqual(VoiceIntentParser.parse("Больше не включай эту песню"), .dislike)
        XCTAssertEqual(VoiceIntentParser.parse("Не ставь лайк"), .unknown)
    }

    func testExactCatalogMatchDeduplicatesEditionsAndPrefersOriginalVocal() {
        let recorded = CatalogTrack(albumID: 12, trackID: 6, title: "Lose Yourself", artist: "Eminem")
        let edition = CatalogTrack(albumID: 13, trackID: 6, title: "Lose Yourself", artist: "Eminem")
        let live = CatalogTrack(albumID: 14, trackID: 7, title: "Lose Yourself (Live)", artist: "Eminem")
        let unrelated = CatalogTrack(albumID: 15, trackID: 8, title: "Eminem", artist: "Lose Yourself Tribute")
        XCTAssertEqual(VoiceIntentParser.catalogMatch(query: "Эминем Lose Yourself", in: [live, recorded, edition, unrelated]),
                       .resolved(recorded))
        let distinct = CatalogTrack(albumID: 31, trackID: 70, title: "Lose Yourself", artist: "Eminem")
        XCTAssertEqual(VoiceIntentParser.catalogMatch(query: "Lose Yourself Eminem", in: [recorded, distinct]),
                       .choices([recorded, distinct]))
    }

    func testSansaraRecognizesExactCoCreditAndClarifiesByOrdinal() {
        let original = CatalogTrack(albumID: 9, trackID: 10, title: "Сансара", artist: "Баста, Гость")
        let other = CatalogTrack(albumID: 9, trackID: 11, title: "Баста", artist: "Сторонний исполнитель")
        let remix = CatalogTrack(albumID: 10, trackID: 12, title: "Сансара (Remix)", artist: "Баста")
        XCTAssertEqual(VoiceIntentParser.catalogMatch(query: "Баста Сансара", in: [remix, other, original]),
                       .resolved(original))
        XCTAssertEqual(VoiceIntentParser.clarification("вторую", choices: [original, remix]), remix)
        XCTAssertNil(VoiceIntentParser.clarification("Следующий трек", choices: [original, remix]))
    }

    func testBluetoothCaptureRequiresBuiltInInputAndPreservesOutput() {
        XCTAssertTrue(SystemVoiceAudioSession.supportsCapture(inputs: [.builtInMic],
                      outputs: [.bluetoothA2DP], expectsBluetooth: true))
        XCTAssertFalse(SystemVoiceAudioSession.supportsCapture(inputs: [.bluetoothHFP],
                       outputs: [.bluetoothA2DP], expectsBluetooth: true))
        XCTAssertFalse(SystemVoiceAudioSession.supportsCapture(inputs: [.builtInMic],
                       outputs: [.builtInSpeaker], expectsBluetooth: true))
        XCTAssertFalse(SystemVoiceAudioSession.supportsCapture(inputs: [],
                       outputs: [.builtInSpeaker], expectsBluetooth: false))
    }

    func testVoicePauseOwnershipSurvivesInternalRevisionButNotManualIntent() {
        let song = SongKey(title: "Fixture", artist: "Artist", durationSeconds: 120)
        let original = VoicePlaybackEvidence(song: song, generation: 42, revision: 82, playing: true)
        let owned = VoiceMusicPause(before: original, transport: 5)
        var after = original
        after.revision = 84
        after.playing = false
        XCTAssertTrue(owned.matches(after, transport: 5))
        XCTAssertFalse(owned.matches(after, transport: 6))
        after.generation = 43
        XCTAssertFalse(owned.matches(after, transport: 5))
    }

    func testUnambiguousMatchPicksOnlyASingleBestMatch() {
        let lose = CatalogTrack(albumID: 4846, trackID: 18860, title: "Lose Yourself", artist: "Eminem")
        let cool = CatalogTrack(albumID: 6017186, trackID: 44856623, title: "Cool Out", artist: "Imagine Dragons")

        XCTAssertEqual(
            VoiceIntentParser.unambiguousMatch(query: "lose yourself eminem", in: [lose, cool]),
            lose)
        // A single distinctive artist token is enough when only one row matches.
        XCTAssertEqual(
            VoiceIntentParser.unambiguousMatch(query: "eminem", in: [lose, cool]),
            lose)
    }

    func testUnambiguousMatchRefusesTiesAndEmptyResults() {
        let a = CatalogTrack(albumID: 9, trackID: 1, title: "Song One", artist: "Artist")
        let b = CatalogTrack(albumID: 9, trackID: 2, title: "Song Two", artist: "Artist")
        // Same shared-word score for two different songs: ask, never guess.
        XCTAssertNil(VoiceIntentParser.unambiguousMatch(query: "song", in: [a, b]))
        XCTAssertNil(VoiceIntentParser.unambiguousMatch(query: "lose yourself", in: []))
        XCTAssertNil(VoiceIntentParser.unambiguousMatch(query: "", in: [a]))
        XCTAssertNil(VoiceIntentParser.unambiguousMatch(query: "unknown words", in: [a, b]))
    }

    func testRecognitionModePrefersOnDeviceAndRequiresConsentForNetwork() {
        XCTAssertEqual(SpeechRecognitionService.recognitionMode(supportsOnDevice: true, allowsNetwork: false), "on-device")
        XCTAssertEqual(SpeechRecognitionService.recognitionMode(supportsOnDevice: true, allowsNetwork: true), "on-device")
        // On-device missing without consent: +ONE must refuse to upload.
        XCTAssertNil(SpeechRecognitionService.recognitionMode(supportsOnDevice: false, allowsNetwork: false))
        XCTAssertEqual(SpeechRecognitionService.recognitionMode(supportsOnDevice: false, allowsNetwork: true), "network")
    }
}

@MainActor
final class VoiceCoordinatorTests: XCTestCase {

    /// A routing double that records typed commands and ducking, and lets the
    /// test choose the catalog resolution. It performs nothing real.
    @MainActor
    final class Router: VoiceCommandRouting {
        var commands: [MusicCommand] = []
        var resolution: VoiceCatalogResolution = .notFound
        var installed: [CatalogTrack] = []
        func installArtistSelection(_ label: String, tracks: [CatalogTrack]) -> Int {
            installed = tracks
            return tracks.count
        }
        func installAlbum(_ tracks: [CatalogTrack]) -> Int {
            installed = tracks
            return tracks.count
        }
        var statusResult: MusicCommandResult = .status(track: nil, playing: false, queue: [])
        var duckLabel = "paused"
        var duckEnds: [Bool] = []
        var duckTurns: [UUID] = []
        var duckFinishes: [(UUID, String)] = []
        var observedPlayback: VoicePlaybackEvidence?
        var continuities: [VoicePlaybackEvidence?] = []
        var commandEffect: ((MusicCommand) -> Void)?
        var result: MusicCommandResult = .accepted
        var confirmation: VoiceCommandOutcome = .confirmed

        func perform(_ command: MusicCommand) -> MusicCommandResult {
            commands.append(command)
            commandEffect?(command)
            if case .status = command { return statusResult }
            return result
        }

        func resolveCatalog(_ query: String, completion: @escaping (VoiceCatalogResolution) -> Void) {
            completion(resolution)
        }

        func beginVoiceDucking() -> String { duckLabel }
        func endVoiceDucking(allowResume: Bool) { duckEnds.append(allowResume) }
        func beginVoiceDucking(turn: UUID) async -> String {
            duckTurns.append(turn)
            return duckLabel
        }
        func endVoiceDucking(turn: UUID, allowResume: Bool, reason: String) {
            duckFinishes.append((turn, reason))
            endVoiceDucking(allowResume: allowResume)
        }
        func endVoiceDucking(turn: UUID, allowResume: Bool, reason: String, continuity: VoicePlaybackEvidence?) {
            continuities.append(continuity)
            endVoiceDucking(turn: turn, allowResume: allowResume, reason: reason)
        }
        func observePlayback() -> VoicePlaybackEvidence? { observedPlayback }
        func outcome(for command: MusicCommand, before: VoicePlaybackEvidence?) -> VoiceCommandOutcome { confirmation }
        private(set) var abandoned: [MusicCommand] = []
        func abandon(_ command: MusicCommand, before: VoicePlaybackEvidence?) { abandoned.append(command) }
    }

    private struct System {
        let coordinator: VoiceSessionCoordinator
        let speech: MockSpeechRecognitionService
        let synthesis: MockSpeechSynthesisService
        let session: MockVoiceAudioSession
        let router: Router
    }

    private func makeSystem(phrases: [String], endpoint: VoiceEndpoint = VoiceEndpoint(),
                            policy: VoiceResponsePolicy = .confirming) -> System {
        let speech = MockSpeechRecognitionService(phrases: phrases)
        speech.manualFinal = true
        let synthesis = MockSpeechSynthesisService()
        synthesis.autoFinish = false
        let session = MockVoiceAudioSession()
        let router = Router()
        let coordinator = VoiceSessionCoordinator(speech: speech, synthesis: synthesis, audioSession: session,
                                                  endpoint: endpoint, policy: policy)
        coordinator.attach(router: router)
        return System(coordinator: coordinator, speech: speech, synthesis: synthesis,
                      session: session, router: router)
    }

    private func waitUntil(_ condition: @escaping () -> Bool, timeout: Int = 200) async {
        var ticks = 0
        while !condition() && ticks < timeout {
            ticks += 1
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func count(_ commands: [MusicCommand], _ match: (MusicCommand) -> Bool) -> Int {
        commands.filter(match).count
    }

    func testTwentyConsecutiveWakeSpeechAndRearmCycles() async {
        let system = makeSystem(phrases: [""])
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        defer { system.coordinator.setParty(enabled: false, foreground: true, module: .dictation) }
        for cycle in 1...20 {
            await waitUntil({ system.speech.wakeRunning }, timeout: 400)
            XCTAssertTrue(system.speech.wakeRunning)
            system.speech.emitWake("Плюсик, привет", final: true)
            await waitUntil { system.coordinator.state == .speaking }
            XCTAssertFalse(system.speech.wakeRunning)
            XCTAssertEqual(system.synthesis.spoken.count, cycle)
            system.synthesis.finishNow()
            XCTAssertEqual(system.coordinator.state, .idle)
        }
        await waitUntil { system.speech.wakeRunning }
        XCTAssertTrue(system.speech.wakeRunning)
        XCTAssertEqual(system.router.duckFinishes.count, 20)
    }

    func testDeadStreamRecoveryIsBoundedAndRejectsLateFailure() async throws {
        var sample = InputPulse.Reading()
        XCTAssertFalse(sample.stalled(since: 5, now: 7.9))
        XCTAssertTrue(sample.stalled(since: 5, now: 8))
        sample.lastUptime = 7
        sample.meanDB = -95
        XCTAssertFalse(sample.stalled(since: 5, now: 8))
        let system = makeSystem(phrases: [""])
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        defer { system.coordinator.setParty(enabled: false, foreground: true, module: .dictation) }
        await waitUntil { system.speech.wakeRunning }
        let old = try XCTUnwrap(system.speech.wakeFailure)
        old()
        await waitUntil { system.speech.wakeRunning }
        old()
        XCTAssertTrue(system.speech.wakeRunning)
        system.speech.wakeFailure?()
        await waitUntil { system.speech.wakeRunning }
        system.speech.wakeFailure?()
        XCTAssertEqual(system.coordinator.partyCapture, .failed)
        XCTAssertEqual(system.coordinator.healthSnapshot.streamRestarts, 2)
        XCTAssertFalse(system.speech.wakeRunning)
    }

    func testBargeButtonAndMalformedTurnKeepLastConfirmedExchange() async throws {
        struct Keys: AIKeyStorage {
            func read() throws -> String? { "fixture-only" }
            func replace(_ key: String) throws {}
            func remove() throws {}
        }
        let suite = "test.voice." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var messages: [[[String: String]]] = []
        let settings = AISettings(keys: Keys(), defaults: defaults, transport: { request in
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            messages.append(try XCTUnwrap(json["messages"] as? [[String: String]]))
            let answer = messages.count == 2 ? "{oops" : "BMW выпускает автомобили."
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": answer]]]])
            return (data, try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        settings.model = "vendor/test"
        settings.enabled = true
        let questions = ["Расскажи про BMW", "А какая у них самая быстрая машина?", "Сколько она стоит?", "А какие у неё конкуренты?", "А что лучше, она или Mercedes?"]
        let system = makeSystem(phrases: questions)
        system.coordinator.attachAI(settings)
        system.coordinator.start()
        for i in questions.indices {
            if i > 0 { XCTAssertTrue(VoiceSessionCoordinator.isAddressedFollowUp(questions[i])) }
            await waitUntil { system.coordinator.isCapturing }
            system.speech.deliverFinal()
            await waitUntil { system.coordinator.state == .speaking }
            XCTAssertEqual(system.coordinator.state, .speaking)
            if i == 0 {
                system.coordinator.toggle()
                XCTAssertFalse(system.synthesis.isSpeaking)
            } else {
                if i == 1 { XCTAssertEqual(system.synthesis.spoken.last, SpokenReply.retry) }
                system.synthesis.finishNow()
                if i + 1 < questions.count { system.coordinator.start() }
            }
        }
        XCTAssertEqual(messages.count, questions.count)
        let last = try XCTUnwrap(messages.last)
        XCTAssertTrue(last.contains { $0["content"] == questions[0] })
        XCTAssertTrue(last.contains { $0["content"] == "BMW выпускает автомобили." })
        XCTAssertFalse(last.contains { $0["content"] == SpokenReply.retry || $0["content"] == questions[1] })
        XCTAssertEqual(system.coordinator.healthSnapshot.modelIssue, .modelMalformed)
        XCTAssertEqual(system.coordinator.healthSnapshot.responseFormat, .plain)
        XCTAssertTrue(system.router.commands.isEmpty)
    }

    /// P0-2 end-to-end: a free description that the catalog cannot resolve earns
    /// exactly one recovery model call, the model's own search runs through the
    /// same real catalog path, and an empty result never loops into a second
    /// call. No phrase/genre list is involved — the phrase stays a normal local
    /// `.playQuery` and only the empty outcome escalates once.
    func testFreeDescriptionRecoversOnceThroughTheModelOnAnEmptySearch() async throws {
        struct Keys: AIKeyStorage {
            func read() throws -> String? { "fixture-only" }
            func replace(_ key: String) throws {}
            func remove() throws {}
        }
        let suite = "test.voice.recovery." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var requests = 0
        var modelQueries: [String] = []
        var sentPhrases: [String] = []
        let settings = AISettings(keys: Keys(), defaults: defaults, transport: { request in
            requests += 1
            if let body = request.httpBody,
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let messages = json["messages"] as? [[String: String]] {
                sentPhrases.append(messages.last?["content"] ?? "")
            }
            // The recovery asks for its own query, which also finds nothing: the
            // turn must still spend only this one call.
            let outcome = #"{"kind":"playQuery","query":"дискотека 90-х"}"#
            modelQueries.append(outcome)
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": outcome]]]])
            return (data, try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                                                        httpVersion: nil, headerFields: nil)))
        })
        settings.model = "vendor/test"
        settings.enabled = true
        let system = makeSystem(phrases: ["включи школьные дискотеки"])
        system.coordinator.attachAI(settings)
        // Both the literal lookup and the recovery's own search find nothing.
        system.router.resolution = .notFound
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        // The recovery model call runs, its search finds nothing, and the turn
        // ends honestly instead of starting another recovery.
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(requests, 1, "an empty local search earns exactly one recovery call")
        XCTAssertEqual(sentPhrases.last, "школьные дискотеки",
                       "the same local query the search used reaches the model, with no hardcoded rewrite")
        // Give any stray re-recovery a fair chance to fire, then prove it did not.
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(requests, 1, "an empty recovery search must not loop into a second call")
        system.synthesis.finishNow()
    }

    /// P0-2: only the open window plus a confirmed track widens the free
    /// follow-up menu to the music kinds — never a hardcoded mood/phrase list.
    func testTheMusicMenuOpensOnlyInsideTheWindowWithAConfirmedTrack() {
        XCTAssertTrue(VoiceSessionCoordinator.opensMusicMenuForFreeFollowUp(
            windowActive: true, trackConfirmed: true))
        XCTAssertFalse(VoiceSessionCoordinator.opensMusicMenuForFreeFollowUp(
            windowActive: true, trackConfirmed: false))
        XCTAssertFalse(VoiceSessionCoordinator.opensMusicMenuForFreeFollowUp(
            windowActive: false, trackConfirmed: true))
    }

    /// P0-2 end-to-end: inside the open follow-up window, with a track confirmed,
    /// a free adjustment ("а теперь пожёстче") reaches the model with the music
    /// menu open, so Плюсик can change the wave instead of only talking. The
    /// opener mirrors the proven party-window flow.
    func testInWindowFreeAdjustmentReachesTheModelWithTheMusicMenuOpen() async throws {
        struct Keys: AIKeyStorage {
            func read() throws -> String? { "fixture-only" }
            func replace(_ key: String) throws {}
            func remove() throws {}
        }
        let suite = "test.voice.menu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var menus: [String] = []
        let settings = AISettings(keys: Keys(), defaults: defaults, transport: { request in
            let system = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
                .flatMap { $0["messages"] as? [[String: String]] }?.first?["content"] ?? ""
            menus.append(system)
            let outcome = #"{"kind":"answer","text":"Сделаю пожёстче."}"#
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": outcome]]]])
            return (data, try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                                                        httpVersion: nil, headerFields: nil)))
        })
        settings.model = "vendor/test"
        settings.enabled = true
        let system = makeSystem(phrases: ["открой викторину", "а теперь пожёстче"])
        system.coordinator.attachAI(settings)
        system.router.observedPlayback = VoicePlaybackEvidence(
            song: SongKey(title: "Changes", artist: "2Pac", durationSeconds: 260),
            generation: 1, playing: true, confirmedMetadata: true)
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        defer { system.coordinator.setParty(enabled: false, foreground: true, module: .dictation) }
        system.coordinator.entertainmentCommand = { phrase, _ in phrase == "открой викторину" ? "Открываю" : nil }
        // First turn opens the bounded window the same way the proven flow does.
        await waitUntil { system.speech.wakeRunning }
        system.speech.emitWake("Плюсик, открой викторину", final: true)
        await waitUntil { system.coordinator.state == .speaking }
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.partyCapture == .followUp }
        XCTAssertEqual(system.coordinator.partyCapture, .followUp, "the turn opened the follow-up window")
        XCTAssertTrue(menus.isEmpty, "the opening turn was handled locally")
        // Second turn: the free adjustment inside the window while a track plays.
        system.speech.emitWake("а теперь пожёстче", final: true)
        await waitUntil { system.coordinator.state == .speaking }
        await waitUntil { !menus.isEmpty }
        XCTAssertTrue(menus.last?.contains("musicSelection") == true,
                      "inside the window the music menu is open, with no hardcoded mood list")
        XCTAssertTrue(menus.last?.contains("startMusic") == true)
        system.synthesis.finishNow()
    }

    /// P0-2: the same free adjustment with no open window keeps the dialogue-only
    /// menu, so the widening is caused by the window — never by the phrase.
    func testOutsideTheWindowAFreeAdjustmentKeepsTheDialogueOnlyMenu() async throws {
        struct Keys: AIKeyStorage {
            func read() throws -> String? { "fixture-only" }
            func replace(_ key: String) throws {}
            func remove() throws {}
        }
        let suite = "test.voice.menu.out." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var menus: [String] = []
        let settings = AISettings(keys: Keys(), defaults: defaults, transport: { request in
            let system = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
                .flatMap { $0["messages"] as? [[String: String]] }?.first?["content"] ?? ""
            menus.append(system)
            let outcome = #"{"kind":"answer","text":"Пожёстче — это по настроению."}"#
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": outcome]]]])
            return (data, try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                                                        httpVersion: nil, headerFields: nil)))
        })
        settings.model = "vendor/test"
        settings.enabled = true
        let system = makeSystem(phrases: ["а теперь пожёстче"])
        system.coordinator.attachAI(settings)
        system.router.observedPlayback = VoicePlaybackEvidence(
            song: SongKey(title: "Changes", artist: "2Pac", durationSeconds: 260),
            generation: 1, playing: true, confirmedMetadata: true)
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        await waitUntil { !menus.isEmpty }
        XCTAssertTrue(menus.last?.contains("musicSelection") == false,
                      "with no open window the same phrase stays dialogue-only")
        system.synthesis.finishNow()
    }

    func testSpokenTextAndStrictDoubleEncoding() throws {
        XCTAssertEqual(SpokenReply.clean(#"**BMW** «M3»\nстоит 2,5 млн. \"Lose Yourself\"!"#), "BMW M3 стоит 2,5 млн. Lose Yourself!")
        XCTAssertEqual(SpokenReply.clean("Один. Два. Три. Четыре.", brief: true), "Один. Два. Три.")
        XCTAssertEqual(SpokenReply.clean("Цена 3.5 млн. Это BMW."), "Цена 3.5 млн. Это BMW.")
        let action = #"{"kind":"playQuery","query":"X"}"#
        let answer = #"{"kind":"answer","text":"Реплика"}"#
        XCTAssertEqual(SpokenReply.clean(action), SpokenReply.retry)
        XCTAssertNil(RouterAIProvider.planJSON(String(decoding: try JSONEncoder().encode(action), as: UTF8.self)))
        XCTAssertEqual(RouterAIProvider.planJSON(String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)), answer)
    }

    func testNameAfterShortListeningWindowKeepsConversation() async {
        let system = makeSystem(phrases: [])
        system.coordinator.followUpSeconds = 1
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        defer { system.coordinator.setParty(enabled: false, foreground: true, module: .dictation) }
        await waitUntil { system.coordinator.partyCapture == .wakeReady }
        system.coordinator.entertainmentCommand = { phrase, _ in phrase == "открой викторину" ? "Открываю" : nil }
        system.speech.emitWake("Плюсик, открой викторину", final: true)
        await waitUntil { system.coordinator.state == .speaking }
        let id = system.coordinator.diagnostics.conversationID
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.partyCapture == .followUp }
        await waitUntil { system.coordinator.partyCapture == .wakeReady }
        XCTAssertEqual(system.coordinator.partyCapture, .wakeReady)
        system.speech.emitWake("Плюсик, что сейчас играет", final: true)
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.coordinator.diagnostics.conversationID, id)
        system.synthesis.finishNow()
    }

    /// P2 (Build 33): the post-answer listening window is capped at 3.5 s, while
    /// a shorter person setting is honoured and the remaining conversation time
    /// is never exceeded.
    func testFollowUpWindowIsCappedAtThreePointFiveSeconds() {
        XCTAssertEqual(VoiceSessionCoordinator.followUpWindowSeconds, 3.5)
        XCTAssertEqual(VoiceSessionCoordinator.followUpWindow(userSeconds: 10, remainingConversation: 600), 3.5)
        XCTAssertEqual(VoiceSessionCoordinator.followUpWindow(userSeconds: 1, remainingConversation: 600), 1)
        XCTAssertEqual(VoiceSessionCoordinator.followUpWindow(userSeconds: 20, remainingConversation: 2), 2)
    }

    func testLoadingNeverReportsPreviousTrack() async {
        let system = makeSystem(phrases: ["Что сейчас играет?"])
        system.router.observedPlayback = VoicePlaybackEvidence(song: SongKey(title: "Changes", artist: "2Pac", durationSeconds: 260), generation: 2, playing: true, confirmedMetadata: false)
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        XCTAssertFalse(system.coordinator.answer.contains("Changes"))
        XCTAssertTrue(system.coordinator.answer.contains("уточняю"))
        system.synthesis.finishNow()
    }

    func testChoiceNeverConsumesTransportOrRepeatsForStatus() async {
        let system = makeSystem(phrases: ["Включи Eminem Lose Yourself", "Что сейчас играет?"])
        system.router.resolution = .choices([CatalogTrack(albumID: 1, trackID: 1, title: "Lose Yourself", artist: "Eminem"),
                                             CatalogTrack(albumID: 2, trackID: 2, title: "Lose Yourself", artist: "Eminem")])
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        XCTAssertTrue(system.coordinator.awaitingCatalogChoice)
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        XCTAssertFalse(system.coordinator.awaitingCatalogChoice)
        XCTAssertEqual(system.coordinator.answer, VoiceLines.nothingPlaying)
        system.synthesis.finishNow()
    }

    func testManualTrackInvalidatesVoiceOptionsAndReadsLatestEvidence() async {
        let system = makeSystem(phrases: ["Включи Eminem Lose Yourself", "Что сейчас играет?"])
        let rows = [1, 2].map { CatalogTrack(albumID: UInt64($0), trackID: UInt64($0), title: "Lose Yourself", artist: "Eminem") }
        system.router.resolution = .choices(rows)
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertTrue(system.coordinator.answer.contains("вариант"))
        system.coordinator.manualSelection()
        XCTAssertFalse(system.coordinator.awaitingCatalogChoice)
        system.router.observedPlayback = VoicePlaybackEvidence(song: SongKey(title: "Lose Yourself", artist: "Eminem", durationSeconds: 300), generation: 1, playing: true)
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.router.observedPlayback = VoicePlaybackEvidence(song: SongKey(title: "Changes", artist: "2Pac", durationSeconds: 260), generation: 2, playing: true)
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertTrue(system.coordinator.answer.contains("2Pac"))
        XCTAssertTrue(system.coordinator.answer.contains("Changes"))
        system.synthesis.finishNow()
    }

    func testArtistSelectionAndAlbumChoiceDispatchOnlyConfirmedRows() async {
        let a = CatalogTrack(albumID: 1, trackID: 2, title: "A", artist: "Eminem")
        let b = CatalogTrack(albumID: 3, trackID: 4, title: "B", artist: "Eminem")
        let artist = makeSystem(phrases: ["Включи Эминема"])
        artist.router.resolution = .artistSelection("Eminem", [a,b])
        artist.coordinator.start()
        await waitUntil { artist.coordinator.isCapturing }
        artist.speech.deliverFinal()
        await waitUntil { artist.coordinator.state == .speaking }
        XCTAssertEqual(artist.router.installed, [a,b])
        XCTAssertTrue(artist.router.commands.contains { if case .startFlow = $0 { return true }; return false })
        artist.synthesis.finishNow()
        let album = makeSystem(phrases: ["Включи альбом Эминема", "второй"])
        album.router.resolution = .albumOptions([a,b])
        album.coordinator.start()
        await waitUntil { album.coordinator.isCapturing }
        album.speech.deliverFinal()
        XCTAssertTrue(album.router.commands.isEmpty)
        XCTAssertTrue(album.coordinator.answer.contains("альбома"))
        album.synthesis.finishNow()
        await waitUntil { album.coordinator.isCapturing }
        album.speech.deliverFinal()
        await waitUntil { album.coordinator.state == .speaking }
        XCTAssertEqual(album.router.installed, [b])
        XCTAssertTrue(album.router.commands.contains { if case .startFlow = $0 { return true }; return false })
        album.synthesis.finishNow()
    }

    func testArtistResolutionBeyondAliasesAndLocalQuiz() async {
        for name in ["Rihanna", "Sade", "A New Band"] {
            let row = CatalogTrack(albumID: 5, trackID: 44, title: "Diamonds", artist: name)
            XCTAssertEqual(VoiceIntentParser.voicedCatalogMatch(query: name, in: [row]), .artistSelection(name, [row]))
        }
        XCTAssertEqual(IntentRouter.route("Включи Рианну"), .local(.playQuery("rihanna")))
        for query in ["Включи рэп нулевых", "Поставь что-нибудь из старого рэпа", "Включи что-нибудь похожее"] {
            XCTAssertEqual(IntentRouter.route(query), .model(.musicWish))
        }
        let system = makeSystem(phrases: ["Плюсик, давай сыграем в викторину"])
        system.coordinator.entertainmentCommand = { phrase, _ in
            EntertainmentEngine.requestedGame(VoiceIntentParser.normalize(phrase)) == .quiz ? "Подготовка" : nil
        }
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        XCTAssertEqual(system.coordinator.answer, "Подготовка")
        XCTAssertTrue(system.router.commands.isEmpty)
        system.synthesis.finishNow()
    }

    func testArtistAndAlbumRequireCatalogCredits() {
        let row = CatalogTrack(albumID: 1, trackID: 2, title: "Synthetic", artist: "Eminem")
        let wrong = CatalogTrack(albumID: 3, trackID: 4, title: "Eminem", artist: "Other")
        XCTAssertEqual(IntentRouter.route("Включи Эминема"), .local(.playQuery("eminem")))
        XCTAssertEqual(IntentRouter.route("Включи альбом Эминема"), .local(.playQuery("альбом eminem")))
        XCTAssertEqual(VoiceIntentParser.voicedCatalogMatch(query: "Эминема", in: [wrong, row]), .artistSelection("Eminem", [row]))
        XCTAssertEqual(VoiceIntentParser.voicedCatalogMatch(query: "альбом Эминема", in: [wrong, row]), .albumOptions([row]))
        XCTAssertEqual(VoiceIntentParser.voicedCatalogMatch(query: "альбом Эминема", in: [wrong]), .notFound)
        XCTAssertEqual(VoiceIntentParser.voicedCatalogMatch(query: "Эминема", in: [wrong]), .notFound)
        XCTAssertEqual(IntentRouter.route("Включи джаз"), .model(.musicWish))
        XCTAssertEqual(IntentRouter.route("Продолжи подборку"), .local(.playMusic))
    }

    func testPauseCommandRunsExactlyOnceAndRestoresTheSession() async {
        let system = makeSystem(phrases: ["поставь на паузу"])
        system.coordinator.start()
        await waitUntil { system.coordinator.isRecognizing }
        XCTAssertTrue(system.coordinator.isRecognizing)
        XCTAssertEqual(system.session.activated, 1)

        // The interim text is shown but never acted on.
        XCTAssertTrue(system.router.commands.isEmpty)
        XCTAssertEqual(system.coordinator.recognizedText, "поставь на паузу")

        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(count(system.router.commands) { if case .pause = $0 { return true }; return false }, 1)

        system.synthesis.finishNow()
        await waitUntil { system.coordinator.state == .idle }
        XCTAssertEqual(system.session.restored, 1)
        XCTAssertEqual(system.session.current.category, "playback")
        XCTAssertEqual(system.router.duckEnds, [false], "an explicit pause must not be undone by the voice turn")
    }

    func testStaleFinalResultAfterCancelIsIgnored() async {
        let system = makeSystem(phrases: ["следующая песня"])
        system.coordinator.start()
        await waitUntil { system.coordinator.isRecognizing }
        system.coordinator.cancel()
        XCTAssertEqual(system.speech.cancelCount, 1)
        XCTAssertEqual(system.session.restored, 1)

        // The microphone was already closed; a late final result must be
        // ignored, not executed.
        system.speech.forceFinal("следующая песня")
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(system.router.commands.contains { if case .next = $0 { return true }; return false })
    }

    func testPermissionDenialIsReportedHonestlyAndRunsNothing() async {
        let system = makeSystem(phrases: ["включи музыку"])
        system.speech.prepareError = .microphoneDenied

        system.coordinator.start()
        await waitUntil { system.coordinator.answer == VoiceLines.permissionDenied }
        XCTAssertEqual(system.coordinator.diagnostics.lastError, "microphoneDenied")
        XCTAssertTrue(system.router.commands.isEmpty)
    }

    func testOnDeviceUnavailableRequiresExplicitConsent() async {
        // Without consent the real service refuses; the coordinator surfaces an
        // honest on-device error and never commands the music.
        let system = makeSystem(phrases: ["включи музыку"])
        system.speech.prepareError = .onDeviceUnavailable
        system.coordinator.start()
        await waitUntil { system.coordinator.diagnostics.lastError == "onDeviceUnavailable" }
        XCTAssertEqual(system.coordinator.answer, VoiceLines.networkConsent)
        XCTAssertTrue(system.router.commands.isEmpty)
    }

    func testNeutralCommandResumesMusicThatWasPlaying() async {
        let system = makeSystem(phrases: ["что сейчас играет"])
        system.router.statusResult = .status(
            track: SongKey(title: "Song", artist: "Artist", durationSeconds: 120),
            playing: true, queue: [])

        system.coordinator.start()
        await waitUntil { system.coordinator.isRecognizing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertTrue(system.coordinator.answer.contains("Сейчас играет"))

        system.synthesis.finishNow()
        await waitUntil { system.coordinator.state == .idle }
        // The view's duck guard resumes only when music was playing before and
        // no explicit stop was requested.
        XCTAssertEqual(system.router.duckEnds, [true])
    }

    func testNamedTrackIsResolvedAndPlayedThroughTypedCommands() async {
        let system = makeSystem(phrases: ["поставь lose yourself eminem"])
        system.router.resolution = .resolved(
            CatalogTrack(albumID: 4846, trackID: 18860, title: "Lose Yourself", artist: "Eminem"))

        system.coordinator.start()
        await waitUntil { system.coordinator.isRecognizing }
        system.speech.deliverFinal()
        await waitUntil { self.count(system.router.commands) { if case .playReference = $0 { return true }; return false } == 1 }
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.coordinator.answer, "Ставлю Eminem, Lose Yourself")

        system.synthesis.finishNow()
        await waitUntil { system.coordinator.state == .idle }
    }

    func testAmbiguousTrackAsksForAChoice() async {
        let system = makeSystem(phrases: ["поставь песня"])
        system.router.resolution = .ambiguous

        system.coordinator.start()
        await waitUntil { system.coordinator.isRecognizing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.answer == VoiceLines.ambiguous }
        XCTAssertEqual(system.coordinator.answer, VoiceLines.ambiguous)
        XCTAssertEqual(count(system.router.commands) { if case .playReference = $0 { return true }; return false }, 0)
        system.synthesis.finishNow()
    }

    func testMusicStartsThroughTheExistingFlowCommand() async {
        let system = makeSystem(phrases: ["включи музыку"])
        system.coordinator.start()
        await waitUntil { system.coordinator.isRecognizing }
        system.speech.deliverFinal()
        await waitUntil { self.count(system.router.commands) { if case .startFlow = $0 { return true }; return false } == 1 }
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.coordinator.answer, VoiceLines.playingMusic)
        system.synthesis.finishNow()
    }

    func testRepressingFinishesCaptureAndCancelRestoresMusic() async {
        let system = makeSystem(phrases: ["пауза"])
        system.coordinator.start()
        await waitUntil { system.coordinator.isRecognizing }

        system.coordinator.toggle()
        XCTAssertEqual(system.speech.startCount, 1)
        XCTAssertEqual(system.coordinator.state, .finalizing)
        XCTAssertFalse(system.speech.diagnostics.engineRunning)
        system.coordinator.cancel()
        XCTAssertEqual(system.coordinator.state, .cancelled)
        XCTAssertEqual(system.session.restored, 1)
        XCTAssertEqual(system.router.duckEnds, [true])
        XCTAssertTrue(system.router.commands.isEmpty)
    }

    func testSilenceClosesTapAndMissingFinalNeverExecutesPartial() async {
        let system = makeSystem(phrases: ["следующий трек"],
                                endpoint: VoiceEndpoint(silence: 0.05, finalWait: 0.08, poll: 0.01))
        system.coordinator.start()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.coordinator.diagnostics.endpoint, "silence")
        XCTAssertEqual(system.coordinator.diagnostics.lastError, "final-timeout")
        XCTAssertEqual(system.speech.stopCount, 1)
        XCTAssertFalse(system.speech.diagnostics.tapInstalled)
        XCTAssertTrue(system.router.commands.isEmpty)
        system.synthesis.finishNow()
        XCTAssertEqual(system.router.duckEnds, [true])
    }

    func testEndpointKeepsTheTurnOpenWhileTextIsGrowing() {
        var endpoint = VoiceEndpoint()
        XCTAssertEqual(endpoint.reason(now: 5, since: 0, hasText: false), "no-speech")
        // BUG-006: a pause longer than the raw-energy window does not close the
        // turn while recognized text is still fresh.
        endpoint.lastSound = 1.0
        endpoint.lastText = 4.0
        XCTAssertNil(endpoint.reason(now: 5, since: 0, hasText: true))
        // Once neither audio nor text moves for the whole window, it closes.
        XCTAssertEqual(endpoint.reason(now: 7.0, since: 0, hasText: true), "silence")
        // The absolute ceiling still bounds the turn regardless of activity.
        endpoint.lastText = 7.4
        XCTAssertEqual(endpoint.reason(now: 21, since: 0, hasText: true), "absolute-limit")
    }

    func testOldAndDuplicateFinalCannotExecuteAfterReopening() async throws {
        let system = makeSystem(phrases: ["пауза", "пауза"])
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        let oldID = try XCTUnwrap(system.speech.sessionID)
        system.coordinator.cancel()
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.forceFinal("следующий трек", sessionID: oldID)
        XCTAssertTrue(system.router.commands.isEmpty)
        system.speech.deliverFinal()
        system.speech.forceFinal("следующий трек")
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.router.commands.count, 1)
    }

    func testIndependentVoiceCheckNeverStartsRecognitionOrMusicCommand() async {
        let system = makeSystem(phrases: ["следующий трек"])
        system.coordinator.testVoice()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.synthesis.spoken, [VoiceLines.greeting])
        XCTAssertEqual(system.speech.startCount, 0)
        XCTAssertTrue(system.router.commands.isEmpty)
        system.synthesis.finishNow()
        XCTAssertEqual(system.coordinator.diagnostics.synthesis, "finished")
    }

    func testVoiceReportKeepsPreviousSessionWithoutPrivateTranscript() async {
        let phrase = "синтетическая персональная фраза"
        let system = makeSystem(phrases: [phrase])
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        let firstID = system.coordinator.diagnostics.sessionID
        system.coordinator.cancel()
        system.coordinator.testVoice()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertTrue(system.coordinator.report.contains(firstID))
        XCTAssertTrue(system.coordinator.report.contains("synthesis-test"))
        XCTAssertFalse(system.coordinator.report.contains(phrase))
        system.synthesis.finishNow()
    }

    func testUnknownCommandListensAgainOnlyAfterSynthesisAndReleasesOnce() async throws {
        let system = makeSystem(phrases: ["неизвестная фраза", "пауза"])
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        let first = try XCTUnwrap(system.speech.sessionID)
        let turn = system.coordinator.diagnostics.sessionID
        system.speech.deliverFinal()
        XCTAssertEqual(system.coordinator.state, .speaking)
        XCTAssertFalse(system.speech.isRunning)
        XCTAssertEqual(system.speech.startCount, 1)
        XCTAssertTrue(system.router.duckEnds.isEmpty)
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.isCapturing }
        XCTAssertEqual(system.coordinator.diagnostics.sessionID, turn)
        XCTAssertNotEqual(system.speech.sessionID, first)
        system.speech.forceFinal("следующий трек", sessionID: first)
        XCTAssertTrue(system.router.commands.isEmpty)
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        system.synthesis.finishNow()
        XCTAssertEqual(system.router.commands.count, 1)
        XCTAssertEqual(system.router.duckEnds, [false])
    }

    func testDuckingKeepsOneLeaseAcrossRetryAndReleasesItOnInterruption() async {
        let system = makeSystem(phrases: ["неизвестная фраза", "что сейчас играет"])
        system.router.duckLabel = "duckingMode=ducking"
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        XCTAssertTrue(system.synthesis.isSpeaking)
        XCTAssertFalse(system.speech.isRunning)
        XCTAssertEqual(system.router.duckTurns.count, 1)
        XCTAssertTrue(system.router.duckFinishes.isEmpty)
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.isCapturing }
        XCTAssertEqual(system.speech.startCount, 2)
        XCTAssertEqual(system.router.duckTurns.count, 1)
        system.coordinator.handleInterruption(reason: "system-interruption")
        XCTAssertFalse(system.speech.isRunning)
        XCTAssertEqual(system.router.duckFinishes.count, 1)
        XCTAssertEqual(system.router.duckFinishes.first?.0, system.router.duckTurns.first)
        XCTAssertEqual(system.router.duckFinishes.first?.1, "system-interruption")
        XCTAssertEqual(system.router.duckEnds, [false])
    }

    func testDuckingCaptureCancellationAndSynthesisFailureReleaseOwnTurns() async {
        let system = makeSystem(phrases: ["что сейчас играет"])
        system.router.duckLabel = "duckingMode=ducking"
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.coordinator.cancel()
        system.coordinator.testVoice()
        await waitUntil { system.coordinator.state == .speaking }
        system.synthesis.onFailure?("test-synthesis-error")
        XCTAssertEqual(system.router.duckFinishes.map { $0.0 }, system.router.duckTurns)
        XCTAssertEqual(system.router.duckFinishes.map { $0.1 }, ["cancelled", "test-synthesis-error"])
        XCTAssertEqual(Set(system.router.duckTurns).count, 2)
    }

    func testConfirmedResumeSurvivesCancelDuringSpeechWithoutNewDuckingLease() async {
        let system = makeSystem(phrases: ["продолжай"])
        system.router.duckLabel = "duckingMode=ducking"
        let song = SongKey(title: "Fixture", artist: "Artist", durationSeconds: 120)
        let paused = VoicePlaybackEvidence(song: song, position: 18, generation: 3,
                                           mediaPaused: true, mediaIdentity: 2, userPaused: true)
        system.router.observedPlayback = paused
        system.router.commandEffect = { [weak router = system.router] command in
            if case .resume = command {
                router?.observedPlayback?.playing = true
                router?.observedPlayback?.mediaPaused = false
                router?.observedPlayback?.userPaused = false
            }
        }
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        system.router.observedPlayback?.playing = false
        system.router.observedPlayback?.mediaPaused = true
        system.coordinator.cancel()
        XCTAssertEqual(system.router.duckTurns.count, 1)
        XCTAssertEqual(system.router.continuities.compactMap { $0 }.first?.mediaIdentity, 2)
        XCTAssertEqual(system.router.duckFinishes.first?.1, "cancelled")
    }

    func testAudioContinuityRejectsExplicitPauseInterruptionAndPreviousMedia() {
        let song = SongKey(title: "Fixture", artist: "Artist", durationSeconds: 120)
        let original = VoicePlaybackEvidence(song: song, position: 18, generation: 3, playing: true,
                                             mediaPaused: false, mediaIdentity: 2, transport: 4)
        var current = original
        current.playing = false
        current.mediaPaused = true
        XCTAssertNotNil(VoicePlaybackEvidence.continuityTarget(initial: original, confirmed: nil, current: current, permitted: true))
        XCTAssertNil(VoicePlaybackEvidence.continuityTarget(initial: original, confirmed: nil, current: current, permitted: false))
        current.userPaused = true
        XCTAssertNil(VoicePlaybackEvidence.continuityTarget(initial: original, confirmed: original, current: current, permitted: true))
        current.userPaused = false
        current.generation += 1
        XCTAssertNil(VoicePlaybackEvidence.continuityTarget(initial: original, confirmed: nil, current: current, permitted: true))
        current.playing = true
        XCTAssertEqual(VoicePlaybackEvidence.continuityTarget(initial: original, confirmed: nil, current: current, permitted: true)?.generation, 4)
    }

    func testPersistentMusicSessionSpansCaptureAnswerCancelAndExplicitStop() async {
        let system = makeSystem(phrases: ["что сейчас играет", "что сейчас играет"])
        system.router.duckLabel = "duckingMode=ducking"
        system.coordinator.prepareMusicAudio()
        system.coordinator.prepareMusicAudio()
        XCTAssertEqual(system.session.preparationCount, 1)
        XCTAssertEqual(system.speech.startCount, 0)
        XCTAssertFalse(system.speech.diagnostics.recognitionTaskActive)

        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        XCTAssertTrue(system.speech.diagnostics.recognitionTaskActive)
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertFalse(system.speech.diagnostics.engineRunning)
        XCTAssertFalse(system.speech.diagnostics.tapInstalled)
        XCTAssertFalse(system.speech.diagnostics.recognitionTaskActive)
        system.synthesis.finishNow()
        XCTAssertTrue(system.coordinator.diagnostics.sessionRetainedAfterTurn)
        XCTAssertEqual(system.session.current.category, "playAndRecord")

        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.coordinator.cancel()
        XCTAssertFalse(system.speech.diagnostics.recognitionTaskActive)
        XCTAssertEqual(system.session.activated, 0)
        XCTAssertEqual(system.session.restored, 0)
        XCTAssertEqual(system.session.preparationCount, 1)
        system.coordinator.endMusicAudio(reason: "music-stopped")
        XCTAssertFalse(system.session.ownsMusicSession)
        XCTAssertEqual(system.session.restored, 1)
        XCTAssertEqual(system.session.endReasons, ["music-stopped"])
    }

    func testHostOffersOnceInAQuietMomentAndHonoursTheReply() async {
        // No model is attached: the whole host path must be local.
        let system = makeSystem(phrases: ["привет", "давай", "нет"])
        system.coordinator.setParty(enabled: false, foreground: true, module: .none)
        system.coordinator.hostEnabled = true
        system.coordinator.hostPauseSeconds = 0.15
        // P3: production waits an hour of active evening; the test needs the
        // first suggestion immediately.
        system.coordinator.hostFirstDelaySeconds = 0
        system.coordinator.isGameActive = { false }
        system.coordinator.hostOpenGame = { nil }

        // One ordinary local turn. When it ends, the host arms its own pause and
        // then speaks by itself — no polling, no model request.
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        system.synthesis.finishNow()
        await waitUntil({ system.coordinator.state == .speaking }, timeout: 400)
        XCTAssertEqual(system.synthesis.spoken.last?.contains("шутк"), true)
        let afterOffer = system.synthesis.spoken.count
        system.coordinator.offerHostMoment()
        XCTAssertEqual(system.synthesis.spoken.count, afterOffer)
        system.synthesis.finishNow()
        await waitUntil { !system.coordinator.state.isBusy }

        // Accepting speaks the offer's own local line.
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.synthesis.spoken.last?.contains("тишина"), true)
        system.synthesis.finishNow()
        await waitUntil { !system.coordinator.state.isBusy }
        system.coordinator.setParty(enabled: false, foreground: false, module: .none)
    }

    func testHostStopsOfferingAfterARefusal() async {
        let system = makeSystem(phrases: ["привет", "нет"])
        system.coordinator.setParty(enabled: false, foreground: true, module: .none)
        system.coordinator.hostEnabled = true
        system.coordinator.hostPauseSeconds = 0.15
        // P3: production waits an hour of active evening; the test needs the
        // first suggestion immediately.
        system.coordinator.hostFirstDelaySeconds = 0
        system.coordinator.isGameActive = { false }
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        system.synthesis.finishNow()
        await waitUntil({ system.coordinator.state == .speaking }, timeout: 400)
        system.synthesis.finishNow()
        await waitUntil { !system.coordinator.state.isBusy }
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.synthesis.spoken.last, "Хорошо, больше не предлагаю.")
        system.synthesis.finishNow()
        await waitUntil { !system.coordinator.state.isBusy }
        let spoken = system.synthesis.spoken.count
        system.coordinator.setParty(enabled: false, foreground: false, module: .none)
        system.coordinator.setParty(enabled: false, foreground: true, module: .none)
        system.coordinator.offerHostMoment()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(system.synthesis.spoken.count, spoken)
        system.coordinator.setParty(enabled: false, foreground: false, module: .none)
    }

    func testPartyRequiresCaptureStartupAndIgnoresBackgroundAndPartialResults() async {
        let system = makeSystem(phrases: [""])
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        XCTAssertEqual(system.coordinator.partyCapture, .wakeStarting)
        await waitUntil { system.coordinator.partyCapture == .wakeReady }
        XCTAssertTrue(system.speech.wakeRunning)
        system.speech.emitWake("Плюсик, следующая песня", final: false)
        system.speech.emitWake("Мы обсуждали следующую песню", final: true)
        XCTAssertTrue(system.router.commands.isEmpty)
        system.speech.emitWake("Плюсик.", final: true)
        XCTAssertEqual(system.coordinator.partyCapture, .followUp)
        XCTAssertTrue(system.router.commands.isEmpty)
        system.speech.emitWake("следующая песня", final: true)
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.router.commands.filter { if case .next = $0 { return true }; return false }.count, 1)
        XCTAssertFalse(system.speech.wakeRunning)
        system.coordinator.setParty(enabled: true, foreground: false, module: .dictation)
        XCTAssertFalse(system.speech.wakeRunning)
        XCTAssertEqual(system.coordinator.partyCapture, .suspended)
    }

    func testSplitNameRollsBackWithoutExecuting() async {
        let system = makeSystem(phrases: [])
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        defer { system.coordinator.setParty(enabled: false, foreground: true, module: .dictation) }
        await waitUntil { system.coordinator.partyCapture == .wakeReady }
        system.speech.emitWake("Плюс ик", final: false)
        await waitUntil { !system.router.duckTurns.isEmpty }
        system.speech.emitWake("Плюс ик, следующий трек", final: true)
        XCTAssertEqual(system.router.duckEnds, [true])
        XCTAssertEqual(system.coordinator.healthSnapshot.rejections["split-name-unconfirmed"], 1)
        XCTAssertTrue(system.router.commands.isEmpty)
    }

    func testFailedWakeStartupLeavesManualVoiceAvailable() async {
        let system = makeSystem(phrases: [""])
        system.speech.wakeError = .audioEngine
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        await waitUntil { system.coordinator.partyCapture == .failed }
        XCTAssertFalse(system.speech.wakeRunning)
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        XCTAssertTrue(system.speech.isRunning)
        system.coordinator.setParty(enabled: false, foreground: true, module: .dictation)
        XCTAssertFalse(system.speech.isRunning)
    }

    func testPartialNameStartsOneDuckingTurnAndRevisedFinalRestoresIt() async {
        let system = makeSystem(phrases: [], policy: .silentSuccess)
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        defer { system.coordinator.setParty(enabled: false, foreground: true, module: .dictation) }
        await waitUntil { system.coordinator.partyCapture == .wakeReady }
        system.speech.emitWake("Плюсик, следующая", final: false)
        system.speech.emitWake("следующая", final: false)
        system.speech.emitWake("Плюсик, следующая песня", final: false)
        await waitUntil { system.router.duckTurns.count == 1 }
        XCTAssertEqual(system.coordinator.state, .listening)
        XCTAssertTrue(system.speech.wakeRunning)
        XCTAssertTrue(system.router.commands.isEmpty)
        system.speech.emitWake("Мы обсуждали следующую песню", final: true)
        XCTAssertEqual(system.router.duckFinishes.count, 1)
        XCTAssertEqual(system.coordinator.state, .idle)
        XCTAssertTrue(system.router.commands.isEmpty)

        system.speech.emitWake("Плюсик", final: false)
        system.speech.emitWake("Плюсик, следующая песня", final: true)
        system.speech.emitWake("Плюсик, следующая песня", final: true)
        await waitUntil { system.coordinator.state == .idle }
        XCTAssertEqual(count(system.router.commands) { if case .next = $0 { return true }; return false }, 1)
        XCTAssertEqual(system.router.duckTurns.count, 2)
        XCTAssertEqual(system.router.duckFinishes.count, 2)
    }

    func testFreeFormQuizOpeningsReachSetupLocallyEvenWithAModelAttached() async throws {
        struct QuizKey: AIKeyStorage {
            func read() throws -> String? { "fixture-only" }
            func replace(_ key: String) throws {}
            func remove() throws {}
        }
        var requests = 0
        let suite = "test.voice.quiz." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AISettings(keys: QuizKey(), defaults: defaults, transport: { request in
            requests += 1
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": #"{"kind":"answer","text":"ответ"}"#]]]])
            return (data, try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        settings.model = "vendor/test"
        settings.enabled = true
        // The exact free-form openings from the task must open quiz setup locally.
        for phrase in ["Давай сыграем в викторину", "Хочу поиграть в викторину", "Открой викторину"] {
            let system = makeSystem(phrases: [phrase])
            system.coordinator.attachAI(settings)
            // Mirror the production handler: open setup, never start the game.
            system.coordinator.entertainmentCommand = { text, _ in
                guard EntertainmentEngine.requestedGame(VoiceIntentParser.normalize(text)) == .quiz else { return nil }
                return "Открываю викторину. Нажми Начать игру."
            }
            system.coordinator.start()
            await waitUntil { system.coordinator.isCapturing }
            system.speech.deliverFinal()
            await waitUntil { system.coordinator.state == .speaking }
            XCTAssertEqual(system.coordinator.answer, "Открываю викторину. Нажми Начать игру.", phrase)
            XCTAssertTrue(system.router.commands.isEmpty, phrase)
            system.synthesis.finishNow()
        }
        XCTAssertEqual(requests, 0, "a free-form quiz opening must never call the model")
    }

    func testAmbiguousRequestOpensOneClarifyingQuestionThroughTheModel() async throws {
        struct ClarifyKey: AIKeyStorage {
            func read() throws -> String? { "fixture-only" }
            func replace(_ key: String) throws {}
            func remove() throws {}
        }
        var messages: [[[String: String]]] = []
        let suite = "test.voice.clarify." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AISettings(keys: ClarifyKey(), defaults: defaults, transport: { request in
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            messages.append(try XCTUnwrap(json["messages"] as? [[String: String]]))
            let outcome = #"{"kind":"clarify","text":"Уточни, какую песню включить?"}"#
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": outcome]]]])
            return (data, try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        settings.model = "vendor/test"
        settings.enabled = true
        // A phrase mixing two distinct commands is the ambiguous case: the
        // router hands it to the model, which must ask one question, not act.
        XCTAssertEqual(IntentRouter.route("Включи музыку и поставь на паузу"), .model(.unclearIntent))
        let system = makeSystem(phrases: ["Включи музыку и поставь на паузу"])
        system.coordinator.attachAI(settings)
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        // Exactly one short clarifying question, and no action taken.
        XCTAssertEqual(system.coordinator.answer, "Уточни, какую песню включить?")
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(system.router.commands.isEmpty)
        system.synthesis.finishNow()
    }

    func testFollowUpAcceptsShortContextAndRejectsUnaddressedConversation() {
        XCTAssertTrue(VoiceSessionCoordinator.isAddressedFollowUp("А ещё?"))
        XCTAssertTrue(VoiceSessionCoordinator.isAddressedFollowUp("Почему?"))
        XCTAssertTrue(VoiceSessionCoordinator.isAddressedFollowUp("Да", expectsShortReply: true))
        // The exact follow-ups from the task keep the BMW topic.
        XCTAssertTrue(VoiceSessionCoordinator.isAddressedFollowUp("А какая у них самая быстрая?"))
        XCTAssertTrue(VoiceSessionCoordinator.isAddressedFollowUp("А кто у неё конкуренты?"))
        XCTAssertFalse(VoiceSessionCoordinator.isAddressedFollowUp("Да"))
        XCTAssertFalse(VoiceSessionCoordinator.isAddressedFollowUp("Мы обсуждали, какая песня играет"))
        XCTAssertFalse(VoiceSessionCoordinator.isAddressedFollowUp("Он сказал «следующая песня»"))
    }

    func testPartyUsesRouterOnlyForAddressedComplexTurnsAndSendsFollowUpContext() async throws {
        struct FixtureKey: AIKeyStorage {
            func read() throws -> String? { "fixture-only" }
            func replace(_ key: String) throws {}
            func remove() throws {}
        }
        let name = "plusone.tests.voice.ai." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var requests: [[[String: String]]] = []
        let settings = AISettings(keys: FixtureKey(), defaults: defaults, transport: { request in
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            requests.append(try XCTUnwrap(json["messages"] as? [[String: String]]))
            let outcome = #"{"kind":"answer","text":"Реплика из теста"}"#
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": outcome]]]])
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                                                       httpVersion: nil, headerFields: nil))
            return (data, response)
        })
        settings.model = "vendor/test"
        settings.enabled = true
        let system = makeSystem(phrases: [], policy: .silentSuccess)
        system.coordinator.attachAI(settings)
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        defer { system.coordinator.setParty(enabled: false, foreground: true, module: .dictation) }
        await waitUntil { system.coordinator.partyCapture == .wakeReady }
        system.speech.emitWake("Давайте расскажем шутку", final: true)
        system.speech.emitWake("Плюсик, следующая песня", final: true)
        await waitUntil { system.coordinator.partyCapture == .followUp }
        let firstDialog = system.coordinator.diagnostics.conversationID
        for phrase in ["Нет, дальше", "Ещё дальше", "Следующая песня", "Следующий трек"] {
            system.speech.emitWake(phrase, final: true)
            await waitUntil { system.coordinator.partyCapture == .followUp }
            XCTAssertEqual(system.coordinator.diagnostics.conversationID, firstDialog)
        }
        XCTAssertEqual(count(system.router.commands) { if case .next = $0 { return true }; return false }, 5)
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(system.synthesis.spoken.isEmpty)

        system.speech.emitWake("Плюсик, расскажи шутку", final: true)
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(system.speech.wakeRunning)
        system.speech.emitWake("Плюсик, расскажи шутку", final: true)
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.partyCapture == .followUp }
        XCTAssertEqual(requests.count, 1)
        system.speech.emitWake("А что дальше?", final: true)
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.filter { $0["role"] == "assistant" }.map { $0["content"] ?? "" },
                       ["Реплика из теста"])
        XCTAssertEqual(settings.sessionUsage.requests, 2)
        let dialog = system.coordinator.diagnostics.conversationID
        for (index, followUp) in ["А ещё один", "Почему?", "А что ты думаешь об этом", "Расскажи подробнее"].enumerated() {
            system.synthesis.finishNow()
            await waitUntil { system.coordinator.partyCapture == .followUp }
            // P0-2: inside the bounded post-answer window a substantial reply is
            // now accepted without the name, so only *insubstantial* noise stays
            // ignored. The window must still reject a lone filler word.
            system.speech.emitWake("Эм", final: true)
            XCTAssertEqual(requests.count, index + 2)
            system.speech.emitWake(followUp, final: true)
            await waitUntil { system.coordinator.state == .speaking }
            XCTAssertEqual(requests.count, index + 3)
            XCTAssertEqual(system.coordinator.diagnostics.conversationID, dialog)
        }
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.partyCapture == .followUp }
        system.speech.emitWake("Всё, спасибо", final: true)
        await waitUntil { system.coordinator.partyCapture == .wakeReady }
        XCTAssertEqual(requests.count, 6)
    }

    func testFinalWakeRecoveryRequiresSameAudioAndExactLocalAction() {
        let partial = WakeSegment(text: "Плюсик, следующая песня", final: false, start: 1, end: 2)
        XCTAssertTrue(VoiceSessionCoordinator.recoverFinal(.init(text: "Следующая песня", final: true, start: 1.05, end: 2.1), from: partial))
        XCTAssertFalse(VoiceSessionCoordinator.recoverFinal(.init(text: "Следующая песня", final: false, start: 1, end: 2), from: partial))
        XCTAssertFalse(VoiceSessionCoordinator.recoverFinal(.init(text: "Следующая песня", final: true, start: 3, end: 4), from: partial))
        XCTAssertFalse(VoiceSessionCoordinator.recoverFinal(.init(text: "Мы обсуждали следующую песню", final: true, start: 1, end: 2), from: partial))
        let cloud = WakeSegment(text: "Плюсик, расскажи шутку", final: false, start: 1, end: 2)
        XCTAssertFalse(VoiceSessionCoordinator.recoverFinal(.init(text: "Расскажи шутку", final: true, start: 1, end: 2), from: cloud))
    }

    func testLegacyGainIsRetiredAndSystemVolumeRequestsRemainLocal() throws {
        let name = "plusone.tests.oldgain." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(0, forKey: "plusone.music.baseGain")
        defaults.set(35, forKey: "plusone.music.lastAudibleGain")
        defaults.set(15, forKey: "plusone.voice.followUpSeconds")
        LegacyMusicGain.remove(from: defaults)
        XCTAssertNil(defaults.object(forKey: "plusone.music.baseGain"))
        XCTAssertNil(defaults.object(forKey: "plusone.music.lastAudibleGain"))
        XCTAssertEqual(defaults.integer(forKey: "plusone.voice.followUpSeconds"), 15)
        XCTAssertTrue(LegacyMusicGain.requestsSystemVolume("Громче"))
        XCTAssertTrue(LegacyMusicGain.requestsSystemVolume("Громкость 50 процентов"))
        XCTAssertFalse(LegacyMusicGain.requestsSystemVolume("Он сказал громче"))
    }

    func testSynthesisProtectionScalesWithLength() {
        XCTAssertEqual(VoiceSessionCoordinator.synthesisDeadline(for: "Привет"), 12)
        XCTAssertGreaterThan(VoiceSessionCoordinator.synthesisDeadline(for: String(repeating: "слово ", count: 60)), 30)
        XCTAssertEqual(VoiceSessionCoordinator.synthesisDeadline(for: String(repeating: "а", count: 2000)), 90)
    }

    func testDiagnosticsNameTheEngineThatActuallySpoke() async {
        let system = makeSystem(phrases: ["привет"])
        // Before a turn the health report has no engine yet: the settings label
        // must stay hidden rather than guess.
        XCTAssertNil(system.coordinator.healthSnapshot.ttsEngine)
        XCTAssertNil(system.coordinator.activeVoiceLabel)
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        // The mock names itself, so a local voice label can never be shown when
        // the Apple system voice (or a test double) really spoke.
        XCTAssertEqual(system.coordinator.healthSnapshot.ttsEngine, "mock")
        XCTAssertEqual(system.coordinator.activeVoiceLabel, "mock · ru-RU/mock")
        system.synthesis.finishNow()
    }

    func testGameQuestionOpensOneCaptureAndCancellationRejectsOldFinal() async throws {
        let system = makeSystem(phrases: ["первый"])
        system.coordinator.setParty(enabled: false, foreground: true, module: .none)
        let first = EntertainmentEngine.Question(session: UUID(), turn: 0, id: "fixture")
        system.coordinator.currentGameQuestion = { first }
        var accepted = 0
        system.coordinator.entertainmentCommand = { _, question in
            if question == first { accepted += 1 }
            return "Верно."
        }
        system.coordinator.presentGameSpeech("Вопрос", question: first)
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertFalse(system.speech.diagnostics.recognitionTaskActive)
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.waitingForGameAnswer && system.speech.diagnostics.recognitionTaskActive }
        let stale = try XCTUnwrap(system.speech.sessionID)
        system.coordinator.stopGameSpeech()
        system.speech.forceFinal("первый", sessionID: stale)
        XCTAssertEqual(accepted, 0)
        system.coordinator.presentGameSpeech("Повтор вопроса", question: first)
        await waitUntil { system.coordinator.state == .speaking }
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.waitingForGameAnswer && system.speech.diagnostics.recognitionTaskActive }
        system.speech.deliverFinal()
        await waitUntil { accepted == 1 }
        XCTAssertEqual(accepted, 1)
        XCTAssertTrue(system.router.commands.isEmpty)
        system.coordinator.cancel()
    }

    func testNamedOrdinalUsesExistingPartyClarification() async throws {
        let system = makeSystem(phrases: [], policy: .silentSuccess)
        let first = CatalogTrack(albumID: 1, trackID: 1, title: "First", artist: "Artist")
        let second = CatalogTrack(albumID: 2, trackID: 2, title: "Second", artist: "Artist")
        system.router.resolution = .choices([first, second])
        system.coordinator.setParty(enabled: true, foreground: true, module: .dictation)
        defer { system.coordinator.setParty(enabled: false, foreground: true, module: .dictation) }
        await waitUntil { system.coordinator.partyCapture == .wakeReady }
        system.speech.emitWake("Плюсик, поставь песню", final: true)
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertTrue(system.coordinator.answer.contains("несколько вариантов"))
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.partyCapture == .followUp }
        let expected = try XCTUnwrap(second.reference)
        system.speech.emitWake("Плюсик, второй", final: true)
        await waitUntil { system.router.commands.contains { if case let .playReference(value) = $0 { return value == expected }; return false } }
        XCTAssertEqual(system.router.commands.filter { if case let .playReference(value) = $0 { return value == expected }; return false }.count, 1)
    }

    func testPersistentSessionRespectsFailedPreparationAndInterruptions() async {
        let system = makeSystem(phrases: ["что сейчас играет"])
        system.session.preparationError = .captureRouteMismatch
        system.coordinator.prepareMusicAudio()
        XCTAssertFalse(system.session.ownsMusicSession)
        XCTAssertTrue(system.coordinator.report.contains("prepare-music-error"))
        system.session.preparationError = nil
        system.coordinator.prepareMusicAudio()
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.coordinator.handleInterruption(reason: "system-interruption")
        XCTAssertFalse(system.speech.diagnostics.tapInstalled)
        XCTAssertEqual(system.session.restored, 0)
        XCTAssertEqual(system.session.invalidationReasons, ["system-interruption"])
        system.coordinator.endMusicAudio(reason: "background-idle")
        XCTAssertEqual(system.session.endReasons, ["background-idle"])
        system.coordinator.prepareMusicAudio()
        XCTAssertEqual(system.session.preparationCount, 2)
        XCTAssertEqual(system.speech.startCount, 1)
    }

    func testRecoveryDistinguishesTemporaryAndFinalOwnershipFailures() {
        let song = SongKey(title: "Fixture", artist: "Artist", durationSeconds: 120)
        let target = VoicePlaybackEvidence(song: song, generation: 3, mediaIdentity: 2, transport: 4)
        var current = target
        func check(owns: Bool = true, voice: Bool = false, active: Bool = true, ended: Bool = false,
                   pending: Bool = false, busy: Bool = false) -> VoiceRecoveryOwnership {
            VoiceRecoveryOwnership.check(target: target, current: current, ownsRecovery: owns, voiceBusy: voice,
                appActive: active, ended: ended, queuePending: pending, playerBusy: busy)
        }
        XCTAssertEqual(check(), .ready)
        XCTAssertEqual(check(owns: false), .staleRecovery)
        XCTAssertEqual(check(voice: true), .newVoiceTurn)
        XCTAssertEqual(check(active: false), .appInactive)
        XCTAssertEqual(check(ended: true), .trackEnded)
        XCTAssertEqual(check(pending: true), .queueNavigationPending)
        XCTAssertTrue(check(busy: true).maySettle)
        XCTAssertEqual(check(busy: true), .playerBusy)
        current.mediaIdentity = nil
        XCTAssertEqual(check(), .temporaryUncertainty)
        current.mediaIdentity = 5
        XCTAssertEqual(check(), .mediaIdentityChanged)
        current.generation += 1
        XCTAssertEqual(check(), .sourceChanged)
        current.transport += 1
        XCTAssertEqual(check(), .transportChanged)
        current.userPaused = true
        XCTAssertEqual(check(), .explicitUserPause)
    }

    func testAmbiguousTitleSelectsOneRecordInTheSameTurn() async {
        let system = makeSystem(phrases: ["ставь баста сансара", "вторую"])
        let a = CatalogTrack(albumID: 9, trackID: 10, title: "Сансара", artist: "Баста")
        let b = CatalogTrack(albumID: 9, trackID: 11, title: "Сансара (Live)", artist: "Баста")
        system.router.resolution = .choices([a, b])
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        XCTAssertTrue(system.coordinator.answer.contains("Назови номер"))
        system.synthesis.finishNow()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.router.commands.compactMap {
            if case let .playReference(track) = $0 { return track }
            return nil
        }, [b.reference].compactMap { $0 })
        system.synthesis.finishNow()
        XCTAssertEqual(system.router.duckEnds, [true])
    }

    func testUnusableCaptureRouteDoesNotOpenMicrophone() async {
        let system = makeSystem(phrases: ["пауза"])
        system.session.captureRouteError = .captureRouteMismatch
        system.coordinator.start()
        await waitUntil { system.coordinator.answer == VoiceLines.routeUnavailable }
        XCTAssertEqual(system.speech.startCount, 0)
        XCTAssertTrue(system.router.commands.isEmpty)
        XCTAssertEqual(system.router.duckEnds, [true])
    }

    func testOverallTimeoutClosesCaptureAndReleasesOnce() async {
        let system = makeSystem(phrases: [""], endpoint: VoiceEndpoint(interactionLimit: 0.3))
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        await waitUntil { system.coordinator.answer == "Время голосового хода истекло." }
        XCTAssertFalse(system.speech.isRunning)
        XCTAssertTrue(system.router.commands.isEmpty)
        XCTAssertEqual(system.router.duckEnds, [true])
    }

    func testPendingCommandWaitsForConfirmationAndReportsRefusal() async {
        let system = makeSystem(phrases: ["следующий трек"])
        system.router.result = .pending
        system.router.confirmation = .pending
        system.coordinator.start()
        await waitUntil { system.coordinator.isCapturing }
        system.speech.deliverFinal()
        XCTAssertEqual(system.coordinator.diagnostics.commandOutcome, "pending")
        XCTAssertTrue(system.synthesis.spoken.isEmpty)
        system.router.confirmation = .failed
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.coordinator.diagnostics.commandOutcome, "failed")
        XCTAssertNotEqual(system.coordinator.answer, VoiceLines.next)
        XCTAssertEqual(system.router.abandoned.count, 1)
        system.synthesis.finishNow()
        XCTAssertEqual(system.router.duckEnds, [true])
    }

    func testRecordingFailureAndRestoreFailureDoNotResumeMusic() async {
        let system = makeSystem(phrases: ["пауза"])
        system.speech.startError = .audioEngine
        system.session.allowsRestore = false
        system.coordinator.start()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertFalse(system.speech.diagnostics.engineRunning)
        system.synthesis.finishNow()
        XCTAssertEqual(system.coordinator.diagnostics.restoreError, "fixture-restore-failure")
        XCTAssertEqual(system.router.duckEnds, [false])
    }

    func testBackgroundAndDisconnectedRouteAbortWithoutResuming() async {
        for reason in ["background", "bluetooth"] {
            let system = makeSystem(phrases: ["пауза"])
            system.coordinator.start()
            await waitUntil { system.coordinator.isCapturing }
            if reason == "background" { system.coordinator.handleInterruption(reason: reason) }
            else { system.coordinator.recordRouteChange("old-device", abort: true) }
            XCTAssertFalse(system.speech.diagnostics.engineRunning)
            XCTAssertEqual(system.coordinator.state, .idle)
            XCTAssertEqual(system.router.duckEnds, [false])
        }
    }

    func testPauseIntentYieldsExactlyOneTypedCommand() async {
        // Voice reuses the typed controller; it never issues raw JavaScript or
        // a second search engine. A pause intent yields exactly one typed pause.
        let system = makeSystem(phrases: ["пауза"])
        system.coordinator.start()
        await waitUntil { system.coordinator.isRecognizing }
        system.speech.deliverFinal()
        await waitUntil { system.coordinator.state == .speaking }
        XCTAssertEqual(system.router.commands.count, 1)
        XCTAssertEqual(count(system.router.commands) { if case .pause = $0 { return true }; return false }, 1)
        system.synthesis.finishNow()
    }
}
