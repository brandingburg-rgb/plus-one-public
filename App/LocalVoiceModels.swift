import CryptoKit
import Foundation

// MARK: - Local voice (Piper / sherpa-onnx)
//
// Model-neutral, dependency-free support code for the local Russian voice.
// It knows where the approved Piper model lives, verifies that the exact
// approved revision is present, and turns float PCM into a playable WAVE
// buffer. None of this links sherpa-onnx; the C-API wrapper does that inside
// `#if canImport(SherpaOnnxC)`, so the app still builds with Apple TTS when
// the framework is absent.

/// The single approved local voice and the exact revision it must be.
/// `ru_RU-dmitri-medium` is the Piper voice the owner approved; the SHA-256
/// pins the revision that was verified tensor-by-tensor (396/396 tensors match
/// upstream `f073356e…`). A re-trained file must not slip in silently.
struct LocalVoiceSpec: Equatable {
    let identifier: String
    let displayName: String
    let approvedModelSHA256: String
    let modelFileName: String
    let tokensFileName: String
    let dataDirName: String
    /// Folder names the model may be imported or bundled under.
    let containerNames: [String]

    static let dmitri = LocalVoiceSpec(
        identifier: "ru_RU-dmitri-medium",
        displayName: "Дмитрий",
        approvedModelSHA256: "f98e751ed00b34b3e1b09ff8c3a7cfbd620fc24777e500e1605e10e7bbb86ea2",
        modelFileName: "ru_RU-dmitri-medium.onnx",
        tokensFileName: "tokens.txt",
        dataDirName: "espeak-ng-data",
        containerNames: ["DmitriVoice", "vits-piper-ru_RU-dmitri-medium"]
    )

    var shortHash: String { String(approvedModelSHA256.prefix(8)) }
    var voiceIdentifier: String { "\(identifier)@\(shortHash)" }
}

/// The concrete files a synthesis engine needs on disk.
struct LocalVoiceFiles: Equatable {
    let model: URL
    let tokens: URL
    let dataDir: URL
    let directory: URL
}

/// Outcome of looking for the approved voice.
enum LocalVoiceAvailability: Equatable {
    /// The exact approved revision is present and hashed.
    case ready(LocalVoiceFiles)
    /// No candidate folder contained a complete model set.
    case missing
    /// A model folder exists but the model hash is not the approved revision.
    case wrongModel(found: String)
}

/// Locates and verifies the approved local voice.
enum LocalVoiceLocator {

    /// Search order: the app's Documents folder (where a Files-app or AirDrop
    /// transfer lands the model), then Application Support, then the app bundle
    /// (used by a private build that ships the weights inside).
    static func searchRoots(bundle: Bundle = .main,
                            applicationSupport: URL? = nil) -> [URL] {
        var roots: [URL] = []
        if let documents = defaultDocuments() { roots.append(documents) }
        if let support = applicationSupport ?? defaultApplicationSupport() {
            roots.append(support)
        }
        if let resource = bundle.resourceURL {
            roots.append(resource)
        }
        return roots
    }

    static func defaultDocuments() -> URL? {
        FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)
            .first
    }

    static func defaultApplicationSupport() -> URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
    }

    /// Candidate directories for one root: the root, then each container name
    /// directly under it, then each container nested one level deeper.
    static func candidateDirectories(in root: URL) -> [URL] {
        var dirs = [root]
        for name in LocalVoiceSpec.dmitri.containerNames {
            dirs.append(root.appendingPathComponent(name, isDirectory: true))
        }
        if let children = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) {
            for child in children where isDirectory(child) {
                for name in LocalVoiceSpec.dmitri.containerNames {
                    dirs.append(child.appendingPathComponent(name, isDirectory: true))
                }
            }
        }
        return dirs
    }

    static func files(in directory: URL, spec: LocalVoiceSpec) -> LocalVoiceFiles? {
        let model = directory.appendingPathComponent(spec.modelFileName)
        let tokens = directory.appendingPathComponent(spec.tokensFileName)
        let dataDir = directory.appendingPathComponent(spec.dataDirName, isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: model.path, isDirectory: &isDir), !isDir.boolValue,
              fm.fileExists(atPath: tokens.path),
              fm.fileExists(atPath: dataDir.path, isDirectory: &isDir), isDir.boolValue
        else { return nil }
        return LocalVoiceFiles(model: model, tokens: tokens, dataDir: dataDir, directory: directory)
    }

    /// Full resolution: find a complete folder, then confirm the model hash.
    /// Does not hash when nothing is found (avoids 63 MB reads on every call
    /// for users who never installed the voice).
    static func locate(spec: LocalVoiceSpec = .dmitri,
                       bundle: Bundle = .main,
                       applicationSupport: URL? = nil,
                       verifyHash: Bool = true) -> LocalVoiceAvailability {
        var sawACompleteSet = false
        for root in searchRoots(bundle: bundle, applicationSupport: applicationSupport) {
            for dir in candidateDirectories(in: root) {
                guard let files = files(in: dir, spec: spec) else { continue }
                sawACompleteSet = true
                guard verifyHash else { return .ready(files) }
                if let actual = sha256Hex(of: files.model) {
                    if actual == spec.approvedModelSHA256 { return .ready(files) }
                    return .wrongModel(found: String(actual.prefix(8)))
                }
                return .wrongModel(found: "unreadable")
            }
        }
        return sawACompleteSet ? .wrongModel(found: "unknown") : .missing
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Streaming SHA-256 so a 63 MB model never has to be held in memory.
    static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 1 << 20) } catch { return nil }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Builds a mono 16-bit PCM WAVE buffer from normalised float samples so a
