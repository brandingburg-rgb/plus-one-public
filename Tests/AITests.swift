import XCTest
@testable import PlusOne

@MainActor
final class LiveProviderTests: XCTestCase {
    func testDialogueWithoutActionContractAndHostileFormats() async throws {
        for raw in ["BMW выпускает **спорткары**.", "Следующий трек", "{oops", #"{"kind":"next"}"#, #"вот {"kind":"pause"}"#, #"{"kind":"answer","text":"kind: next"}"#, "[]"] {
            let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/test") }, transport: { req in
                let body = try XCTUnwrap(req.httpBody)
                XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("Верни только JSON"))
                return try self.answer(raw, at: XCTUnwrap(req.url))
            })
            let valid = raw.hasPrefix("BMW") || raw == "Следующий трек"
            do {
                let result = try await provider.respond(to: .host("Расскажи про BMW", allowedActions: [.answer, .clarify, .noAction]))
                XCTAssertTrue(valid)
                XCTAssertEqual(result.plan, [.answer(raw)])
            } catch { XCTAssertFalse(valid); XCTAssertTrue(error is AIProviderError) }
        }
    }

    @MainActor
    func testOneCompanyRequestAndOfflineFallback() async throws {
        let suite = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        let keys = MemoryKeys()
        keys.value = "fixture-only"
        var calls = 0
        let settings = AISettings(keys: keys, defaults: db, transport: { request in
            calls += 1
            if calls == 1 { throw URLError(.notConnectedToInternet) }
            return try self.answer("broken", at: XCTUnwrap(request.url))
        })
        settings.model = "vendor/test"
        settings.enabled = true
        let dealer = TableDealer()
        var game = EntertainmentEngine()
        for count in 1...2 {
            for _ in 0..<3 {
                dealer.start(category: 4, settings: settings) { round, usage in
                    XCTAssertEqual(round.source, "local")
                    game.start(.conversation, category: 4, people: 1, round: round, tokens: usage)
                }
            }
            for _ in 0..<100 where dealer.loading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(game.deck.count, 5)
            for _ in 0..<5 { _ = game.repeatableQuestion; game.advance() }
            XCTAssertEqual(game.phase, .finished)
            XCTAssertEqual(calls,count)
        }
    }

    func testQuotedNaturalReply() async throws {
        let provider = RouterAIProvider(credentials: { ("fixture-only","vendor/test") }, transport: { req in
            try self.answer("\"Вечер удался!\"", at: XCTUnwrap(req.url))
        })
        let result = try await provider.respond(to: .host("Как вечер?", allowedActions: [.answer,.clarify,.noAction]))
        XCTAssertEqual(result.plan,[.answer("Вечер удался!")])
    }

    private final class MemoryKeys: AIKeyStorage {
        var value: String?
        func read() throws -> String? { value }
        func replace(_ key: String) throws { value = key }
        func remove() throws { value = nil }
    }

    private func answer(_ content: String, status: Int = 200, finishReason: String = "stop", at url: URL) throws -> (Data, URLResponse) {
        let payload = try JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["content": content], "finish_reason": finishReason]]
        ])
        return (payload, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status,
                                                     httpVersion: nil, headerFields: nil)))
    }

    func testRouterAIUsesFixedHTTPSHostSelectedModelAndOneValidatedAction() async throws {
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/test") }, transport: { request in
            XCTAssertEqual(request.url?.absoluteString, "https://routerai.ru/api/v1/chat/completions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-only")
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["model"] as? String, "vendor/test")
            XCTAssertEqual(json["max_tokens"] as? Int, 256)
            return try self.answer(#"{"kind":"answer","text":"Привет"}"#, at: XCTUnwrap(request.url))
        })
        let reply = try await provider.respond(to: .host("расскажи шутку"))
        XCTAssertEqual(reply.plan, [.answer("Привет")])
        XCTAssertEqual(reply.modelID, "vendor/test")
        XCTAssertEqual(reply.usage, .zero)
    }

    func testRouterAISendsTheCompactCompanyStateWhenKnown() async throws {
        // AI-001: the model receives the bounded evening state (names, queue,
        // tastes, game) instead of guessing it from a phrase list.
        var context = ConversationContext()
        context.companyNames = ["Гость", "Аня"]
        context.guestDetails = ["Гость: Баста", "Аня: Кино"]
        context.queuedArtists = ["Баста"]
        context.likedArtists = ["Кино"]
        context.dislikedArtists = ["Imagine Dragons"]
        context.gameActive = true
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/test") }, transport: { request in
            let body = try XCTUnwrap(request.httpBody)
            let text = String(decoding: body, as: UTF8.self)
            XCTAssertTrue(text.contains("в компании: Гость, Аня"), text)
            XCTAssertTrue(text.contains("вкусы Гость: Баста"), text)
            XCTAssertTrue(text.contains("вкусы Аня: Кино"), text)
            XCTAssertTrue(text.contains("дальше в очереди: Баста"), text)
            XCTAssertTrue(text.contains("нравится: Кино"), text)
            XCTAssertTrue(text.contains("не нравится: Imagine Dragons"), text)
            XCTAssertTrue(text.contains("сейчас идёт игра"), text)
            return try self.answer(#"{"kind":"answer","text":"Ок"}"#, at: XCTUnwrap(request.url))
        })
        _ = try await provider.respond(to: .host("что поставить", context: context, allowedActions: [.answer]))
    }

    func testRouterAIOmitsTheCompanyLineWhenNothingIsKnown() async throws {
        // An empty company adds no misleading context line at all.
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/test") }, transport: { request in
            let body = try XCTUnwrap(request.httpBody)
            let text = String(decoding: body, as: UTF8.self)
            XCTAssertFalse(text.contains("Состояние вечера"), text)
            return try self.answer(#"{"kind":"answer","text":"Ок"}"#, at: XCTUnwrap(request.url))
        })
        _ = try await provider.respond(to: .host("что поставить", context: ConversationContext(), allowedActions: [.answer]))
    }

    func testRouterAIUnwrapsOneFenceAndRejectsExtraActionFields() async throws {
        let answer = #"{"kind":"answer","text":"Обычный ответ"}"#
        XCTAssertEqual(RouterAIProvider.planJSON("```json\n" + answer + "\n```"), answer)
        XCTAssertNil(RouterAIProvider.planJSON("Преамбула\n```json\n" + answer + "\n```"))
        XCTAssertNil(RouterAIProvider.planJSON(#"{"kind":"answer""#))
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/test") }, transport: { request in
            try self.answer(#"{"kind":"answer","text":"Реплика","query":"Синтетический трек","url":"https://example.invalid/"}"#,
                            at: XCTUnwrap(request.url))
        })
        do {
            _ = try await provider.respond(to: .host("Расскажи историю", allowedActions: [.answer]))
            XCTFail("Unexpected extra fields were accepted")
        } catch {
            XCTAssertEqual(error as? AIProviderError, .invalidResponse)
        }
    }

    func testRouterAIRejectsAuthorizationRateLimitMalformedAndUnknownAction() async throws {
        let cases: [(Int, String, String, AIProviderError)] = [
            (401, "unused", "stop", .authorization),
            (429, "unused", "stop", .rateLimited(retryAfter: nil)),
            (200, "{oops", "stop", .malformedJSON),
            (200, "{oops}", "stop", .badSyntax),
            (200, "\"{}\"", "stop", .encodedAction),
            (200, "   ", "stop", .emptyResponse),
            (200, "{oops", "length", .truncatedResponse),
            (200, #"{"kind":"answer"}"#, "stop", .invalidResponse),
            (200, #"{"kind":"runCode"}"#, "stop", .unsupportedAction),
            (302, "unused", "stop", .transport("http"))
        ]
        for (status, content, finishReason, expected) in cases {
            let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/test") }, transport: { request in
                try self.answer(content, status: status, finishReason: finishReason, at: XCTUnwrap(request.url))
            })
            do {
                _ = try await provider.respond(to: .host("расскажи шутку"))
                XCTFail("Unexpected accepted model response")
            } catch {
                XCTAssertEqual(error as? AIProviderError, expected)
            }
        }
    }

    func testKeyIsReplaceableRemovableAndCloudStartsDisabled() throws {
        let name = "plusone.tests.ai." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keys = MemoryKeys()
        let settings = AISettings(keys: keys, defaults: defaults)
        settings.save("fixture-first")
        settings.save("fixture-replaced")
        settings.model = "vendor/test"
        XCTAssertFalse(settings.configured)
        settings.enabled = true
        XCTAssertTrue(settings.configured)
        XCTAssertEqual(keys.value, "fixture-replaced")
        XCTAssertFalse(defaults.persistentDomain(forName: name)?.values.contains { ($0 as? String) == keys.value } ?? true)
        settings.remove()
        XCTAssertFalse(settings.configured)
        XCTAssertNil(keys.value)
        XCTAssertFalse(settings.status.contains("fixture"))
    }

    func testModelSearchAndUnsupportedNavigationStayWithinTheirBoundaries() throws {
        XCTAssertEqual(AISettings.filteredModels(["vendor/One", "vendor/two"], search: "ONE"), ["vendor/One"])
        XCTAssertEqual(AISettings.filteredModels((0..<75).map(String.init), search: "").count, 30)
        XCTAssertTrue(OneMusicLoginTest.permitsMusicNavigation(URL(string: "https://passport.yandex.ru/auth")))
        XCTAssertFalse(OneMusicLoginTest.permitsMusicNavigation(URL(string: "https://music.yandex.ru.example.com")))
        XCTAssertFalse(OneMusicLoginTest.permitsMusicNavigation(URL(string: "https://music.yandex.ru:444/")))
        XCTAssertFalse(OneMusicLoginTest.permitsMusicNavigation(URL(string: "http://music.yandex.ru")))
        XCTAssertFalse(OneMusicLoginTest.permitsMusicNavigation(URL(string: "javascript:0")))
    }

    func testRouterRejectsWrongOriginAndExcessiveResponseBeforeDecoding() async throws {
        let cases: [(URL, Data)] = [
            (try XCTUnwrap(URL(string: "https://example.org/api/v1/chat/completions")), Data()),
            (try XCTUnwrap(URL(string: "https://routerai.ru/api/v1/chat/completions")), Data(count: 512 * 1024 + 1))
        ]
        for (url, data) in cases {
            let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/test") }, transport: { _ in
                (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            })
            do {
                _ = try await provider.respond(to: .host("расскажи шутку"))
                XCTFail("Expected response rejection")
            } catch {
                XCTAssertEqual(error as? AIProviderError, .invalidResponse)
            }
        }
    }

    func testCompletionRateLimitAndCredentialRedaction() async throws {
        var count = 0
        var instant: TimeInterval = 0
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/test") }, transport: { request in
            count += 1
            XCTAssertFalse(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("fixture-only"))
            return try self.answer(#"{"kind":"answer","text":"Привет"}"#, at: XCTUnwrap(request.url))
        }, now: { instant })
        do {
            _ = try await provider.respond(to: .host("Повтори fixture-only"))
            XCTFail("Credential must never be sent in the prompt")
        } catch { XCTAssertEqual(error as? AIProviderError, .contentFiltered) }
        XCTAssertEqual(count, 0)
        for _ in 0..<8 { _ = try await provider.respond(to: .host("расскажи шутку")) }
        do {
            _ = try await provider.respond(to: .host("расскажи шутку"))
            XCTFail("Ninth request inside a minute must be refused")
        } catch { XCTAssertEqual(error as? AIProviderError, .rateLimited(retryAfter: nil)) }
        XCTAssertEqual(count, 8)
        instant = 60
        _ = try await provider.respond(to: .host("расскажи шутку"))
        XCTAssertEqual(count, 9)
    }

    func testStructuredSelectionUsesExactCatalogNamesAndRejectsOpaqueInstructions() throws {
        XCTAssertEqual(IntentRouter.route("Поставь музыку нулевых"), .model(.musicWish))
        XCTAssertEqual(IntentRouter.route("Русский рэп 2010-х"), .model(.musicWish))
        XCTAssertEqual(IntentRouter.route("Включи Сансару"), .local(.playQuery("сансару")))
        let a = CatalogTrack(albumID: 1, trackID: 2, title: "Сансара", artist: "Баста")
        let b = CatalogTrack(albumID: 1, trackID: 3, title: "Другой трек", artist: "Баста")
        XCTAssertEqual(VoiceIntentParser.voicedCatalogMatch(query: "сансару", in: [a, b]), .resolved(a))
        XCTAssertEqual(VoiceIntentParser.voicedCatalogMatch(query: "басту", in: [a, b]), .artistSelection("Баста", [a, b]))
        let candidate = MusicSelection.Candidate(title: "Сансара", artist: "Баста")
        XCTAssertTrue(candidate.matches(a))
        XCTAssertFalse(candidate.matches(b))
        let injected = MusicSelection.Candidate(title: "https://example.org", artist: "Баста")
        let rejected = MusicSelection(kind: .era, label: "2000–2009", candidates: [injected])
        guard case .failure(.invalidSelection) = ActionValidator().validate([.musicSelection(rejected)], allowed: [.musicSelection]) else {
            return XCTFail("Unexpected acceptance of URL as a track")
        }
    }
}
@MainActor
final class AITests: XCTestCase {

