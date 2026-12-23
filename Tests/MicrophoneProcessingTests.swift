import Foundation
import XCTest
@testable import PlusOne

/// Build 31 (P2): the microphone-processing policy. These tests are pure — no
/// microphone, no route and no device are needed — so they cover the rules that
/// must never break: a Bluetooth speaker is never forced out of A2DP into the
/// hands-free profile, the standard mode keeps the previous behaviour, and an
/// unknown stored value falls back to the safe automatic mode.
final class MicrophoneProcessingTests: XCTestCase {

    func testStandardModeNeverTouchesTheSystemVoiceChain() {
        XCTAssertFalse(MicrophoneProcessingPolicy.usesVoiceProcessing(mode: .standard, inputIsBluetooth: false))
        XCTAssertFalse(MicrophoneProcessingPolicy.usesVoiceProcessing(mode: .standard, inputIsBluetooth: true))
    }

    func testAutomaticModeNeverForcesBluetoothIntoTheHandsFreeProfile() {
        // Built-in / wired input: the enhanced chain is welcome.
        XCTAssertTrue(MicrophoneProcessingPolicy.usesVoiceProcessing(mode: .automatic, inputIsBluetooth: false))
        // A Bluetooth headset is already on HFP: do not reconfigure the route.
        XCTAssertFalse(MicrophoneProcessingPolicy.usesVoiceProcessing(mode: .automatic, inputIsBluetooth: true))
    }

    func testEnhancedModeIsExplicitAndAlwaysRequested() {
        XCTAssertTrue(MicrophoneProcessingPolicy.usesVoiceProcessing(mode: .enhanced, inputIsBluetooth: false))
        XCTAssertTrue(MicrophoneProcessingPolicy.usesVoiceProcessing(mode: .enhanced, inputIsBluetooth: true))
    }

    func testFailureAlwaysFallsBackToTheStandardPathInsteadOfBreakingRecognition() {
        XCTAssertTrue(MicrophoneProcessingPolicy.fallsBackToStandardOnFailure(.automatic))
        XCTAssertTrue(MicrophoneProcessingPolicy.fallsBackToStandardOnFailure(.enhanced))
        XCTAssertFalse(MicrophoneProcessingPolicy.fallsBackToStandardOnFailure(.standard))
    }

    func testStoredValueRoundTripsAndUnknownFallsBackToAutomatic() {
        let suite = UserDefaults(suiteName: "plusone.microphone.test")!
        suite.removePersistentDomain(forName: "plusone.microphone.test")
        XCTAssertEqual(MicrophoneProcessing.restore(from: suite), .automatic)
        for mode in MicrophoneProcessing.allCases {
            mode.store(in: suite)
            XCTAssertEqual(MicrophoneProcessing.restore(from: suite), mode)
        }
        suite.set("klingon", forKey: MicrophoneProcessing.defaultsKey)
        XCTAssertEqual(MicrophoneProcessing.restore(from: suite), .automatic)
    }

    func testEveryModeHasAPersonFacingTitleAndDetail() {
        for mode in MicrophoneProcessing.allCases {
            XCTAssertFalse(mode.title.isEmpty)
            XCTAssertFalse(mode.detail.isEmpty)
        }
    }
}
