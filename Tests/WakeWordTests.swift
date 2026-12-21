import XCTest

final class LiveWakeAddressTests: XCTestCase {
    func testAddressPreservesCommandAndNeverMatchesMidSentenceOrSimilarWord() {
        XCTAssertEqual(WakeWordGate.addressedCommand("Эй, Плюсик, что сейчас играет?"), "что сейчас играет?")
        XCTAssertEqual(WakeWordGate.addressedCommand("Плюсик."), "")
        XCTAssertEqual(WakeWordGate.addressedCommand("Плюсик, он сказал «пауза»"), "он сказал «пауза»")
        XCTAssertNil(WakeWordGate.addressedCommand("Это Плюсик, следующая песня"))
        XCTAssertNil(WakeWordGate.addressedCommand("Плюсики, пауза"))
    }
}
@testable import PlusOne

@MainActor
final class WakeWordTests: XCTestCase {

    func testNameIsRecognizedAtTheStartAndCommandIsPreserved() {
        XCTAssertTrue(WakeWordGate.startsWithName("Плюсик, включи следующую песню"))
        XCTAssertTrue(WakeWordGate.startsWithName("плюсик поставь баста сансара"))
        XCTAssertTrue(WakeWordGate.startsWithName("Плюсик"))
        XCTAssertFalse(WakeWordGate.startsWithName("включи музыку"))
        XCTAssertFalse(WakeWordGate.startsWithName("плюсик-друг включи музыку"),
                       "a longer word must not match the name")
        XCTAssertEqual(WakeWordGate.command(afterNameIn: "Плюсик, включи следующую песню"),
                       "включи следующую песню")
    }

    func testTheNameAloneNeverActs() {
        XCTAssertEqual(WakeWordGate.command(afterNameIn: "Плюсик"), "")
        XCTAssertEqual(WakeWordGate.command(afterNameIn: "Плюсик,"), "")
    }

    func testOwnSpeechAndRecentActivationAreIgnored() {
        XCTAssertTrue(WakeWordGate.shouldIgnore(segment: "Включаю музыку", ownSpeech: "Включаю музыку",
                                                recentlyActivated: false))
        XCTAssertTrue(WakeWordGate.shouldIgnore(segment: "Плюсик включи музыку", ownSpeech: nil,
                                                recentlyActivated: true))
        XCTAssertFalse(WakeWordGate.shouldIgnore(segment: "Плюсик включи музыку", ownSpeech: "Слушаю тебя",
                                                 recentlyActivated: false))
    }

    func testPartialOwnSpeechFragmentIsAlsoIgnored() {
        // The recognizer often returns only a piece of +ONE's own line; a strong
        // word overlap must still count as the assistant hearing itself.
        XCTAssertTrue(WakeWordGate.overlapsOwnSpeech(segment: "включаю музыку сейчас",
                                                     ownSpeech: "включаю музыку для тебя"))
        XCTAssertFalse(WakeWordGate.overlapsOwnSpeech(segment: "следующая песня",
                                                      ownSpeech: "включаю музыку"))
    }

    func testEchoGuardSuppressesDuringAndAfterOwnSpeech() {
        var guardUnit = WakeWordEchoGuard(tailSeconds: 2, activationGrace: 1)
        guardUnit.beginOwnSpeech("Включаю музыку", now: 10, duration: 3)
        XCTAssertTrue(guardUnit.isSuppressed(now: 11), "while speaking")
        XCTAssertTrue(guardUnit.isSuppressed(now: 14), "inside the tail window")
        XCTAssertFalse(guardUnit.isSuppressed(now: 16), "the window must end")
    }

    func testEchoGuardBlocksTheTailOfAJustHandledCommand() {
        var guardUnit = WakeWordEchoGuard(tailSeconds: 2, activationGrace: 1.5)
        guardUnit.noteActivation(now: 100)
        XCTAssertTrue(guardUnit.shouldIgnore(segment: "Плюсик включи музыку", now: 100.5),
                      "a re-trigger during the grace period is ignored")
        XCTAssertFalse(guardUnit.isSuppressed(now: 102))
    }

    func testUnavailableApiKeepsManualVoiceOnly() {
        let availability = WakeWordAvailability(state: .unsupportedOS, reason: "требуется iPadOS 26")
        XCTAssertFalse(availability.isUsable)
        XCTAssertTrue(availability.panelText.contains("недоступна"))

        let missing = WakeWordAvailability(state: .assetMissing,
                                           russianSupported: true, russianInstalled: false,
                                           reason: "нет ресурса")
        XCTAssertFalse(missing.isUsable, "a downloadable-but-missing asset is not usable yet")
        XCTAssertTrue(missing.panelText.contains("недоступна"))
    }

    func testLifecycleSequenceDetectRecognizeAndNoActionOnNameOnly() {
        let mock = MockWakeWordService()
        var seen: [WakeWordActivation] = []
        mock.onActivation = { seen.append($0) }
        mock.start()
        mock.ingest(segment: "Плюсик, включи следующую песню")
        XCTAssertEqual(seen, [.waiting, .detected, .listening, .recognized("включи следующую песню")])

        seen = []
        mock.ingest(segment: "Плюсик")
        XCTAssertEqual(seen, [.detected, .ignored(reason: "name-only")])
    }

    func testUnusableServiceNeverBeginsTheNameWait() {
        let mock = MockWakeWordService()
        mock.availability = WakeWordAvailability(state: .unsupportedOS, reason: "требуется iPadOS 26")
        mock.start()
        XCTAssertTrue(mock.activations.isEmpty, "an unusable device must not begin the local name wait")
    }

