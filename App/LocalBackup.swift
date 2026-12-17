import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct LocalBackup: Codable, Equatable {
    static let limit = 128 * 1024
    let schema: Int
    let queue: [String]
    let favorites: [String]
    let dislikes: [UInt64]
    let duckingPercent: Int
    let followUpSeconds: Int
    let gamesFinished: Int
    var profiles: [EveningGuest]? = nil
    /// The character, profanity and initiative settings (§16). Optional so a
    /// copy made by an older build still decodes.
    var personality: PlusikPersonality? = nil

    enum Invalid: Error { case size, schema, data }

    static func decode(_ data: Data) throws -> LocalBackup {
        guard data.count <= limit else { throw Invalid.size }
        let names = Set(["schema", "queue", "favorites", "dislikes", "duckingPercent", "followUpSeconds", "gamesFinished"])
        let optional = Set(["profiles", "personality"])
        guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Invalid.schema }
        let keys = Set(fields.keys)
        guard keys == names || (keys.isSuperset(of: names) && keys.isSubset(of: names.union(optional))) else {
            throw Invalid.schema
        }
        if let raw = fields["personality"] {
            guard let object = raw as? [String: Any],
                  let character = object["character"] as? String, PlusikCharacter(rawValue: character) != nil,
                  let profanity = object["profanity"] as? String, PlusikProfanity(rawValue: profanity) != nil,
                  let initiative = object["initiative"] as? Int, (0...100).contains(initiative) else { throw Invalid.schema }
        }
        if let raw = fields["profiles"] {
            guard let list = raw as? [[String: Any]], list.allSatisfy({ Set($0.keys) == EveningGuest.fields }) else { throw Invalid.schema }
        }
        let value = try JSONDecoder().decode(Self.self, from: data)
        try value.validate()
        return value
    }

    func encode() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.limit else { throw Invalid.size }
        return data
    }

    private func validate() throws {
        guard EveningRoster.valid(profiles ?? []) else { throw Invalid.data }
        guard schema == 1 else { throw Invalid.schema }
        if let personality { guard (0...100).contains(personality.initiative) else { throw Invalid.data } }
        guard queue.count <= 300, favorites.count <= 500, dislikes.count <= 500,
              (10...40).contains(duckingPercent), duckingPercent.isMultiple(of: 5),
              [5, 10, 15, 20].contains(followUpSeconds), (0...100_000).contains(gamesFinished),
              dislikes.allSatisfy({ $0 > 0 }),
              (queue + favorites).allSatisfy({ $0.utf8.count <= 120 && YandexTrackReference($0)?.shareLink == $0 })
        else { throw Invalid.data }
    }

    static func read(_ url: URL) throws -> LocalBackup {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try decode(handle.read(upToCount: limit + 1) ?? Data())
    }
}

struct BackupDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw LocalBackup.Invalid.data }
        _ = try LocalBackup.decode(data)
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// A narrow adapter for a future authenticated transport. Transport ownership
/// and OAuth registration are external to this type. Its caller cannot
/// provide a path, URL or credential through an imported backup.
struct YandexDiskStorageProvider {
    enum Request { case read(path: String), write(path: String, data: Data) }
    let send: (Request) async throws -> Data

    func restore() async throws -> LocalBackup {
        let data = try await send(.read(path: "app:/plusone-backup.json"))
        try Task.checkCancellation()
        return try LocalBackup.decode(data)
    }

    func backup(_ value: LocalBackup) async throws {
        try Task.checkCancellation()
        _ = try await send(.write(path: "app:/plusone-backup.json", data: value.encode()))
        try Task.checkCancellation()
    }
}

struct LocalBackupView: View {
    let snapshot: () -> LocalBackup
    let apply: (LocalBackup) -> Void
    @State private var document: BackupDocument?
    @State private var candidate: LocalBackup?
    @State private var includeProfiles = false
    @State private var exporting = false
    @State private var importing = false
    @State private var confirming = false
    @State private var message = ""

    var body: some View {
        Form {
            Section("Копия +ONE") {
                Toggle("Включить профили и память в открытый JSON без фото", isOn: $includeProfiles)
                Button("Экспортировать JSON") {
                    do {
                        var copy = snapshot()
                        if !includeProfiles { copy.profiles = nil }
                        document = BackupDocument(data: try copy.encode())
                        exporting = true
                    } catch { message = "Не удалось подготовить копию. Проверь размер очереди и настроек." }
                }
                Button("Импортировать JSON") { importing = true }
                if !message.isEmpty { Text(message) }
            }
            Section("Яндекс Диск") {
                Text("Прямое подключение ждёт регистрации приложения Яндекс OAuth.")
                Text("Через «Файлы» можно выбрать папку, доступную на этом iPad.")
            }
        }
        .navigationTitle("Резервная копия")
        .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                      defaultFilename: "PlusOne-backup") { result in
            message = (try? result.get()) == nil ? "Файл не сохранён." : "Копия сохранена."
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                candidate = try LocalBackup.read(result.get())
                confirming = true
            } catch { message = "Файл не подходит или превышает допустимый размер." }
        }
        .confirmationDialog("Восстановить копию +ONE?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Восстановить") {
                if let candidate { apply(candidate); message = "Копия восстановлена." }
                candidate = nil
            }
            Button("Отмена", role: .cancel) { candidate = nil }
        } message: {
            Text("Очередь и музыкальные предпочтения объединятся. Настройки разговора заменятся настройками из копии. Профили из файла добавятся без замены существующих.")
        }
    }
}