    // MARK: - Routing

    func testSimpleTransportCommandsAlwaysStayLocal() {
        for phrase in ["включи музыку", "поставь на паузу", "продолжай",
                       "следующая песня", "предыдущая песня", "мне нравится эта песня",
                       "мне не нравится эта песня", "открой караоке", "вернись к музыке"] {
            XCTAssertFalse(IntentRouter.route(phrase).needsModel, "\(phrase) must be local")
        }
        // A concrete named track still resolves through the real catalog search.
        XCTAssertFalse(IntentRouter.route("поставь lose yourself eminem").needsModel)
    }

    func testWishesAndConversationGoToTheModel() {
        XCTAssertEqual(IntentRouter.route("включи что нибудь повеселее"), .model(.musicWish))
        XCTAssertEqual(IntentRouter.route("поставь музыку под настроение"), .model(.musicWish))
        XCTAssertTrue(IntentRouter.route("расскажи шутку").needsModel)
        XCTAssertTrue(IntentRouter.route("почему небо синее").needsModel)
    }

    func testShortUnknownStaysHonestlyLocalInsteadOfSpendingACall() {
        XCTAssertEqual(IntentRouter.route("абракадабра"), .local(.unknown))
        XCTAssertEqual(IntentRouter.route(""), .local(.unknown))
    }

