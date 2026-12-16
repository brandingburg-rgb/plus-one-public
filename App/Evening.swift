import SwiftUI
import PhotosUI

struct EveningGuest: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var avatar = ""
    var era = ""
    var artists = ""
    var excluded = ""
    var memory = false
    var note = ""

    static let avatars = ["male", "female"].flatMap { gender in
        (1...3).map { "avatar-\(gender)-0\($0)" }
    }
    static let fields: Set<String> = ["id","name","avatar","era","artists","excluded","memory","note"]
    var valid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.count <= 40 &&
        (avatar.isEmpty || Self.avatars.contains(avatar)) && era.count <= 32 &&
        artists.count <= 150 && excluded.count <= 150 && note.count <= 300 &&
        (memory || (era + artists + excluded + note).isEmpty)
    }
    var permanent: Self {
        memory ? self : Self(id: id, name: name, avatar: avatar)
    }
}

struct EveningRoster: Equatable {
    static let storageKey = "plusone.profiles.1"
    var profiles: [EveningGuest] = []
    var guests: [EveningGuest] = []
    var photos: [UUID: Data] = [:]
    var selected: UUID?
    var active = false
    private var serial = 0
    var current: EveningGuest? { guests.first { $0.id == selected } }

    static func restore(_ defaults: UserDefaults = .standard) -> Self {
        var result = Self()
        if let data = defaults.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode([EveningGuest].self, from: data),
           valid(saved) { result.profiles = saved }
        return result
    }
    static func valid(_ saved: [EveningGuest]) -> Bool {
        saved.count <= 24 && Set(saved.map(\.id)).count == saved.count && saved.allSatisfy(\.valid)
    }
    func persist(_ defaults: UserDefaults = .standard) {
        guard Self.valid(profiles), let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
    mutating func add() {
        repeat { serial += 1 } while guests.contains { $0.name == "Гость \(serial)" }
        join(EveningGuest(name: "Гость \(serial)"))
    }
    mutating func join(_ guest: EveningGuest) {
        if !guests.contains(where: { $0.id == guest.id }) { guests.append(guest) }
        selected = guest.id
        active = true
    }
    mutating func save(_ guest: EveningGuest) {
        guard guest.permanent.valid else { return }
        if let i = profiles.firstIndex(where: { $0.id == guest.id }) { profiles[i] = guest.permanent }
        else if profiles.count < 24 { profiles.append(guest.permanent) }
    }
    mutating func remove(_ id: UUID) {
        guests.removeAll { $0.id == id }
        photos[id] = nil
        if selected == id { selected = guests.first?.id }
    }
    mutating func end() {
        let saved = profiles
        self = Self()
        profiles = saved
    }
    func artists(_ key: KeyPath<EveningGuest, String>) -> Set<String> {
        Set(guests.flatMap { $0[keyPath: key].split(separator: ",").map { MusicRecommender.normalize(String($0)) } }.filter { !$0.isEmpty })
    }
    var recollection: String {
        guard let guest = current else { return "Выбери гостя в верхней панели." }
        let details = [guest.era, guest.artists, guest.note].filter { !$0.isEmpty }.joined(separator: ", ")
        return details.isEmpty ? "Пока знаю только имя — \(guest.name)." : "\(guest.name), помню про \(details.prefix(160))."
    }
}

struct GuestBadge: View {
    let guest: EveningGuest
    let photo: Data?
    var body: some View {
        ZStack {
            Circle().fill(OneDesign.Palette.surface)
            if let photo, let image = UIImage(data: photo) {
                Image(uiImage: image).resizable().scaledToFill()
            } else if guest.avatar.isEmpty {
                Text(guest.name.split(separator: " ").prefix(2).map { String($0.prefix(1)) }.joined().uppercased()).bold()
            } else { Image(guest.avatar).resizable().scaledToFill() }
        }
        .frame(width: 42, height: 42).clipShape(Circle())
        .overlay(Circle().stroke(OneDesign.Palette.accent, lineWidth: 1.5))
        .accessibilityLabel(guest.name)
    }
}

struct EveningPanel: View {
    @Binding var roster: EveningRoster
    @Binding var host: Bool
    let end: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var item: PhotosPickerItem?
    @State private var photoError = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Сегодня с нами") {
                    ForEach(roster.guests) { guest in
                        Button { roster.selected = guest.id } label: {
                            HStack {
                                GuestBadge(guest: guest, photo: roster.photos[guest.id])
                                Text(guest.name)
                                Spacer()
                                if roster.selected == guest.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    Button("Добавить гостя") { roster.add() }.accessibilityIdentifier("guest.add")
                }
                if let guest = roster.current {
                    editor(Binding(get: { roster.guests.first { $0.id == guest.id } ?? guest }, set: { updated in
                        if let i = roster.guests.firstIndex(where: { $0.id == guest.id }) { roster.guests[i] = updated }
                    })).id(guest.id)
                }
                Section("Постоянные профили") {
                    ForEach(roster.profiles) { guest in
                        Button(guest.name) { roster.join(guest) }
                    }
                }
                Toggle("Ведущий вечера", isOn: $host)
                    .onChange(of: host) { _, enabled in if enabled { roster.active = true } }
                if roster.active {
                    Button("Завершить вечер", role: .destructive) { end(); dismiss() }
                }
            }
            .navigationTitle("Гости")
            .toolbar { Button("Готово") { dismiss() } }
        }
    }

