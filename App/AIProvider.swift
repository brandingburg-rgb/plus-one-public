import Foundation
import Combine
import Security

// MARK: - AI provider perimeter
//
// The single, swappable seam between +ONE and any language model. In stage A
// nothing here performs network I/O: the offline provider and the tests
// exercise the interfaces only. The model never drives the WebView, never
// invents a track id, and always answers with a small, typed plan that the app
// validates before anything reaches the music layer.

/// The bounded, explicit set of actions a model may ever ask for. Anything
/// outside this list is rejected by `ActionValidator` before execution.
enum AIActionKind: String, CaseIterable, Decodable {
    case startMusic
    case playQuery
    case queueQuery
    case musicSelection
    case next
    case previous
    case pause
    case resume
    case like
    case dislike
    case answer
    case clarify
    case noAction
}

/// One step of a model plan. A search step carries only the person's own words;
/// it never carries an album or track id, so the existing catalog search still
/// decides what actually exists.
enum AIAction: Equatable {
    case startMusic
    case playQuery(String)
    case queueQuery(String)
    case musicSelection(MusicSelection)
    case next
    case previous
    case pause
    case resume
    case like
    case dislike
    case answer(String)
    case clarify(String)
    case noAction

    var kind: AIActionKind {
        switch self {
        case .startMusic: return .startMusic
        case .playQuery: return .playQuery
        case .queueQuery: return .queueQuery
        case .musicSelection: return .musicSelection
        case .next: return .next
        case .previous: return .previous
        case .pause: return .pause
        case .resume: return .resume
        case .like: return .like
        case .dislike: return .dislike
        case .answer: return .answer
        case .clarify: return .clarify
        case .noAction: return .noAction
        }
    }

    /// A short, transcript-free label for diagnostics.
    var name: String { kind.rawValue }

    /// The search text when this action is a search; never an id.
    var query: String? {
        switch self {
        case let .playQuery(query), let .queueQuery(query): return query
        default: return nil
        }
    }
}

struct MusicSelection: Decodable, Equatable {
    enum Kind: String, Decodable {
        case track, artist, album, genre, era, mood, language, activity, similar, theme, adjustment, exclusion
    }
    struct Candidate: Decodable, Equatable {
        let title: String
        let artist: String
        var query: String { "\(artist) \(title)" }

        func matches(_ track: CatalogTrack) -> Bool {
            let normalize = VoiceIntentParser.normalize
            return normalize(title) == normalize(track.title) &&
                track.matchesArtist(artist)
        }
    }
    let kind: Kind
    let label: String
    let candidates: [Candidate]
    var relatedArtists: [String]? = nil

    var valid: Bool {
        let directions = relatedArtists ?? []
        guard (1...12).contains(candidates.count), Self.safe(label, limit: 80),
              directions.count <= 10, directions.allSatisfy({ Self.safe($0, limit: 80) }) else { return false }
        let keys = candidates.map { VoiceIntentParser.normalize($0.query) }
        return Set(keys).count == keys.count && candidates.allSatisfy {
            Self.safe($0.title, limit: 90) && Self.safe($0.artist, limit: 80)
        }
    }

    static func safe(_ text: String, limit: Int) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= limit &&
            !text.contains("://") && !text.contains("<") && !text.contains(">") &&
            !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

/// Honest token accounting for one exchange. A cost is only ever filled from a
/// documented price table; a missing price stays unknown, never guessed.
struct AIUsage: Equatable {
    var promptTokens = 0
    var completionTokens = 0
    var costMicros: Int? = nil

    var totalTokens: Int { promptTokens + completionTokens }

    static let zero = AIUsage()

    func adding(_ other: AIUsage) -> AIUsage {
        let cost: Int?
        switch (costMicros, other.costMicros) {
        case let (a?, b?): cost = a + b
        case let (a?, nil): cost = a
        case let (nil, b?): cost = b
        case (nil, nil): cost = nil
        }
        return AIUsage(promptTokens: promptTokens + other.promptTokens,
                       completionTokens: completionTokens + other.completionTokens,
                       costMicros: cost)
    }