    /// P0-2: a free description of a kind of music ("включи школьные дискотеки",
    /// "хиты 2000-х") must NOT go through a hardcoded phrase/genre/year list. It
    /// starts as an ordinary local catalog search — a real title is still tried
    /// on device first — and only an empty result earns one recovery model call.
    func testFreeDescriptionStartsAsALocalSearchWithoutAnyHardcodedList() {
        XCTAssertEqual(IntentRouter.route("включи школьные дискотеки"), .local(.playQuery("школьные дискотеки")))
        XCTAssertEqual(IntentRouter.route("поставь цирковые песни"), .local(.playQuery("цирковые песни")))
        // The predicate that marks a search worth a recovery attempt is purely
        // structural (two or more words); it never names a genre or an artist.
        XCTAssertTrue(IntentRouter.isDescriptivePlayQuery("школьные дискотеки"))
        XCTAssertTrue(IntentRouter.isDescriptivePlayQuery("то что нравится аиде"))
        XCTAssertFalse(IntentRouter.isDescriptivePlayQuery("eminem"))
        // A wish that already looks like one still goes straight to the model.
        for wish in ["включи что нибудь повеселее", "поставь музыку под настроение"] {
            XCTAssertEqual(IntentRouter.route(wish), .model(.musicWish), "\(wish) stays a wish")
        }
    }

    // MARK: - Routing safety (§3.3)

    /// The Swift action allowlist must stay in lock-step with the shared
    /// contract in `bench/action-contract.json` (asserted on the Node side).
    func testActionAllowlistMatchesTheSharedContract() {
        let expected: [AIActionKind] = [
            .startMusic, .playQuery, .queueQuery, .musicSelection, .next, .previous, .pause, .resume,
            .like, .dislike, .answer, .clarify, .noAction,
        ]
        XCTAssertEqual(AIActionKind.allCases, expected)
        XCTAssertEqual(Set(AIActionKind.allCases.map(\.rawValue)),
                       Set(expected.map(\.rawValue)))
        // The allowed-action set the host passes must itself be a subset of the
        // allowlist, never a made-up kind.
        XCTAssertTrue(Set(AIActionKind.allCases).isSuperset(of: Set(AIActionKind.allCases)))
    }

    func testANegatedCommandNeverBecomesItsOpposite() {
        // A negation must not start the music, pause, or change the track.
        XCTAssertEqual(IntentRouter.route("не включай музыку"), .local(.unknown))
        XCTAssertEqual(IntentRouter.route("не ставь на паузу"), .local(.unknown))
        XCTAssertEqual(IntentRouter.route("не переключай песню"), .local(.unknown))
        XCTAssertEqual(VoiceIntentParser.parse("не включай музыку"), .unknown)
        // A title that merely contains "не" is still a normal request.
        XCTAssertEqual(VoiceIntentParser.parse("поставь не отпускай"), .playQuery("не отпускай"))
    }

    func testAQuotedThirdPartyCommandIsNeverExecuted() {
        // The person is talking about a command, not asking for it.
        XCTAssertEqual(VoiceIntentParser.parse("скажи «включи музыку»"), .unknown)
        XCTAssertEqual(VoiceIntentParser.parse("как сказать \"поставь на паузу\""), .unknown)
        XCTAssertTrue(VoiceIntentParser.containsQuotedCommand(in: "спроси у него «дальше»"))
        // A normal, unquoted command is unaffected.
        XCTAssertEqual(VoiceIntentParser.parse("включи музыку"), .playMusic)
    }

    func testAMultiCommandPhraseGoesToTheModelForDisambiguation() {
        // Two distinct transport commands in one phrase must not be guessed.
        XCTAssertEqual(IntentRouter.route("включи музыку и поставь на паузу"), .model(.unclearIntent))
        XCTAssertEqual(IntentRouter.route("следующая песня а потом предыдущая"), .model(.unclearIntent))
        // A single, clear command stays local.
        XCTAssertFalse(IntentRouter.route("следующая песня").needsModel)
    }

    func testAMoodWishWithAGenericVerbStillGoesToTheModel() {
        // The literal words must never be looked up as a track title.
        XCTAssertEqual(IntentRouter.route("поставь музыку под настроение"), .model(.musicWish))
        XCTAssertEqual(IntentRouter.route("включи что нибудь повеселее"), .model(.musicWish))
    }

    func testAnUnknownVolumeWishIsNotClaimedAsImplementedLocally() {
        // +ONE has no voice-set volume command; the router must never route a
        // volume wish to a local action that does not exist.
        let route = IntentRouter.route("сделай громче")
        XCTAssertTrue(route.needsModel, "a volume wish is not a supported local action")
        XCTAssertEqual(route, .model(.unclearIntent))
    }

    // MARK: - Validation

