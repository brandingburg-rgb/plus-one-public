import Foundation
import SwiftUI
import UIKit

struct DiagnosticTimeline {
    enum Kind: String, Encodable {
        case attempt, wakeCandidate, wakeConfirmed, wakeRevised, wakeTimeout, captureFailed
        case commandFinalized, duckRequested, followUpReady, followUpAccepted, followUpExpired
        case routed, actionConfirmed, silentSuccess, synthesisStarted, modelResponse, modelFailure
        case modelRejected, localCommand, explicitClose, interrupted, musicRefill, musicLaunch
    }

    struct Event: Encodable {
        let kind: Kind
        let elapsedMs: Int
        let durationMs: Int?
    }

    struct Counters: Encodable {
        var attempts = 0
        var candidates = 0
        var confirmed = 0
        var revised = 0
        var timeouts = 0
        var localCommands = 0
        var rejectedPlans = 0
    }

    struct Router: Encodable {
        var requests: Int
        var failures: Int
        var inputTokens: Int
        var outputTokens: Int
        var tokenReports: Int
        var costKnown = false

        init(_ usage: BYOKUsage = .init()) {
            requests = usage.requests
            failures = usage.failures
            inputTokens = usage.input
            outputTokens = usage.output
            tokenReports = usage.reported
        }

        func since(_ baseline: Self) -> Self {
            var delta = self
            delta.requests = max(0, requests - baseline.requests)
            delta.failures = max(0, failures - baseline.failures)
            delta.inputTokens = max(0, inputTokens - baseline.inputTokens)
            delta.outputTokens = max(0, outputTokens - baseline.outputTokens)
            delta.tokenReports = max(0, tokenReports - baseline.tokenReports)
            return delta
        }
    }

    enum Conditions: String, Encodable, CaseIterable, Identifiable {
        case near, threeMeters, background
        var id: Self { self }
        var label: String {
            switch self {
            case .near: "Рядом"
            case .threeMeters: "Около 3 м"
            case .background: "Фоновая проверка"
            }
        }
    }

    enum Route: String, Encodable {
        case builtIn, bluetooth, wired, airPlay, other
    }

    struct Session: Encodable {
        let startedAt: Date
        var endedAt: Date?
        let route: Route
        let conditions: Conditions
        let baseline: Router
        var difference: Router?
    }

    private var origin = ProcessInfo.processInfo.systemUptime
    private(set) var events: [Event] = []
    private(set) var counters = Counters()
    private(set) var session: Session?

    mutating func start(route: Route, conditions: Conditions, router: Router) {
        self = Self()
        session = Session(startedAt: .now, route: route, conditions: conditions, baseline: router)
    }

    mutating func finish(router: Router) {
        guard let baseline = session?.baseline, session?.endedAt == nil else { return }
        session?.endedAt = .now
        session?.difference = router.since(baseline)
    }

    mutating func record(_ kind: Kind, durationMs: Int? = nil, at time: Double = ProcessInfo.processInfo.systemUptime) {
        guard session?.endedAt == nil else { return }
        switch kind {
        case .attempt: counters.attempts += 1
        case .wakeCandidate: counters.candidates += 1
        case .wakeConfirmed: counters.confirmed += 1
        case .wakeRevised: counters.revised += 1
        case .wakeTimeout: counters.timeouts += 1
        case .localCommand: counters.localCommands += 1
        case .modelRejected: counters.rejectedPlans += 1
        default: break
        }
        if events.count == 256 { events.removeFirst() }
        events.append(Event(kind: kind, elapsedMs: Int(max(0, time - origin) * 1000), durationMs: durationMs))
    }
}

struct DiagnosticReport: Encodable {
    struct Capture: Encodable {
        let microphoneAvailable: Bool
        let recognitionActive: Bool
        let engineRunning: Bool
        let awaitingName: Bool
        let awaitingReply: Bool
        let route: DiagnosticTimeline.Route
    }

    struct Playback: Encodable {
        let playing: Bool
        let queueCount: Int
        let reserveCount: Int
        let artistCount: Int
        let completedSongs: Int
        let launchFailures: Int
        let navigationPending: Bool
    }

    let schema = 1
    let version: String
    let build: String
    let system: String
    let deviceFamily: String
    let capture: Capture
    let playback: Playback
    let router: DiagnosticTimeline.Router
    let completedGames: Int
    let wake: DiagnosticTimeline.Counters
    let session: DiagnosticTimeline.Session?
    let events: [DiagnosticTimeline.Event]

    @MainActor
    func makeFile(now: Date = .now) throws -> URL {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("PLUSONE_Diagnostics_v\(version)_\(formatter.string(from: now)).json")
        do {
            try encoder.encode(self).write(to: file, options: [.atomic, .completeFileProtection])
            return file
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

struct DiagnosticShare: UIViewControllerRepresentable {
    let file: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, _, _, _ in Self.clean(file) }
        return sheet
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}

    static func clean(_ file: URL) {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }
}