/// finished local synthesis can be handed to AVAudioPlayer without a file.
enum WaveWriter {

    static func pcm16Mono(samples: [Float], sampleRate: Int) -> Data {
        let dataSize = samples.count * 2
        var data = Data(capacity: 44 + dataSize)
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append32(16)                              // PCM chunk size
        append16(1)                               // format = PCM
        append16(1)                               // channels = mono
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))          // byte rate
        append16(2)                               // block align
        append16(16)                              // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append32(UInt32(dataSize))
        for sample in samples {
            let clamped = max(-1, min(1, sample))
            append16(UInt16(bitPattern: Int16(clamped * 32767)))
        }
        return data
    }
}

/// P2: measures a finished local synthesis and applies one bounded gain so a
/// quiet phrase is raised toward a comfortable target while a loud one is never
/// allowed to clip. There is still exactly one level control in the app (the
/// system volume): this only removes the phrase-to-phrase spread. It refuses to
/// amplify near-silence (so it never pumps decoder noise between utterances)
/// and caps the result at a peak ceiling (so nothing clips). Pure, so the
/// policy is covered without a model or a device.
enum PcmLevel {
    /// The RMS a spoken phrase is aimed at, linear full scale (~ -16 dBFS).
    /// P1 (Build 33): raised from 0.10 so Дмитрий is clearly louder than in
    /// Build 32 while the peak ceiling below still forbids any clipping.
    static let targetRMS: Float = 0.16
    /// The most a quiet phrase may be raised (~ +12 dB); beyond it we would be
    /// lifting noise rather than speech.
    static let maxGain: Float = 4.0
    /// The most a loud phrase may be attenuated (~ -6 dB).
    static let minGain: Float = 0.5
    /// The peak an aligned phrase may reach (~ -0.3 dBFS).
    static let ceiling: Float = 0.97
    /// At or below this RMS a phrase counts as silence and is left untouched.
    static let silenceFloor: Float = 0.002

    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for sample in samples { let value = Double(sample); sum += value * value }
        return Float((sum / Double(samples.count)).squareRoot())
    }

    static func peak(_ samples: [Float]) -> Float {
        var highest: Float = 0
        for sample in samples { highest = max(highest, abs(sample)) }
        return highest
    }

    /// The single gain that moves `samples` toward `targetRMS`, bounded by the
    /// raise and cut limits, then reduced further if it would exceed the ceiling.
    static func gain(for samples: [Float]) -> Float {
        let level = rms(samples)
        guard level > silenceFloor else { return 1 }
        var gain = min(maxGain, max(minGain, targetRMS / level))
        let high = peak(samples) * gain
        if high > ceiling { gain = ceiling / max(peak(samples), .leastNonzeroMagnitude) }
        return gain
    }

    /// The aligned samples: silence untouched, everything else peak-safe.
    static func aligned(_ samples: [Float]) -> [Float] {
        let gain = gain(for: samples)
        guard gain != 1 else { return samples }
        return samples.map { max(-ceiling, min(ceiling, $0 * gain)) }
    }
}