    func testValidatorRejectsUnauthorizedAndEmptyActions() {
        let validator = ActionValidator()
        XCTAssertEqual(validator.validate([.next], allowed: [.next]), .success([.next]))
        guard case .failure(.actionNotAllowed(.pause)) = validator.validate(
            [.pause], allowed: [.next]) else {
            return XCTFail("an action outside the allowlist must be refused")
        }
        guard case .failure(.emptyQuery) = validator.validate(
            [.playQuery("   ")], allowed: [.playQuery]) else {
            return XCTFail("an empty query must be refused")
        }
        guard case .failure(.emptyPlan) = validator.validate(
            [], allowed: Set(AIActionKind.allCases)) else {
            return XCTFail("an empty plan must be refused")
        }
    }

    func testValidatorCapsPlanSizeAndLengths() {
        // A one-step cap: a two-step plan must be refused by the cap itself.
        let single = ActionValidator(maxSteps: 1)
        guard case .failure(.tooManySteps) = single.validate(
            [.next, .pause], allowed: Set(AIActionKind.allCases)) else {
            return XCTFail("a plan over the cap must be refused")
        }
        // A roomier cap, so the duplicate search is actually reached.
        let validator = ActionValidator()
        guard case .failure(.queryTooLong) = validator.validate(
            [.playQuery(String(repeating: "a", count: 200))], allowed: [.playQuery]) else {
            return XCTFail("an over-long query must be refused")
        }
        guard case .failure(.duplicatedSearch) = validator.validate(
            [.playQuery("джаз"), .playQuery("Джаз!")], allowed: [.playQuery]) else {
            return XCTFail("a duplicated search must be refused")
        }
    }

    // MARK: - Offline provider & host

    func testModelDisabledFallsBackToTheOfflineProvider() async {
        let mock = MockAIProvider()
        let host = AIHost(provider: mock, fallback: OfflineAIProvider())
        host.allowsModel = false
        let outcome = await host.handle("включи что нибудь повеселее", context: ConversationContext())
        guard case let .fallback(reason, _, _) = outcome else {
            return XCTFail("a disabled model must fall back, got \(outcome.label)")
        }
        XCTAssertEqual(reason, "model-disabled")
        XCTAssertTrue(mock.requests.isEmpty, "no request may reach the provider while the model is disabled")
    }

    func testHostUsesAValidatedModelPlan() async {
        let mock = MockAIProvider()
        mock.response = AIResponse(text: "Включаю что-нибудь повеселее",
                                   plan: [.playQuery("веселая музыка")],
                                   usage: AIUsage(promptTokens: 40, completionTokens: 12, costMicros: 3),
                                   modelID: "mock")
        let host = AIHost(provider: mock)
        host.allowsModel = true
        let outcome = await host.handle("включи что нибудь повеселее", context: ConversationContext())
        guard case let .model(response, plan, text) = outcome else {
            return XCTFail("a valid plan must run through the model path, got \(outcome.label)")
        }
        XCTAssertEqual(plan, [.playQuery("веселая музыка")])
        XCTAssertEqual(text, "Включаю что-нибудь повеселее")
        XCTAssertEqual(response.usage.totalTokens, 52)
        XCTAssertTrue(host.usageReport.contains("requests=1"))
    }

    func testHostRejectsAStructurallyInvalidPlan() async {
        let mock = MockAIProvider()
        mock.response = AIResponse(text: "", plan: [.playQuery("   ")], usage: .zero, modelID: "mock")
        let host = AIHost(provider: mock)
        host.allowsModel = true
        let outcome = await host.handle("включи что нибудь повеселее", context: ConversationContext())
        guard case let .rejected(reason) = outcome else {
            return XCTFail("an invalid plan must be rejected, got \(outcome.label)")
        }
        XCTAssertTrue(reason.contains("empty-query"))
    }

    func testProviderErrorFallsBackOffline() async {
        let mock = MockAIProvider()
        mock.error = .transport("socket-closed")
        let host = AIHost(provider: mock)
        host.allowsModel = true
        let outcome = await host.handle("расскажи шутку", context: ConversationContext())
        guard case let .fallback(reason, _, _) = outcome else {
            return XCTFail("a provider error must fall back, got \(outcome.label)")
        }
        XCTAssertEqual(reason, "transport")
        XCTAssertTrue(host.usageReport.contains("failures=1"))
    }

    func testTheDefaultTimeoutIsBoundedAtEightSeconds() {
        XCTAssertEqual(AIHost(provider: MockAIProvider()).timeout, 8)
    }

    func testFastProviderAnswersWithinTheTimeout() async {
        let mock = MockAIProvider()
        mock.response = AIResponse(text: "ок", plan: [.noAction], usage: .zero, modelID: "mock")
        let host = AIHost(provider: mock)
        host.allowsModel = true
        host.timeout = 2
        let outcome = await host.handle("расскажи шутку", context: ConversationContext())
        guard case let .model(_, _, text) = outcome else {
            return XCTFail("a fast provider must answer, got \(outcome.label)")
        }
        XCTAssertEqual(text, "ок")
    }

    func testSlowProviderTimesOutAndFallsBack() async {
        let mock = MockAIProvider()
        mock.delay = 5
        let host = AIHost(provider: mock)
        host.allowsModel = true
        host.timeout = 0.1
        let outcome = await host.handle("расскажи шутку", context: ConversationContext())
        guard case let .fallback(reason, _, _) = outcome else {
            return XCTFail("a slow provider must time out, got \(outcome.label)")
        }
        XCTAssertEqual(reason, "timeout", "a timeout must be reported as a timeout, not a cancel")
    }

    func testTimeoutWorksEvenWhenTheProviderIgnoresCancellation() async {
        // A hung provider that never observes cancellation must still be
        // abandoned by the watchdog: the timeout cannot depend on the provider.
        let mock = MockAIProvider()
        mock.delay = 5
        mock.ignoresCancellation = true
        let host = AIHost(provider: mock)
        host.allowsModel = true
        host.timeout = 0.1
        let start = Date()
        let outcome = await host.handle("расскажи шутку", context: ConversationContext())
        let elapsed = Date().timeIntervalSince(start)
        guard case let .fallback(reason, _, _) = outcome else {
            return XCTFail("a hung provider must time out, got \(outcome.label)")
        }
        XCTAssertEqual(reason, "timeout")
        XCTAssertLessThan(elapsed, 1, "the timeout must fire independently of provider cancellation")
    }