    var report: String {
        "prompt=\(promptTokens) completion=\(completionTokens) total=\(totalTokens) costMicros=\(costMicros.map(String.init) ?? "—")"
    }
}

/// One model call. It carries the person's words, a bounded context projection
/// and the allowed-action set; it never carries an id or a private recording.
struct AIRequest: Equatable {
    var id = UUID()
    var phrase: String
    var context: ConversationContext
    var allowedActions: Set<AIActionKind>
    var maxCompletionTokens = 256
    var locale = "ru-RU"

    var dialogueOnly: Bool {
        allowedActions.contains(.answer) && allowedActions.isSubset(of: [.answer, .clarify, .noAction])
    }

    static func host(_ phrase: String,
                     context: ConversationContext = ConversationContext(),
                     allowedActions: Set<AIActionKind> = Set(AIActionKind.allCases)) -> AIRequest {
        AIRequest(phrase: phrase, context: context, allowedActions: allowedActions)
    }
}

/// The model's raw answer: a short spoken text plus one typed plan. `usage` and
/// `latencyMilliseconds` are recorded for the bench and diagnostics.
struct AIResponse: Equatable {
    var text: String
    var plan: [AIAction]
    var usage: AIUsage
    var modelID: String
    var latencyMilliseconds: Int = 0
    var fromFallback = false
    enum Format: String, Encodable { case plain, markdown, structured }
    var format: Format = .structured

    static func empty(modelID: String) -> AIResponse {
        AIResponse(text: "", plan: [.noAction], usage: .zero, modelID: modelID)
    }
}

/// The honest failure taxonomy of a model call. The coordinator falls back to
/// the offline path for every case; no failure ever buys an expensive retry.
enum AIProviderError: Error, Equatable {
    case notConfigured
    case authorization
    case modelUnavailable
    case unsupportedAction
    case timeout
    case cancelled
    case transport(String)
    case invalidResponse
    case emptyResponse
    case malformedJSON, badSyntax, encodedAction
    case truncatedResponse
    case rateLimited(retryAfter: TimeInterval?)
    case quotaExceeded
    case contentFiltered

    var category: String {
        switch self {
        case .notConfigured: return "not-configured"
        case .authorization: return "authorization"
        case .modelUnavailable: return "model-unavailable"
        case .unsupportedAction: return "unsupported-action"
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        case .transport: return "transport"
        case .invalidResponse: return "invalid-response"
        case .emptyResponse: return "empty-response"
        case .malformedJSON: return "malformed-json"
        case .badSyntax: return "invalid-json-syntax"
        case .encodedAction: return "encoded-action"
        case .truncatedResponse: return "truncated-response"
        case .rateLimited: return "rate-limited"
        case .quotaExceeded: return "quota-exceeded"
        case .contentFiltered: return "content-filtered"
        }
    }

    /// A request may be retried only for transient transport problems. A quota
    /// or filter failure is terminal: +ONE never spends on an automatic retry.
    var isRetryable: Bool {
        switch self {
        case .timeout, .transport: return true
        default: return false
        }
    }
}

/// The swappable model seam. A real provider (RouterAI, GigaChat, Yandex) is
/// added only after the comparison bench and the owner's explicit choice; the
/// app always keeps the offline provider as its default and its fallback.
@MainActor
protocol AIProvider: AnyObject {
    /// A stable, non-secret label used in diagnostics and bench results.
    var identifier: String { get }
    func respond(to request: AIRequest) async throws -> AIResponse
}

@MainActor
protocol AIKeyStorage {
    func read() throws -> String?
    func replace(_ key: String) throws
    func remove() throws
}

struct AIKeychain: AIKeyStorage {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.plusone.ipad.ai",
         kSecAttrAccount as String: "RouterAI",
         kSecAttrSynchronizable as String: false]
    }

    func read() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8) else { throw AIProviderError.notConfigured }
        return key
    }

    func replace(_ key: String) throws {
        let data = Data(key.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw AIProviderError.notConfigured }
        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw AIProviderError.notConfigured }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AIProviderError.notConfigured }
    }
}