    private func editor(_ binding: Binding<EveningGuest>) -> some View {
        let guest = binding.wrappedValue
        let saved = roster.profiles.contains { $0.id == guest.id }
        return Section {
            TextField("Имя", text: binding.name)
            ScrollView(.horizontal) {
                HStack {
                    ForEach([""] + EveningGuest.avatars, id: \.self) { avatar in
                        Button {
                            binding.avatar.wrappedValue = avatar
                            roster.photos[guest.id] = nil
                        } label: {
                            GuestBadge(guest: EveningGuest(name: guest.name, avatar: avatar), photo: nil)
                        }.buttonStyle(.plain)
                    }
                }.padding(3)
            }
            PhotosPicker("Фото только на вечер", selection: $item, matching: .images)
                .task(id: item) {
                    guard let item else { return }
                    defer { if self.item == item { self.item = nil } }
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let image = UIImage(data: data), !Task.isCancelled, roster.selected == guest.id else {
                        if !Task.isCancelled { photoError = true }
                        return
                    }
                    let scale = 96 / max(1, min(image.size.width, image.size.height))
                    let w = image.size.width * scale, h = image.size.height * scale
                    roster.photos[guest.id] = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 96)).jpegData(withCompressionQuality: 0.8) { _ in
                        image.draw(in: CGRect(x: (96-w)/2, y: (96-h)/2, width: w, height: h))
                    }
                    photoError = false
                }
            if photoError { Text("Фото недоступно. Выбери другое.") }
            TextField("Любимая эпоха", text: binding.era)
            TextField("Любимые исполнители через запятую", text: binding.artists)
            TextField("Исключить исполнителей", text: binding.excluded)
            if saved {
                Toggle("Память на этом iPad", isOn: Binding(get: { guest.memory }, set: { enabled in
                    var updated = guest
                    updated.memory = enabled
                    if !enabled {
                        updated = updated.permanent
                        if let index = roster.profiles.firstIndex(where: { $0.id == guest.id }) {
                            roster.profiles[index] = EveningGuest(id: guest.id, name: roster.profiles[index].name, avatar: roster.profiles[index].avatar)
                        }
                    }
                    binding.wrappedValue = updated
                }))
                if guest.memory { TextField("Воспоминание или итог", text: binding.note, axis: .vertical) }
                Button("Удалить профиль", role: .destructive) {
                    roster.profiles.removeAll { $0.id == guest.id }
                    roster.remove(guest.id)
                }
            }
            Button(saved ? "Сохранить изменения" : "Сохранить постоянный профиль") { roster.save(guest) }
                .disabled(!guest.permanent.valid || (!saved && roster.profiles.count >= 24))
            Button("Убрать из компании") { roster.remove(guest.id) }
        } footer: {
            Text("Без памяти сохраняются только имя и фирменный аватар. Для сохранения вкусов включи память и сохрани изменения. Выключение стирает память профиля.")
        }
    }
}

struct SceneArt: View {
    let name: String
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        ZStack {
            Image(name).resizable().scaledToFit().id(name).transition(.opacity)
        }
        .animation(reduce ? nil : .easeInOut(duration: 0.3), value: name)
        .accessibilityHidden(true)
    }
}