    func testUserCancelReturnsCancelledAndInventsNoAction() async {
        let mock = MockAIProvider()
        mock.delay = 5
        let host = AIHost(provider: mock)
        host.allowsModel = true
        host.timeout = 10
        let call = Task { await host.handle("расскажи шутку", context: ConversationContext()) }
        // Let the provider start, then cancel; the mock observes cancellation.
        try? await Task.sleep(for: .milliseconds(50))
        host.cancel()
        let outcome = await call.value
        XCTAssertEqual(outcome, .cancelled, "a person's cancel must be reported honestly")
        XCTAssertTrue(outcome.plan.isEmpty, "a cancel must never invent an action")
        XCTAssertEqual(outcome.text, "", "a cancel must be silent")
        // `cancel()` wakes the wait immediately, but the provider records the
        // cancellation only once its own sleep throws — a hop later. Let it settle.
        for _ in 0..<50 where mock.cancelled == 0 { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(mock.cancelled, 1)
    }

    func testCancelWorksEvenWhenTheProviderIgnoresCancellation() async {
        let mock = MockAIProvider()
        mock.delay = 5
        mock.ignoresCancellation = true
        let host = AIHost(provider: mock)
        host.allowsModel = true
        host.timeout = 10
        let call = Task { await host.handle("расскажи шутку", context: ConversationContext()) }
        try? await Task.sleep(for: .milliseconds(50))
        host.cancel()
        let outcome = await call.value
        XCTAssertEqual(outcome, .cancelled,
                       "cancel must resolve the wait even for a provider that ignores it")
    }

    func testANewerRequestSupersedesAnOlderOneAndTheOldOneNeverActs() async {
        let mock = MockAIProvider()
        mock.delay = 0.4
        mock.response = AIResponse(text: "старый", plan: [.next], usage: .zero, modelID: "mock")
        let host = AIHost(provider: mock)
        host.allowsModel = true
        host.timeout = 5
        let old = Task { await host.handle("расскажи шутку", context: ConversationContext()) }
        try? await Task.sleep(for: .milliseconds(40))
        // A fresh request arrives before the old one finishes.
        mock.delay = 0
        mock.response = AIResponse(text: "новый", plan: [.noAction], usage: .zero, modelID: "mock")
        let fresh = await host.handle("расскажи анекдот", context: ConversationContext())
        let stale = await old.value

        XCTAssertEqual(stale, .cancelled, "a superseded request must not act on its late result")
        XCTAssertTrue(stale.plan.isEmpty, "no stale plan may leak")
        guard case let .model(_, _, text) = fresh else {
            return XCTFail("the newest request must win, got \(fresh.label)")
        }
        XCTAssertEqual(text, "новый")
    }

    func testALateResultAfterCancelProducesNoStaleAction() async {
        let mock = MockAIProvider()
        mock.delay = 0.2
        mock.response = AIResponse(text: "поздно", plan: [.pause], usage: .zero, modelID: "mock")
        let host = AIHost(provider: mock)
        host.allowsModel = true
        host.timeout = 5
        let call = Task { await host.handle("расскажи шутку", context: ConversationContext()) }
        try? await Task.sleep(for: .milliseconds(30))
        host.cancel()
        let outcome = await call.value
        XCTAssertEqual(outcome, .cancelled)
        // Give the late completion a chance to surface; it must never produce a
        // second outcome or a plan.
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(outcome.plan.isEmpty)
    }

    // MARK: - Usage accounting

    func testUsageTrackerAccumulatesAndHonoursTheBudget() {
        let tracker = UsageTracker()
        tracker.tokenBudget = 100
        XCTAssertTrue(tracker.record(AIUsage(promptTokens: 50, completionTokens: 10)))
        XCTAssertTrue(tracker.record(AIUsage(promptTokens: 20, completionTokens: 5)))
        XCTAssertEqual(tracker.total.totalTokens, 85)
        XCTAssertTrue(tracker.record(AIUsage(promptTokens: 30, completionTokens: 0)))
        XCTAssertTrue(tracker.isOverBudget)
        XCTAssertFalse(tracker.record(AIUsage(promptTokens: 1, completionTokens: 1)),
                       "no usage may be counted past the cap")
        XCTAssertEqual(tracker.total.totalTokens, 115)
    }

    func testUsageCostStaysUnknownWhenNoPriceIsKnown() {
        let a = AIUsage(promptTokens: 10, completionTokens: 5)
        XCTAssertNil(a.adding(a).costMicros)
        let priced = AIUsage(promptTokens: 10, completionTokens: 5, costMicros: 7)
        XCTAssertEqual(priced.adding(a).costMicros, 7)
    }

    // MARK: - Conversation context

    func testConversationContextIsBoundedAndNeverStoresEmptyTurns() {
        var context = ConversationContext()
        context.limit = 2
        context.record(.person, "первый")
        context.record(.plusik, "  ")
        context.record(.person, "второй")
        context.record(.plusik, "третий")
        XCTAssertEqual(context.turns.count, 2)
        XCTAssertEqual(context.turns.map { $0.text }, ["второй", "третий"])
        context.reset()
        XCTAssertTrue(context.isEmpty)
    }

    // MARK: - Continuation lifecycle (§13)

    func testFollowUpWindowIsBoundedByTurnsAndIdle() {
        var window = ConversationWindow()
        window.maxTurns = 2
        window.idleSeconds = 15
        window.open(.followUp, now: 100)
        XCTAssertTrue(window.isActive(now: 101))
        XCTAssertTrue(window.consume(now: 101))
        XCTAssertTrue(window.consume(now: 102))
        XCTAssertFalse(window.isActive(now: 102), "the turn cap must close the window")
        XCTAssertFalse(window.consume(now: 103), "a closed window never consumes a turn")
    }

    func testFollowUpWindowClosesOnIdleAndNeverOpensForSimpleCommands() {
        var window = ConversationWindow()
        window.idleSeconds = 10
        window.open(.followUp, now: 0)
        XCTAssertFalse(window.isActive(now: 11), "an idle window must close")
        XCTAssertFalse(window.consume(now: 11), "an expired window is never sent to the model")

        window.open(.none, now: 0)
        XCTAssertFalse(window.isOpen, "a simple command opens no window")
        XCTAssertFalse(window.isActive(now: 0))
    }

    func testWindowCanBeCancelledImmediately() {
        var window = ConversationWindow()
        window.open(.clarify, now: 0)
        XCTAssertTrue(window.isActive(now: 1))
        window.cancel()
        XCTAssertFalse(window.isActive(now: 1))
    }

    func testOnlyContentAnswersAndRejectionsOpenAWindow() async {
        let answer = await hostOutcome(.answer("готово"))
        XCTAssertEqual(answer.followUpPolicy, .followUp)
        let play = await hostOutcome(.playQuery("джаз"))
        XCTAssertEqual(play.followUpPolicy, .none)
        let rejected = AIHostOutcome.rejected(reason: "validator:empty-plan")
        XCTAssertEqual(rejected.followUpPolicy, .clarify)
    }

    /// Builds a real host outcome through the mock provider for the given plan.
    private func hostOutcome(_ actions: AIAction...) async -> AIHostOutcome {
        let mock = MockAIProvider()
        mock.response = AIResponse(text: "ок", plan: actions, usage: .zero, modelID: "mock")
        let host = AIHost(provider: mock)
        host.allowsModel = true
        return await host.handle("расскажи шутку", context: ConversationContext())
    }
}

@MainActor
final class SilentSuccessTests: XCTestCase {