private final class NoAIRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class RouterAIProvider: AIProvider {
    private enum Endpoint: String { case models; case completion = "chat/completions" }
    private static let responseLimit = 512 * 1024
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)
    let identifier = "RouterAI"
    private let credentials: () throws -> (String, String)
    private let transport: Transport
    var onExchange: ((AIUsage?, Bool) -> Void)?
    private var requests: [TimeInterval] = []
    private let now: () -> TimeInterval
    /// The live personality, read on every call so a change applies at once.
    var personalityProvider: () -> PlusikPersonality = { .default }
    /// The owner's optional secondary model. On one transient failure the
    /// provider may switch to it exactly once, then give up to the offline path.
    var fallbackModel: () -> String? = { nil }
    /// Reports the model that actually answered, for honest diagnostics.
    var onModelUsed: ((String) -> Void)?
    /// Reports that the primary model did not answer and the reserve took over.
    var onFallback: ((String) -> Void)?

    init(credentials: @escaping () throws -> (String, String), transport: Transport? = nil,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.credentials = credentials
        self.now = now
        if let transport { self.transport = transport }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 8
            configuration.timeoutIntervalForResource = 10
            configuration.httpShouldSetCookies = false
            configuration.httpCookieStorage = nil
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: configuration, delegate: NoAIRedirects(), delegateQueue: nil)
            self.transport = {
                let (bytes, response) = try await session.bytes(for: $0)
                guard response.expectedContentLength <= Int64(Self.responseLimit) else {
                    throw AIProviderError.invalidResponse
                }
                var data = Data()
                for try await byte in bytes {
                    guard data.count < Self.responseLimit else { throw AIProviderError.invalidResponse }
                    data.append(byte)
                }
                return (data, response)
            }
        }
    }

    static func validModel(_ model: String) -> Bool {
        !model.lowercased().hasPrefix("sk-") && !model.lowercased().hasPrefix("sk_") &&
            model.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,127}$"#, options: .regularExpression) != nil
    }

    private func send(to endpoint: Endpoint, key: String, body: Data? = nil) async throws -> Data {
        guard !key.isEmpty, key.utf8.count <= 512,
              key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AIProviderError.notConfigured }
        var request = URLRequest(url: URL(string: "https://routerai.ru/api/v1/" + endpoint.rawValue)!)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let pair: (Data, URLResponse)
        do { pair = try await transport(request) }
        catch let error as AIProviderError { throw error }
        catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw AIProviderError.cancelled }
            if error.code == .timedOut { throw AIProviderError.timeout }
            throw AIProviderError.transport("network")
        } catch is CancellationError {
            throw AIProviderError.cancelled
        } catch {
            throw AIProviderError.transport("network")
        }
        try Task.checkCancellation()
        guard let http = pair.1 as? HTTPURLResponse, http.url == request.url,
              pair.0.count <= Self.responseLimit else { throw AIProviderError.invalidResponse }
        switch http.statusCode {
        case 200..<300: return pair.0
        case 401, 403: throw AIProviderError.authorization
        case 402: throw AIProviderError.quotaExceeded
        case 404 where endpoint == .completion: throw AIProviderError.modelUnavailable
        case 429: throw AIProviderError.rateLimited(retryAfter: nil)
        default: throw AIProviderError.transport("http")
        }
    }

    func questions(category: Int, past: [String]) async throws -> ([String], AIUsage) {
        let categories = PartyGame.conversation.categories
        let (key, model) = try credentials()
        guard categories.indices.contains(category), Self.validModel(model), key != model else { throw AIProviderError.notConfigured }
        let current = now()
        requests.removeAll { current - $0 >= 60 }
        guard requests.count < 8 else { throw AIProviderError.rateLimited(retryAfter: nil) }
        let avoid = past.suffix(12).map { TableRound.terms($0).sorted().prefix(4).joined(separator: " ") }.joined(separator: "; ")
        let prompt = """
        Составь пять живых вопросов на русском для взрослой компании, категория «\(categories[category])».
        Пять разных тем и формулировок. Никаких заданий, секретов, интимных подробностей и персональных данных.
        В каждом вопросе до 150 знаков и один знак вопроса в конце. Верни только JSON-массив пяти строк.
        """
        let body = try JSONSerialization.data(withJSONObject: ["model": model, "max_tokens": 480, "stream": false,
            "messages": [["role":"system","content":prompt],["role":"user","content":"Не повторяй эти темы: " + avoid]]] as [String: Any])
        var usage: AIUsage?
        var success = false
        requests.append(current)
        defer { onExchange?(usage,success) }
        let data = try await send(to: .completion, key: key, body: body)
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String:Any] else { throw AIProviderError.invalidResponse }
        if let counts = response["usage"] as? [String:Any], let input = counts["prompt_tokens"] as? Int, let output = counts["completion_tokens"] as? Int {
            usage = AIUsage(promptTokens: min(10_000_000,max(0,input)), completionTokens: min(10_000_000,max(0,output)))
        }
        guard let choice = (response["choices"] as? [[String:Any]])?.first,
              (choice["finish_reason"] as? String ?? "stop") == "stop",
              let message = choice["message"] as? [String:Any], let raw = message["content"] as? String,
              raw.utf8.count <= 4096, !raw.contains(key),
              let lines = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) else { return ([],usage ?? .zero) }
        success = lines.count == 5 && lines.allSatisfy(TableRound.safe) && Set(lines).count == 5
        return (lines,usage ?? .zero)
    }

    func models() async throws -> [String] {
        struct Catalog: Decodable {
            struct Entry: Decodable { let id: String }
            let data: [Entry]
        }
        let (key, _) = try credentials()
        let data = try await send(to: .models, key: key)
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else {
            throw AIProviderError.invalidResponse
        }
        return Set(catalog.data.map(\.id).filter(Self.validModel)).sorted()
    }

    func respond(to request: AIRequest) async throws -> AIResponse {
        let (key, model) = try credentials()
        guard Self.validModel(model), model != key else { throw AIProviderError.notConfigured }
        let current = now()
        requests.removeAll { current - $0 >= 60 }
        guard requests.count < 8 else { throw AIProviderError.rateLimited(retryAfter: nil) }
        let started = ProcessInfo.processInfo.systemUptime
        let messages = Self.messages(for: request, personality: personalityProvider())
        guard messages.allSatisfy({ $0["content"]?.contains(key) != true }) else {
            throw AIProviderError.contentFiltered
        }
        do {
            let response = try await exchange(request: request, messages: messages, key: key, model: model,
                                              started: started, current: current)
            onModelUsed?(model)
            return response
        } catch let error as AIProviderError where error.isRetryable {
            // One controlled switch to the owner's secondary model, then the
            // offline path. A quota, filter or authorization failure is never
            // retried, so no failure ever buys an expensive repeat.
            guard let secondary = fallbackModel(), Self.validModel(secondary),
                  secondary != model, secondary != key else { throw error }
            var switched = try await exchange(request: request, messages: messages, key: key, model: secondary,
                                              started: started, current: current)
            switched.fromFallback = true
            onFallback?(model)
            onModelUsed?(secondary)
            return switched
        }
    }

    /// The model-independent message list: the +ONE v11 system contract composed
    /// from the live personality, plus the bounded context projection.
    static func messages(for request: AIRequest, personality: PlusikPersonality) -> [[String: String]] {
        let kinds = request.allowedActions.map(\.rawValue).sorted().joined(separator: ", ")
        var messages = [["role": "system", "content": PlusikVoice.systemPrompt(personality, allowedKinds: kinds)]]
        if request.dialogueOnly {
            messages[0]["content"] = PlusikVoice.dialoguePrompt(personality)
        }
        if request.allowedActions.contains(.musicSelection) {
            messages[0]["content", default: ""] += "\n\n" + PlusikVoice.musicSelectionAddendum()
        }
        if let current = request.context.currentTrack {
            messages.append(["role": "user", "content": "Текущая композиция: " + String(current.prefix(180))])
        }
        // AI-001: a compact, bounded company state so the model reasons about the
        // real evening (who is here, what is queued, tastes) instead of guessing.
        if let state = request.context.stateText {
            messages.append(["role": "user", "content": String(state.prefix(600))])
        }
        for turn in request.context.turns.suffix(6) {
            messages.append(["role": turn.role == .person ? "user" : "assistant", "content": String(turn.text.prefix(400))])
        }
        messages.append(["role": "user", "content": String(request.phrase.prefix(600))])
        return messages
    }

    /// One network attempt for one model. Extracted so the single controlled
    /// fallback reuses the exact same prompt and parsing.
    private func exchange(request: AIRequest, messages: [[String: String]], key: String, model: String,
                          started: Double, current: TimeInterval) async throws -> AIResponse {
        let ceiling = request.allowedActions.contains(.musicSelection) ? 768 : 384
        let outputLimit = max(16, min(request.maxCompletionTokens, ceiling))
        let payload: [String: Any] = [
            "model": model, "messages": messages, "max_tokens": outputLimit, "stream": false
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        var usage: AIUsage?
        var successful = false
        defer { onExchange?(usage, successful) }
        requests.append(current)
        let data = try await send(to: .completion, key: key, body: body)
        struct Completion: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message
                let finish_reason: String?
            }
            struct Tokens: Decodable { let prompt_tokens: Int; let completion_tokens: Int }
            let choices: [Choice]
            let usage: Tokens?
        }
        struct Plan: Decodable {
            let kind: AIActionKind
            let text: String?
            let query: String?
            let selection: MusicSelection?
        }
        guard let completion = try? JSONDecoder().decode(Completion.self, from: data) else {
            throw AIProviderError.invalidResponse
        }
        usage = completion.usage.map {
            AIUsage(promptTokens: max(0, min($0.prompt_tokens, 10_000_000)),
                    completionTokens: max(0, min($0.completion_tokens, 10_000_000)))
        }
        switch completion.choices.first?.finish_reason {
        case "length": throw AIProviderError.truncatedResponse
        case "content_filter": throw AIProviderError.contentFiltered
        case "stop", nil: break
        default: throw AIProviderError.invalidResponse
        }
        guard let raw = completion.choices.first?.message.content,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AIProviderError.emptyResponse }
        guard raw.utf8.count <= 8192, !raw.contains(key) else { throw AIProviderError.invalidResponse }
        if request.dialogueOnly && Self.planJSON(raw) == nil {
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("\""), let plain = try? JSONDecoder().decode(String.self, from: Data(text.utf8)),
               !plain.contains(key), !plain.contains("{"), !plain.contains("[") {
                text = plain.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !text.isEmpty, !SpokenReply.resemblesPayload(text),
                  !text.hasPrefix("\""), !text.contains("\\"), !text.contains("```") else {
                throw AIProviderError.malformedJSON
            }
            let action = AIAction.answer(String(text.prefix(425)))
            guard case .success = ActionValidator().validate([action], allowed: request.allowedActions) else {
                throw AIProviderError.invalidResponse
            }
            successful = true
            let markdown = text.contains("*") || text.contains("`") || text.hasPrefix("#")
            return AIResponse(text: "", plan: [action], usage: usage ?? .zero, modelID: model,
                              latencyMilliseconds: Int((ProcessInfo.processInfo.systemUptime - started) * 1000),
                              format: markdown ? .markdown : .plain)
        }
        guard let content = Self.planJSON(raw) else {
            if (try? JSONDecoder().decode(String.self, from: Data(raw.utf8))) != nil { throw AIProviderError.encodedAction }
            throw AIProviderError.malformedJSON
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(content.utf8)) else {
            throw AIProviderError.badSyntax
        }
        guard let object = parsed as? [String: Any], let name = object["kind"] as? String else { throw AIProviderError.invalidResponse }
        guard let kind = AIActionKind(rawValue: name), request.allowedActions.contains(kind) else {
            throw AIProviderError.unsupportedAction
        }
        let keys = Set(object.keys)
        switch kind {
        case .answer, .clarify: guard keys == ["kind", "text"] else { throw AIProviderError.invalidResponse }
        case .playQuery, .queueQuery: guard keys == ["kind", "query"] else { throw AIProviderError.invalidResponse }
        case .musicSelection:
            guard keys == ["kind", "selection"], let selection = object["selection"] as? [String: Any],
                  (["kind", "label", "candidates"] as Set<String>).isSubset(of: Set(selection.keys)),
                  Set(selection.keys).isSubset(of: ["kind", "label", "candidates", "relatedArtists"]),
                  let candidates = selection["candidates"] as? [[String: Any]],
                  candidates.allSatisfy({ Set($0.keys) == ["title", "artist"] }) else { throw AIProviderError.invalidResponse }
        default: guard keys == ["kind"] else { throw AIProviderError.invalidResponse }
        }
        guard let plan = try? JSONDecoder().decode(Plan.self, from: Data(content.utf8)) else {
            throw AIProviderError.invalidResponse
        }
        if request.dialogueOnly {
            guard plan.kind == .answer || plan.kind == .clarify,
                  let text = plan.text, !SpokenReply.resemblesPayload(text) else { throw AIProviderError.invalidResponse }
        }
        let action: AIAction
        switch plan.kind {
        case .playQuery: action = .playQuery(plan.query ?? "")
        case .queueQuery: action = .queueQuery(plan.query ?? "")
        case .musicSelection:
            guard let selection = plan.selection else { throw AIProviderError.invalidResponse }
            action = .musicSelection(selection)
        case .answer: action = .answer(String((plan.text ?? "").prefix(425)))
        case .clarify: action = .clarify(String((plan.text ?? "").prefix(300)))
        case .startMusic: action = .startMusic
        case .next: action = .next
        case .previous: action = .previous
        case .pause: action = .pause
        case .resume: action = .resume
        case .like: action = .like
        case .dislike: action = .dislike
        case .noAction: action = .noAction
        }
        guard case .success = ActionValidator().validate([action], allowed: request.allowedActions) else {
            throw AIProviderError.unsupportedAction
        }
        successful = true
        return AIResponse(text: "", plan: [action], usage: usage ?? .zero, modelID: model,
                          latencyMilliseconds: Int((ProcessInfo.processInfo.systemUptime - started) * 1000))
    }

    static func planJSON(_ raw: String) -> String? {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        // One redundant JSON string layer is tolerated for conversation only.
        if text.hasPrefix("\""), let inner = try? JSONDecoder().decode(String.self, from: Data(text.utf8)),
           let object = try? JSONSerialization.jsonObject(with: Data(inner.utf8)) as? [String: Any],
           let kind = object["kind"] as? String, ["answer", "clarify"].contains(kind),
           Set(object.keys) == ["kind", "text"], object["text"] is String {
            return inner
        }
        if text.hasPrefix("{"), text.hasSuffix("}") { return text }
        guard text.hasSuffix("\n```"), let newline = text.firstIndex(of: "\n") else { return nil }
        let header = text[..<newline].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard header == "```json" || header == "```" else { return nil }
        let plan = text[text.index(after: newline)...].dropLast(3).trimmingCharacters(in: .whitespacesAndNewlines)
        return plan.hasPrefix("{") && plan.hasSuffix("}") ? plan : nil
    }
}

