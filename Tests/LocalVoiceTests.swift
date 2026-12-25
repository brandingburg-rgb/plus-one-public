import CryptoKit
import Foundation
import XCTest
@testable import PlusOne

/// Pure-logic coverage for the local Дмитрий voice layer. No sherpa-onnx runtime
/// is needed: these exercise model discovery, revision pinning and the WAVE
/// buffer that the local engine hands to AVAudioPlayer.
final class LocalVoiceTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("localvoice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        LocalVoiceSynthesis.invalidateCache()
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        LocalVoiceSynthesis.invalidateCache()
    }

    /// Builds a complete model folder with the given ONNX bytes.
    @discardableResult
    private func makeModelFolder(named name: String, modelBytes: Data) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try modelBytes.write(to: dir.appendingPathComponent(LocalVoiceSpec.dmitri.modelFileName))
        try Data("tokens".utf8).write(to: dir.appendingPathComponent(LocalVoiceSpec.dmitri.tokensFileName))
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(LocalVoiceSpec.dmitri.dataDirName, isDirectory: true),
            withIntermediateDirectories: true)
        return dir
    }

    private func approvedBytes() -> Data { Data("approved-model".utf8) }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func specFor(_ bytes: Data) -> LocalVoiceSpec {
        LocalVoiceSpec(identifier: LocalVoiceSpec.dmitri.identifier,
                       displayName: LocalVoiceSpec.dmitri.displayName,
                       approvedModelSHA256: sha256Hex(bytes),
                       modelFileName: LocalVoiceSpec.dmitri.modelFileName,
                       tokensFileName: LocalVoiceSpec.dmitri.tokensFileName,
                       dataDirName: LocalVoiceSpec.dmitri.dataDirName,
                       containerNames: LocalVoiceSpec.dmitri.containerNames)
    }

    func testLocateFindsApprovedModelInContainerAndReturnsFiles() throws {
        let bytes = approvedBytes()
        let spec = specFor(bytes)
        let dir = try makeModelFolder(named: "vits-piper-ru_RU-dmitri-medium", modelBytes: bytes)

        let result = LocalVoiceLocator.locate(spec: spec, applicationSupport: root, verifyHash: true)
        guard case .ready(let files) = result else { return XCTFail("expected ready, got \(result)") }
        XCTAssertEqual(files.directory.resolvingSymlinksInPath(),
                       dir.resolvingSymlinksInPath())
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.model.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.dataDir.path))
    }

    func testLocateRejectsModelWhoseHashIsNotTheApprovedRevision() throws {
        let spec = specFor(approvedBytes())
        try makeModelFolder(named: "DmitriVoice", modelBytes: Data("re-trained-model".utf8))

        let result = LocalVoiceLocator.locate(spec: spec, applicationSupport: root, verifyHash: true)
        guard case .wrongModel(let found) = result else { return XCTFail("expected wrongModel, got \(result)") }
        XCTAssertFalse(found.isEmpty)
        XCTAssertEqual(found, String(LocalVoiceLocator.sha256Hex(
            of: root.appendingPathComponent("DmitriVoice/\(LocalVoiceSpec.dmitri.modelFileName)"))!.prefix(8)))
    }

    func testLocateReportsMissingWithoutHashingWhenNothingIsPresent() {
        let result = LocalVoiceLocator.locate(spec: .dmitri, applicationSupport: root, verifyHash: true)
        XCTAssertEqual(result, .missing)
    }

    func testLocateWithoutHashCheckAcceptsAnyCompleteSet() throws {
        try makeModelFolder(named: "DmitriVoice", modelBytes: Data("anything".utf8))
        let result = LocalVoiceLocator.locate(spec: .dmitri, applicationSupport: root, verifyHash: false)
        guard case .ready = result else { return XCTFail("expected ready, got \(result)") }
    }

    func testAvailabilityReportsRuntimeMissingWhenFrameworkIsAbsent() throws {
        // The public build never links SherpaOnnxC, so the reason must be the
        // runtime, not a missing model: this is what the public IPA will show.
        #if canImport(SherpaOnnxC)
        throw XCTSkip("framework present in this build")
        #else
        XCTAssertEqual(LocalVoiceSynthesis.availability(applicationSupport: root),
                       .unavailable(reason: "runtime-missing"))
        #endif
    }

    @MainActor
    func testFactoryFallsBackToAppleVoiceWhenLocalIsNotAvailable() {
        let service = SpeechSynthesisFactory.make(
            preferLocal: true, spec: .dmitri, applicationSupport: root, verifyHash: true)
        #if canImport(SherpaOnnxC)
        // No model in this empty root, so even a local-capable build falls back.
        XCTAssertTrue(service is SpeechSynthesisService)
        #else
        XCTAssertTrue(service is SpeechSynthesisService)
        #endif
        XCTAssertEqual(service.engineLabel, "Apple")
    }

    func testWaveWriterProducesPlayableMono16HeaderAndClampsSamples() throws {
        let samples: [Float] = [0, 0.5, -0.5, 2.0, -2.0]
        let data = WaveWriter.pcm16Mono(samples: samples, sampleRate: 22050)

        XCTAssertEqual(data.count, 44 + samples.count * 2)
        XCTAssertEqual(String(decoding: data[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: data[12..<16], as: UTF8.self), "fmt ")
        XCTAssertEqual(String(decoding: data[36..<40], as: UTF8.self), "data")
        // Little-endian header fields.
        XCTAssertEqual(data.u32(4), UInt32(36 + samples.count * 2))
        XCTAssertEqual(data.u16(20), 1)                 // PCM
        XCTAssertEqual(data.u16(22), 1)                 // mono
        XCTAssertEqual(data.u32(24), 22050)             // sample rate
        XCTAssertEqual(data.u16(34), 16)                // bits per sample
        XCTAssertEqual(data.u32(40), UInt32(samples.count * 2))
        // Samples clamped to [-1, 1] and written as signed 16-bit.
        XCTAssertEqual(data.i16(44), 0)
        XCTAssertEqual(data.i16(46), 16383)
        XCTAssertEqual(data.i16(48), -16383)
        XCTAssertEqual(data.i16(50), 32767)             // clamped up
        XCTAssertEqual(data.i16(52), -32767)            // clamped down
    }

    func testPcmLevelRaisesQuietPhraseWithinTheRaiseLimit() throws {
        // A quiet phrase (RMS far below the target) is raised toward the target,
        // but never by more than the raise limit, and never clips.
        let quiet = (0..<2205).map { $0 % 2 == 0 ? Float(0.01) : Float(-0.01) }
        let gain = PcmLevel.gain(for: quiet)
        XCTAssertGreaterThan(gain, 1)
        XCTAssertLessThanOrEqual(gain, PcmLevel.maxGain)
        let raised = PcmLevel.aligned(quiet)
        XCTAssertGreaterThan(PcmLevel.rms(raised), PcmLevel.rms(quiet))
        XCTAssertLessThanOrEqual(PcmLevel.peak(raised), PcmLevel.ceiling)
    }

    func testPcmLevelLeavesSilenceUntouched() throws {
        let silence = [Float](repeating: 0, count: 128)
        XCTAssertEqual(PcmLevel.gain(for: silence), 1)
        XCTAssertEqual(PcmLevel.aligned(silence), silence)
        // Near-silence below the floor is not pumped between utterances.
        let noise = [Float](repeating: 0.001, count: 128)
        XCTAssertEqual(PcmLevel.gain(for: noise), 1)
    }

    func testPcmLevelAttenuatesLoudPhraseAndProtectsPeaks() throws {
        // A phrase already near full scale is attenuated, not raised, and its
        // peak stays under the ceiling.
        let loud = [Float](repeating: 0.999, count: 256)
        let gain = PcmLevel.gain(for: loud)
        XCTAssertLessThan(gain, 1)
        XCTAssertGreaterThanOrEqual(gain, PcmLevel.minGain)
        XCTAssertLessThanOrEqual(PcmLevel.peak(PcmLevel.aligned(loud)), PcmLevel.ceiling)
    }

    /// P1 (Build 33): the target loudness is raised above Build 32's 0.10 while
    /// the peak ceiling still bounds every phrase.
    func testPcmLevelTargetIsRaisedAboveTheBuild32Value() {
        XCTAssertEqual(PcmLevel.targetRMS, 0.16)
        // A mid-level phrase (RMS 0.05) is raised toward the new target without
        // ever exceeding the ceiling.
        let mid = (0..<400).map { $0 % 2 == 0 ? Float(0.05) : Float(-0.05) }
        let raised = PcmLevel.aligned(mid)
        XCTAssertGreaterThan(PcmLevel.rms(raised), PcmLevel.rms(mid))
        XCTAssertLessThanOrEqual(PcmLevel.peak(raised), PcmLevel.ceiling)
    }

    func testPcmLevelCeilingWinsOverTargetOnTransients() throws {
        // A phrase whose RMS is quiet but which carries a loud transient must not
        // clip: the ceiling constrains the gain below the target gain.
        var samples = [Float](repeating: 0.01, count: 512)
        samples[10] = 0.8
        let unclipped = PcmLevel.gain(for: samples)
        XCTAssertLessThanOrEqual(PcmLevel.peak(samples) * unclipped, PcmLevel.ceiling + 1e-6)
        XCTAssertLessThanOrEqual(PcmLevel.peak(PcmLevel.aligned(samples)), PcmLevel.ceiling)
    }

    func testAvailabilityCacheReturnsSameResolvedFilesRepeatedly() throws {
        try makeModelFolder(named: "DmitriVoice", modelBytes: approvedBytes())
        // Use a spec that pins the bytes we wrote so the hash check passes.
        // The cache only applies to Bundle.main; here we assert the pure
        // resolver is stable across calls instead.
        let first = LocalVoiceLocator.locate(spec: .dmitri, applicationSupport: root, verifyHash: false)
        let second = LocalVoiceLocator.locate(spec: .dmitri, applicationSupport: root, verifyHash: false)
        XCTAssertEqual(first, second)
    }
}

private extension Data {
    func u16(_ offset: Int) -> UInt16 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }.littleEndian }
    func u32(_ offset: Int) -> UInt32 { withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian }
    func i16(_ offset: Int) -> Int16 { Int16(bitPattern: u16(offset)) }
}