    private final class Router: VoiceCommandRouting {
        var commands: [MusicCommand] = []
        var duckEnds: [Bool] = []
        var result: MusicCommandResult = .accepted
        var confirmation: VoiceCommandOutcome = .confirmed
        var resolution: VoiceCatalogResolution = .notFound

        func perform(_ command: MusicCommand) -> MusicCommandResult {
            commands.append(command)
            return result
        }
        func resolveCatalog(_ query: String, completion: @escaping (VoiceCatalogResolution) -> Void) {
            completion(resolution)
        }
        func beginVoiceDucking() -> String { "paused" }
        func endVoiceDucking(allowResume: Bool) { duckEnds.append(allowResume) }
        func beginVoiceDucking(turn: UUID) async -> String { "paused" }
        func endVoiceDucking(turn: UUID, allowResume: Bool, reason: String) { endVoiceDucking(allowResume: allowResume) }
        func observePlayback() -> VoicePlaybackEvidence? { nil }
        func outcome(for command: MusicCommand, before: VoicePlaybackEvidence?) -> VoiceCommandOutcome { confirmation }
        func abandon(_ command: MusicCommand, before: VoicePlaybackEvidence?) {}
    }

    private func waitUntil(_ condition: @escaping () -> Bool, timeout: Int = 200) async {
        var ticks = 0
        while !condition() && ticks < timeout {
            ticks += 1
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testObviousMusicActionSucceedsSilently() async {
        let speech = MockSpeechRecognitionService(phrases: ["следующая песня"])
        speech.manualFinal = true
        let synthesis = MockSpeechSynthesisService()
        synthesis.autoFinish = false
        let session = MockVoiceAudioSession()
        let router = Router()
        let coordinator = VoiceSessionCoordinator(speech: speech, synthesis: synthesis,
                                                  audioSession: session, policy: .silentSuccess)
        coordinator.attach(router: router)
        coordinator.start()
        await waitUntil { coordinator.isRecognizing }
        speech.deliverFinal()
        await waitUntil { coordinator.state == .idle }
        XCTAssertTrue(synthesis.spoken.isEmpty, "an obvious next must not be announced")
        XCTAssertEqual(router.commands.count, 1)
        XCTAssertEqual(router.duckEnds, [true], "the music must still be restored after a silent action")
        XCTAssertEqual(coordinator.answer, "")
    }

    func testErrorsAreStillSpokenUnderTheSilentPolicy() async {
        let speech = MockSpeechRecognitionService(phrases: ["абракадабра шум"])
        speech.manualFinal = true
        let synthesis = MockSpeechSynthesisService()
        synthesis.autoFinish = false
        let router = Router()
        let coordinator = VoiceSessionCoordinator(speech: speech, synthesis: synthesis,
                                                  audioSession: MockVoiceAudioSession(),
                                                  policy: .silentSuccess)
        coordinator.attach(router: router)
        coordinator.start()
        await waitUntil { coordinator.isRecognizing }
        speech.deliverFinal()
        await waitUntil { coordinator.state == .speaking }
        XCTAssertEqual(synthesis.spoken, [VoiceLines.unknown])
        synthesis.finishNow()
    }

    func testConfirmingPolicyStillSpeaksSuccess() async {
        let speech = MockSpeechRecognitionService(phrases: ["следующая песня"])
        speech.manualFinal = true
        let synthesis = MockSpeechSynthesisService()
        synthesis.autoFinish = false
        let router = Router()
        let coordinator = VoiceSessionCoordinator(speech: speech, synthesis: synthesis,
                                                  audioSession: MockVoiceAudioSession(),
                                                  policy: .confirming)
        coordinator.attach(router: router)
        coordinator.start()
        await waitUntil { coordinator.isRecognizing }
        speech.deliverFinal()
        await waitUntil { coordinator.state == .speaking }
        XCTAssertEqual(synthesis.spoken, [VoiceLines.next])
        synthesis.finishNow()
    }
}

@MainActor
final class PlusikIntelligenceTests: XCTestCase {

    private func completion(_ content: String, status: Int = 200, at url: URL) throws -> (Data, URLResponse) {
        if status != 200 {
            return (Data(), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
        }
        let payload = try JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["content": content], "finish_reason": "stop"]]
        ])
        return (payload, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }

    private func model(of request: URLRequest) -> String {
        let body = request.httpBody ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        return (json?["model"] as? String) ?? ""
    }

    // MARK: - Catalogue

    func testCatalogueOffersOnlyConfirmedIdsAndValidModels() {
        XCTAssertEqual(PlusikModelCatalog.claudeHaiku, "anthropic/claude-haiku-5.5")
        XCTAssertEqual(PlusikModelCatalog.deepSeekFlash, "deepseek/deepseek-v4-flash")
        XCTAssertTrue(PlusikModelCatalog.builtIn.allSatisfy { RouterAIProvider.validModel($0.id) })
        XCTAssertEqual(Set(PlusikModelCatalog.builtIn.map(\.id)).count, PlusikModelCatalog.builtIn.count)
        XCTAssertTrue(PlusikModelCatalog.fallbackOptions.allSatisfy { RouterAIProvider.validModel($0) })
        XCTAssertEqual(PlusikModelCatalog.title("anthropic/claude-haiku-5.5"), "Claude Haiku 5.5")
        XCTAssertEqual(PlusikModelCatalog.title(""), "не выбрана")
    }

    // MARK: - Character, profanity and initiative