struct BYOKUsage: Codable {
    var requests = 0
    var failures = 0
    var input = 0
    var output = 0
    var reported = 0

    mutating func record(_ usage: AIUsage?, success: Bool) {
        requests += 1
        if !success { failures += 1 }
        if let usage {
            reported += 1
            input += usage.promptTokens
            output += usage.completionTokens
        }
    }

    var summary: String {
        "Запросов: \(requests), успешно: \(requests - failures), с ошибкой: \(failures). Токены: \(input) вход / \(output) выход (данные для \(reported) из \(requests))."
    }
}

@MainActor
final class AISettings: ObservableObject {
    private let keys: AIKeyStorage
    private let defaults: UserDefaults
    private let transport: RouterAIProvider.Transport?
    private let monthlyPrefix = "plusone.ai.usage."
    @Published private(set) var hasKey = false
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: "plusone.ai.enabled")
            if oldValue != enabled && !enabled { cancelCheck(); onCredentialsChange?() }
        }
    }
    @Published var model: String {
        didSet {
            defaults.set(RouterAIProvider.validModel(model) ? model : "", forKey: "plusone.ai.model")
            if oldValue != model { cancelCheck(); onCredentialsChange?() }
        }
    }
    /// The optional secondary model (owner's reserve). Empty means "no switch".
    @Published var fallbackModel: String {
        didSet {
            defaults.set(RouterAIProvider.validModel(fallbackModel) ? fallbackModel : "", forKey: "plusone.ai.fallbackModel")
            if oldValue != fallbackModel { cancelCheck(); onCredentialsChange?() }
        }
    }
    /// The live character, profanity and initiative. Read fresh by the provider
    /// so a change applies without a rebuild or restart.
    @Published private(set) var personality: PlusikPersonality = .default
    /// The model that actually answered the last call, for honest diagnostics.
    @Published private(set) var activeModel = ""
    /// Why the reserve took over, when it did.
    @Published private(set) var fallbackReason = ""
    @Published private(set) var models: [String] = []
    @Published private(set) var status = ""
    @Published private(set) var checking = false
    @Published private(set) var recentModels: [String] = []
    @Published private(set) var sessionUsage = BYOKUsage()
    @Published private(set) var monthUsage = BYOKUsage()
    private var checkID: UUID?
    private var checkTask: Task<Void, Never>?
    var onCredentialsChange: (() -> Void)?

    init(keys: AIKeyStorage? = nil, defaults: UserDefaults = .standard,
         transport: RouterAIProvider.Transport? = nil) {
        self.keys = keys ?? AIKeychain()
        self.defaults = defaults
        self.transport = transport
        enabled = defaults.bool(forKey: "plusone.ai.enabled")
        model = defaults.string(forKey: "plusone.ai.model") ?? ""
        fallbackModel = defaults.string(forKey: "plusone.ai.fallbackModel") ?? ""
        personality = PersonalityStore.load(from: defaults)
        recentModels = Array((defaults.stringArray(forKey: "plusone.ai.recentModels") ?? []).filter(RouterAIProvider.validModel).prefix(5))
        if let data = defaults.data(forKey: monthKey) {
            monthUsage = (try? JSONDecoder().decode(BYOKUsage.self, from: data)) ?? BYOKUsage()
        }
        hasKey = (try? self.keys.read()) != nil
    }

    private var monthKey: String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: Date())
        return monthlyPrefix + "\(parts.year ?? 0)-\(parts.month ?? 0)"
    }

    lazy var provider: RouterAIProvider = {
        let provider = RouterAIProvider(credentials: { [weak self] in
            guard let self, let key = try self.keys.read() else { throw AIProviderError.notConfigured }
            return (key, self.model)
        }, transport: transport)
        provider.onExchange = { [weak self] usage, ok in self?.record(usage, success: ok) }
        provider.personalityProvider = { [weak self] in self?.personality ?? .default }
        provider.fallbackModel = { [weak self] in
            guard let self, self.enabled, RouterAIProvider.validModel(self.fallbackModel) else { return nil }
            return self.fallbackModel
        }
        provider.onModelUsed = { [weak self] id in self?.activeModel = id }
        provider.onFallback = { [weak self] primary in
            self?.fallbackReason = "Основная модель \(PlusikModelCatalog.title(primary)) не ответила. Отвечала резервная."
        }
        return provider
    }()

    /// The model that should be shown as active: the one that last answered, or
    /// the selected primary before the first successful call.
    var activeModelLabel: String {
        activeModel.isEmpty ? (model.isEmpty ? "не выбрана" : PlusikModelCatalog.title(model)) : PlusikModelCatalog.title(activeModel)
    }

    func setCharacter(_ value: PlusikCharacter) { personality.character = value; PersonalityStore.save(personality, to: defaults) }
    func setProfanity(_ value: PlusikProfanity) { personality.profanity = value; PersonalityStore.save(personality, to: defaults) }
    func setInitiative(_ value: Int) { personality.initiative = InitiativeLevel.percent(value); PersonalityStore.save(personality, to: defaults) }
    func applyPersonality(_ value: PlusikPersonality) { personality = value; PersonalityStore.save(value, to: defaults) }

    var configured: Bool { enabled && hasKey && RouterAIProvider.validModel(model) }

    func save(_ draft: String) {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 512,
              value.utf8.allSatisfy({ (33...126).contains($0) }) else {
            status = "Введи корректный ключ RouterAI."
            return
        }
        cancelCheck()
        do { try keys.replace(value); onCredentialsChange?(); hasKey = true; models = []; status = "Ключ сохранён." }
        catch { status = "Не удалось сохранить ключ в Связке ключей." }
    }

    func remove() {
        cancelCheck()
        do { try keys.remove(); onCredentialsChange?(); hasKey = false; models = []; status = "Ключ удалён." }
        catch { status = "Не удалось удалить ключ." }
    }

    func cancelCheck() {
        checkID = nil
        checkTask?.cancel()
        checkTask = nil
        checking = false
    }

    func check() {
        guard hasKey, !checking else { return }
        let id = UUID()
        checkID = id
        checking = true
        status = "Проверяю доступ к каталогу RouterAI."
        checkTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.checkID == id { self.checking = false; self.checkID = nil } }
            do {
                let models = try await self.provider.models()
                guard self.checkID == id else { return }
                self.models = models
                self.status = models.contains(self.model) ? "Модель есть в каталоге."
                    : "Каталог загружен. Выбери модель или введи идентификатор вручную."
            } catch {
                guard self.checkID == id else { return }
                self.status = Self.userMessage((error as? AIProviderError)?.category ?? "transport")
            }
        }
    }

    func checkModel() {
        guard configured, !checking else { return }
        let id = UUID()
        checkID = id
        checking = true
        status = "Проверяю выбранную модель."
        checkTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.checkID == id { self.checking = false; self.checkID = nil } }
            var probe = AIRequest.host("Ответь одним словом: «Готово».", allowedActions: [.answer])
            probe.maxCompletionTokens = 32
            do {
                _ = try await self.provider.respond(to: probe)
                guard self.checkID == id else { return }
                self.status = "Выбранная модель ответила."
            } catch {
                guard self.checkID == id else { return }
                self.status = Self.userMessage((error as? AIProviderError)?.category ?? "transport")
            }
        }
    }

    private func record(_ usage: AIUsage?, success: Bool) {
        if success, RouterAIProvider.validModel(model) {
            recentModels = Array(([model] + recentModels.filter { $0 != model }).prefix(5))
            defaults.set(recentModels, forKey: "plusone.ai.recentModels")
        }
        sessionUsage.record(usage, success: success)
        let key = monthKey
        var month = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(BYOKUsage.self, from: $0) } ?? BYOKUsage()
        month.record(usage, success: success)
        monthUsage = month
        if let data = try? JSONEncoder().encode(month) { defaults.set(data, forKey: key) }
    }

    static func filteredModels(_ models: [String], search: String) -> [String] {
        let filter = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return Array(models.lazy.filter { filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) }.prefix(30))
    }

    static func userMessage(_ reason: String) -> String {
        switch reason {
        case "authorization": return "RouterAI отклонил ключ. Проверь его в настройках."
        case "not-configured": return "Для сложных запросов нужен ключ и выбранная модель RouterAI."
        case "model-disabled": return "Облачный ИИ выключен. Музыкальные команды работают локально."
        case "model-unavailable": return "Выбранная модель недоступна. Проверь идентификатор в каталоге."
        case "invalid-response": return "Формат ответа модели оказался неожиданным."
        case "empty-response": return "Модель вернула пустой ответ."
        case "malformed-json": return "Не удалось прочитать структуру ответа модели."
        case "truncated-response": return "Ответ модели оборвался до завершения."
        case "unsupported-action": return "Модель предложила действие, которое Плюсик не поддерживает."
        case "rate-limited": return "RouterAI временно ограничил запросы. Попробуй позже."
        case "quota-exceeded": return "Проверь баланс RouterAI."
        case "timeout": return "RouterAI не успел ответить."
        default: return "RouterAI сейчас недоступен. Музыкальные команды работают локально."
        }
    }
}