    func testPreRollKeepsOnlyTheMostRecentAudioInMemory() {
        var preRoll = WakeWordPreRoll()
        preRoll.capacity = 4
        preRoll.append([1, 2, 3])
        preRoll.append([4, 5, 6])
        XCTAssertEqual(preRoll.frames, [3, 4, 5, 6])
        preRoll.clear()
        XCTAssertTrue(preRoll.isEmpty)
    }

    func testAsyncProbeNeverFabricatesSupport() async {
        // On the CI simulator the Russian asset is generally not installed, so
        // the probe must report honestly rather than claim readiness.
        let availability = await WakeWordProbe.check()
        XCTAssertNotEqual(availability.state, .checking, "a finished probe must leave the checking state")
        if !availability.apiAvailable {
            XCTAssertFalse(availability.isUsable)
            XCTAssertFalse(availability.reason.isEmpty)
        }
        // Whatever the device, availability must never be usable without a
        // genuinely installed Russian locale.
        if availability.isUsable {
            XCTAssertTrue(availability.russianSupported && availability.russianInstalled)
        }
    }

    func testRefreshAvailabilityReportsAnHonestState() async {
        let service = SpeechAnalyzerWakeWordService()
        var reported: [WakeWordAvailabilityState] = []
        service.onAvailabilityChange = { reported.append($0.state) }
        await service.refreshAvailability()
        XCTAssertNotEqual(service.availability.state, .checking,
                          "a finished refresh must leave the checking state")
        XCTAssertTrue(reported.contains(.checking), "the panel must see the in-progress state")
    }

    func testDiagnosticsNeverClaimDeviceValidationBeforeMeasurement() {
        var diagnostics = WakeWordDiagnostics()
        diagnostics.primary = WakeWordAvailability(state: .available, apiAvailable: true,
                                                   russianInstalled: true, module: .dictation,
                                                   reason: "ready")
        XCTAssertFalse(diagnostics.validatedOnDevice)
        XCTAssertTrue(diagnostics.statusLine.contains("НЕ подтверждена"),
                      "without a physical measurement the panel must not claim success")
        XCTAssertTrue(diagnostics.reportText.contains("не подтверждено на устройстве"),
                      "the per-mechanism wording must stay honest")
        diagnostics.validatedOnDevice = true
        XCTAssertTrue(diagnostics.statusLine.contains("проверена на этом iPad"))
    }

    func testDiagnosticsListsEveryMechanismHonestly() {
        var diagnostics = WakeWordDiagnostics()
        diagnostics.primary = WakeWordAvailability(state: .unsupportedLocale)
        let byMechanism = Dictionary(uniqueKeysWithValues:
            diagnostics.mechanisms.map { ($0.mechanism, $0.state) })
        XCTAssertEqual(byMechanism.count, WakeWordMechanism.allCases.count)
        // Without the iOS 26 API the SpeechAnalyzer mechanism is not available.
        XCTAssertEqual(byMechanism[.speechAnalyzer], .unsupportedOS)
        // Sherpa-ONNX has no Russian KWS model in the project.
        XCTAssertEqual(byMechanism[.sherpaOnnx], .unsupportedLocale)
        XCTAssertTrue(diagnostics.reportText.contains("Sherpa-ONNX"))
    }

    func testDiagnosticStoreRefusesToEnableWithoutARussianLocale() async {
        let mock = MockWakeWordService()
        mock.availability = WakeWordAvailability(state: .unsupportedLocale, reason: "нет ru")
        let store = WakeWordDiagnosticStore(service: mock)
        store.setEnabled(true)
        XCTAssertFalse(store.enabled, "an unusable locale must not enable the name wait")
        XCTAssertTrue(store.diagnostics.note.contains("нельзя включить"))
        XCTAssertEqual(mock.started, 0)
    }

    func testDiagnosticStoreDisablesInOneAction() async {
        let mock = MockWakeWordService()
        let store = WakeWordDiagnosticStore(service: mock)
        store.setEnabled(true)
        XCTAssertTrue(store.enabled)
        XCTAssertEqual(mock.started, 1)
        store.setEnabled(false)
        XCTAssertFalse(store.enabled)
        XCTAssertEqual(mock.stopped, 1, "disabling must stop and release at once")
    }
}

final class WakeAddressHintTests: XCTestCase {
    func testSplitNameCanDuckButNeverAuthorize() {
        XCTAssertTrue(WakeWordGate.probableName("Эй, плюс ик, следующий трек"))
        XCTAssertNil(WakeWordGate.addressedCommand("Плюс ик, следующий трек"))
        XCTAssertFalse(WakeWordGate.probableName("плюс один"))
        XCTAssertFalse(WakeWordGate.probableName("это плюс ик"))
    }

    func testOneLeadingFillerIsToleratedButAMidSentenceMentionIsNot() {
        // BUG-007: a common filler before the name still counts as an address.
        XCTAssertEqual(WakeWordGate.addressedCommand("Ну Плюсик, следующий трек"), "следующий трек")
        XCTAssertEqual(WakeWordGate.addressedCommand("Слушай, Плюсик, пауза"), "пауза")
        XCTAssertEqual(WakeWordGate.addressedCommand("Так, Плюсик включи музыку"), "включи музыку")
        // Only a whitelisted flag word is allowed; any other leading word stays
        // a mid-sentence mention and must not authorize an action.
        XCTAssertNil(WakeWordGate.addressedCommand("Это Плюсик, следующая песня"))
        XCTAssertNil(WakeWordGate.addressedCommand("Скажи Плюсик пауза"))
        // Two fillers in a row are also refused: the gate stays bounded.
        XCTAssertNil(WakeWordGate.addressedCommand("Ну слушай Плюсик пауза"))
    }
}