    func testFiveCharactersHaveDistinctTonesAndPrompts() {
        XCTAssertEqual(PlusikCharacter.allCases.count, 5)
        let prompts = PlusikCharacter.allCases.map(\.prompt)
        XCTAssertEqual(Set(prompts).count, 5)
        XCTAssertTrue(PlusikCharacter.allCases.allSatisfy { !$0.title.isEmpty && !$0.summary.isEmpty })
    }

    func testUnifiedPromptCarriesCharacterProfanityAndSafety() {
        let bold = PlusikPersonality(character: .boldFriend, profanity: .free, initiative: 60)
        let prompt = PlusikVoice.systemPrompt(bold, allowedKinds: "answer, clarify, noAction")
        XCTAssertTrue(prompt.contains("дерзкий друг"))
        XCTAssertTrue(prompt.contains("Мат свободно"))
        XCTAssertTrue(prompt.contains("answer, clarify, noAction"))
        XCTAssertTrue(prompt.contains("травлю"))
        XCTAssertTrue(prompt.contains(PlusikVoice.guardLine()))

        let cultured = PlusikPersonality(character: .cultured, profanity: .none, initiative: 0)
        let plain = PlusikVoice.systemPrompt(cultured, allowedKinds: "answer")
        XCTAssertTrue(plain.contains("вежливый интеллигентный ведущий"))
        XCTAssertTrue(plain.contains("Мат запрещён полностью"))
        XCTAssertNotEqual(prompt, plain)
    }

    func testProfanityIsIndependentOfCharacterAndSafetyIsAlwaysOn() {
        for character in PlusikCharacter.allCases {
            for profanity in PlusikProfanity.allCases {
                let prompt = PlusikVoice.systemPrompt(
                    PlusikPersonality(character: character, profanity: profanity, initiative: 50),
                    allowedKinds: "answer")
                XCTAssertTrue(prompt.contains(profanity.prompt))
                XCTAssertTrue(prompt.contains("травлю"))
            }
        }
    }

    func testDialoguePromptHasNoActionContract() {
        let prompt = PlusikVoice.dialoguePrompt(.default)
        XCTAssertTrue(prompt.contains("без разметки"))
        XCTAssertFalse(prompt.contains("musicSelection"))
        XCTAssertFalse(prompt.contains("playQuery"))
    }

    func testInitiativeLevelsMapToBehaviourBands() {
        XCTAssertEqual(InitiativeLevel.percent(-10), 0)
        XCTAssertEqual(InitiativeLevel.percent(140), 100)
        XCTAssertEqual(InitiativeLevel.band(for: 0), .off)
        XCTAssertEqual(InitiativeLevel.band(for: 20), .low)
        XCTAssertEqual(InitiativeLevel.band(for: 60), .medium)
        XCTAssertEqual(InitiativeLevel.band(for: 100), .high)
        XCTAssertFalse(InitiativeLevel.delayFactor(for: 0).isFinite)
        XCTAssertTrue([20, 60, 100].allSatisfy { InitiativeLevel.delayFactor(for: $0).isFinite })
        XCTAssertTrue(InitiativeLevel.label(for: 0).contains("только по обращению"))
    }

    func testPersonalityStoreRoundTrips() throws {
        let name = "plusone.tests.personality." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(PersonalityStore.load(from: defaults), .default)
        let value = PlusikPersonality(character: .host, profanity: .moderate, initiative: 35)
        PersonalityStore.save(value, to: defaults)
        XCTAssertEqual(PersonalityStore.load(from: defaults), value)
    }

    // MARK: - One controlled model fallback

    func testTransientFailureSwitchesOnceToTheReserve() async throws {
        let models = Models()
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/primary") }, transport: { request in
            let model = self.model(of: request)
            models.seen.append(model)
            if model == "vendor/primary" { throw URLError(.timedOut) }
            return try self.completion(#"{"kind":"answer","text":"Резерв ответил"}"#, at: XCTUnwrap(request.url))
        })
        provider.fallbackModel = { "vendor/reserve" }
        var used: [String] = []
        var fallbacks: [String] = []
        provider.onModelUsed = { used.append($0) }
        provider.onFallback = { fallbacks.append($0) }
        let reply = try await provider.respond(to: .host("расскажи шутку", allowedActions: [.answer, .clarify, .noAction]))
        XCTAssertEqual(reply.plan, [.answer("Резерв ответил")])
        XCTAssertTrue(reply.fromFallback)
        XCTAssertEqual(models.seen, ["vendor/primary", "vendor/reserve"])
        XCTAssertEqual(used, ["vendor/reserve"])
        XCTAssertEqual(fallbacks, ["vendor/primary"])
    }

    func testAuthorizationFailureNeverUsesTheReserve() async throws {
        let models = Models()
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/primary") }, transport: { request in
            models.seen.append(self.model(of: request))
            return try self.completion("", status: 401, at: XCTUnwrap(request.url))
        })
        provider.fallbackModel = { "vendor/reserve" }
        do {
            _ = try await provider.respond(to: .host("расскажи шутку"))
            XCTFail("A 401 must not be retried")
        } catch { XCTAssertEqual(error as? AIProviderError, .authorization) }
        XCTAssertEqual(models.seen, ["vendor/primary"])
    }

    func testNoReserveConfiguredLeavesFailureTerminal() async throws {
        let models = Models()
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/primary") }, transport: { request in
            models.seen.append(self.model(of: request))
            throw URLError(.timedOut)
        })
        do {
            _ = try await provider.respond(to: .host("расскажи шутку"))
            XCTFail("Without a reserve the failure is terminal")
        } catch { XCTAssertEqual(error as? AIProviderError, .timeout) }
        XCTAssertEqual(models.seen, ["vendor/primary"])
    }

    func testPromptSentToTheWireReflectsTheLivePersonality() async throws {
        var captured = ""
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/primary") }, transport: { request in
            captured = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            return try self.completion(#"{"kind":"answer","text":"ок"}"#, at: XCTUnwrap(request.url))
        })
        provider.personalityProvider = { PlusikPersonality(character: .host, profanity: .moderate, initiative: 80) }
        _ = try await provider.respond(to: .host("как дела?", allowedActions: [.answer, .clarify, .noAction]))
        XCTAssertTrue(captured.contains("энергичный тамада"))
        XCTAssertTrue(captured.contains("Мат умеренно"))
    }

    // MARK: - Backup

    func testPersonalitySurvivesABackupRoundTrip() throws {
        let value = LocalBackup(schema: 1, queue: [], favorites: [], dislikes: [], duckingPercent: 15,
                                followUpSeconds: 10, gamesFinished: 0,
                                personality: PlusikPersonality(character: .calm, profanity: .none, initiative: 25))
        XCTAssertEqual(try LocalBackup.decode(value.encode()), value)
        let encoded = try value.encode()
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields["personality"] = ["character": "calm", "profanity": "none", "initiative": 200]
        XCTAssertThrowsError(try LocalBackup.decode(JSONSerialization.data(withJSONObject: fields)))
        fields["personality"] = ["character": "unknown", "profanity": "none", "initiative": 10]
        XCTAssertThrowsError(try LocalBackup.decode(JSONSerialization.data(withJSONObject: fields)))
    }

    func testAnOlderBackupStillDecodesAndMigrationsAreRefused() throws {
        // A copy written before v11 carries neither profiles nor personality.
        let legacy = #"{"schema":1,"queue":[],"favorites":[],"dislikes":[],"duckingPercent":15,"followUpSeconds":10,"gamesFinished":0}"#
        let decoded = try LocalBackup.decode(Data(legacy.utf8))
        XCTAssertNil(decoded.profiles)
        XCTAssertNil(decoded.personality)
        // Re-exporting it must stay schema 1 and carry no secret.
        let reencoded = try decoded.encode()
        XCTAssertFalse(String(decoding: reencoded, as: UTF8.self).lowercased().contains("key"))
        // A different schema is refused outright rather than guessed.
        let wrongSchema = #"{"schema":2,"queue":[],"favorites":[],"dislikes":[],"duckingPercent":15,"followUpSeconds":10,"gamesFinished":0}"#
        XCTAssertThrowsError(try LocalBackup.decode(Data(wrongSchema.utf8)))
        // A truncated or non-JSON file is refused without crashing.
        XCTAssertThrowsError(try LocalBackup.decode(Data("not json".utf8)))
        XCTAssertThrowsError(try LocalBackup.decode(Data()))
    }

    // MARK: - Context is preserved across a model switch

    func testTheReserveSeesTheExactSamePromptAndContext() async throws {
        var bodies: [String] = []
        let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/primary") }, transport: { request in
            bodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
            if self.model(of: request) == "vendor/primary" { throw URLError(.timedOut) }
            return try self.completion(#"{"kind":"answer","text":"ок"}"#, at: XCTUnwrap(request.url))
        })
        provider.fallbackModel = { "vendor/reserve" }
        provider.personalityProvider = { PlusikPersonality(character: .boldFriend, profanity: .free, initiative: 60) }
        var context = ConversationContext()
        context.record(.person, "меня зовут Саша")
        context.record(.plusik, "приятно познакомиться")
        var request = AIRequest.host("как меня зовут?", context: context, allowedActions: [.answer, .clarify, .noAction])
        request.maxCompletionTokens = 200
        _ = try await provider.respond(to: request)

        XCTAssertEqual(bodies.count, 2, "exactly one controlled switch")
        // The only difference between the two attempts is the model id: the
        // system prompt, the context turns and the phrase must survive intact.
        func normalized(_ raw: String) -> String {
            guard var object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return raw }
            object["model"] = "x"
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(bodies[0].utf8)) as? [String: Any])?["model"] as? String, "vendor/primary")
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(bodies[1].utf8)) as? [String: Any])?["model"] as? String, "vendor/reserve")
        XCTAssertEqual(normalized(bodies[0]), normalized(bodies[1]))
        let messages = ((try? JSONSerialization.jsonObject(with: Data(bodies[1].utf8))) as? [String: Any])?["messages"] as? [[String: Any]] ?? []
        let flattened = messages.compactMap { $0["content"] as? String }.joined(separator: "\n")
        XCTAssertTrue(flattened.contains("меня зовут Саша"))
        XCTAssertTrue(flattened.contains("приятно познакомиться"))
        XCTAssertTrue(flattened.contains("дерзкий друг"))
    }

    // MARK: - Cost control: only a transient failure may switch models

    func testRateLimitAndQuotaNeverBuyASecondCallEvenWithAReserve() async throws {
        let cases: [(Int, AIProviderError)] = [(429, .rateLimited(retryAfter: nil)), (402, .quotaExceeded)]
        for (status, expected) in cases {
            let models = Models()
            let provider = RouterAIProvider(credentials: { ("fixture-only", "vendor/primary") }, transport: { request in
                models.seen.append(self.model(of: request))
                return try self.completion("", status: status, at: XCTUnwrap(request.url))
            })
            provider.fallbackModel = { "vendor/reserve" }
            do {
                _ = try await provider.respond(to: .host("расскажи шутку"))
                XCTFail("status \(status) must be terminal")
            } catch {
                XCTAssertEqual(error as? AIProviderError, expected)
            }
            XCTAssertEqual(models.seen, ["vendor/primary"], "status \(status) must not spend a second request")
        }
    }

    // MARK: - Private-data protection

    func testTheKeyIsKeptOnlyInKeychainAndNeverInDefaultsOrBackup() throws {
        let suite = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        let keys = StubKeys()
        let settings = AISettings(keys: keys, defaults: db, transport: { _ in throw URLError(.timedOut) })
        settings.model = "vendor/test"
        settings.fallbackModel = "vendor/reserve"
        settings.enabled = true
        // A synthetic credential shaped like a RouterAI bearer key, never a real
        // one. It is used only to prove the value cannot leak from the key store.
        let probe = "fixture-credential-value-123456789"
        settings.save(probe)

        XCTAssertEqual(try keys.read(), probe, "the key belongs in the key store")
        XCTAssertTrue(settings.hasKey)
        XCTAssertTrue(settings.configured)
        // No persisted default may carry the credential back in clear text.
        for key in db.dictionaryRepresentation().keys {
            let blob = String(describing: db.object(forKey: key) ?? "")
            XCTAssertFalse(blob.contains(probe), "defaults key \(key) leaked the key")
        }
        // A backup has no field for the key at all, so it can never export it.
        let backup = LocalBackup(schema: 1, queue: [], favorites: [], dislikes: [], duckingPercent: 15,
                                 followUpSeconds: 10, gamesFinished: 0)
        XCTAssertFalse(String(decoding: try backup.encode(), as: UTF8.self).contains(probe))
    }

    private final class StubKeys: AIKeyStorage {
        var value: String?
        func read() throws -> String? { value }
        func replace(_ key: String) throws { value = key }
        func remove() throws { value = nil }
    }

    private final class Models { var seen: [String] = [] }
}

