import Foundation
import SwiftUI

enum PartyGame: String, CaseIterable, Identifiable, Hashable {
    case quiz = "Викторина"
    case charades = "Крокодил"
    case conversation = "Вопросы компании"
    var id: Self { self }

    var rules: String {
        switch self {
        case .quiz: return "Отвечайте по очереди. Правильный ответ приносит очко."
        case .charades: return "Показывай слово жестами. За угаданное до сигнала слово начисляется очко."
        case .conversation: return "Отвечайте по желанию. Любой вопрос можно пропустить."
        }
    }

    var categories: [String] {
        switch self {
        case .quiz: return ["Общие знания", "Кино", "Музыка", "Ностальгия", "Детство и школа",
                            "2000-е", "2010-е", "Интересные факты", "Смешанная подборка"]
        case .charades: return ["Животные", "Профессии", "Предметы"]
        case .conversation: return ["Смешные истории", "Воспоминания", "Необычные вопросы", "Лёгкие дискуссии", "Для пары", "Для друзей"]
        }
    }
}

struct PartyCard: Equatable {
    let text: String
    var choices: [String] = []
    var correct: Int? = nil
    var id: String? = nil
    var explanation: String? = nil

    private struct Bank: Decodable {
        let version: Int
        let questions: [Question]
    }

    private struct Question: Decodable {
        let id, category, difficulty, text, explanation, source: String
        let answers: [String]
        let correct: Int
    }

    private static let bank: [Question] = {
        guard let resource = Bundle.main.url(forResource: "PartyQuizBank", withExtension: "json"),
              let data = try? Data(contentsOf: resource),
              let bank = try? JSONDecoder().decode(Bank.self, from: data), bank.version == 1 else { return [] }
        return bank.questions.filter {
            $0.answers.indices.contains($0.correct) && (3...4).contains($0.answers.count) &&
                Set($0.answers.map(VoiceIntentParser.normalize)).count == $0.answers.count
        }
    }()

    static func deck(for game: PartyGame, category: Int) -> [PartyCard] {
        let decks: [[PartyCard]]
        switch game {
        case .quiz:
            let keys = ["general", "cinema", "music", "nostalgia", "school", "aughts", "tens", "facts"]
            let questions = keys.indices.contains(category) ? bank.filter { $0.category == keys[category] } : bank
            return questions.map { PartyCard(text: $0.text, choices: $0.answers, correct: $0.correct,
                                             id: $0.id, explanation: $0.explanation) }
        case .charades:
            decks = [["Пингвин", "Осьминог", "Бобёр", "Жираф", "Кенгуру", "Павлин"],
                     ["Повар", "Фотограф", "Водолаз", "Дирижёр", "Почтальон", "Астронавт"],
                     ["Зонт", "Бинокль", "Тёрка", "Чемодан", "Пылесос", "Будильник"]]
                .map { $0.map { PartyCard(text: $0) } }
        case .conversation:
            guard TableRound.bank.indices.contains(category) else { return [] }
            return TableRound.bank[category].map { PartyCard(text: $0) }
        }
        return decks.indices.contains(category) ? decks[category] : []
    }

    func shuffledChoices() -> Self {
        guard let correct else { return self }
        let order = choices.indices.shuffled()
        var card = self
        card.choices = order.map { choices[$0] }
        card.correct = order.firstIndex(of: correct)
        return card
    }

    var spokenQuestion: String {
        let options = choices.enumerated().map { "Вариант \($0.offset + 1). \($0.element)." }
        return ([text] + options).joined(separator: " ")
    }

    func voiceChoice(_ phrase: String) -> Int? {
        let value = VoiceIntentParser.normalize(phrase)
        let ordinals = ["первый", "второй", "третий", "четвертый"]
        let letters = ["а", "б", "в", "г"]
        if let index = ordinals.firstIndex(where: { value == $0 || value == $0 + " вариант" }),
           choices.indices.contains(index) { return index }
        if value.hasPrefix("вариант ") {
            let suffix = String(value.dropFirst("вариант ".count))
            let index = letters.firstIndex(of: suffix) ?? Int(suffix).flatMap { (1...4).contains($0) ? $0 - 1 : nil }
            return index.flatMap { choices.indices.contains($0) ? $0 : nil }
        }
        let answer = value.replacingOccurrences(of: #"^(?:правильный )?ответ "#, with: "", options: .regularExpression)
        let numbers = ["пять": "5", "шесть": "6", "семь": "7", "восемь": "8"]
        let normalized = numbers[answer] ?? answer
        let matches = choices.indices.filter {
            let option = VoiceIntentParser.normalize(choices[$0])
            return (numbers[option] ?? option) == normalized
        }
        return matches.count == 1 ? matches.first : nil
    }
}

enum QuizLevel {
    /// An active quiz holds the music at one quiet level — 10% of the player's
    /// own level — for the whole game: between questions, across a track change
    /// and while the host speaks. The level is released only when the quiz is
    /// left or finished.
    static func target(visible: Bool, quiz: Bool, playing: Bool, results: Bool, speaking: Bool) -> Int? {
        guard visible && quiz && (playing || results) else { return nil }
        return 10
    }
}

struct EntertainmentEngine {
    struct Question: Hashable {
        let session: UUID
        let turn: Int
        let id: String
    }
    enum Phase: Equatable { case setup, playing, finished }
    private(set) var phase: Phase = .setup
    private(set) var game: PartyGame = .quiz
    var setupGame: PartyGame = .quiz
    private(set) var deck: [PartyCard] = []
    private(set) var players: [EveningGuest] = []
    private(set) var points: [UUID:Int] = [:]
    private(set) var category = 0
    private(set) var batch: TableRound?
    private(set) var usage = AIUsage.zero
    var scores: [Int] { players.map { points[$0.id,default:0] } }
    var leaders: [EveningGuest] { players.filter { points[$0.id] == scores.max() } }
    var summary: String {
        if game == .conversation { return "Спасибо за разговор!" }
        if leadsTied { return "Ничья! Отличная игра." }
        return "Победа за \(leaders.first?.name ?? "командой")!"
    }
    var leadsTied: Bool { leaders.count > 1 }
    var turnIntro: String {
        guard players.indices.contains(player) else { return "" }
        return players[player].name + (turn.isMultiple(of: 2) ? ", твой ход. " : ", теперь твоя очередь. ")
    }
    private func markShown() {
        if game == .conversation, let card { TableRound.show(card.text,category) }
    }
    private(set) var turn = 0
    private(set) var selection: Int?
    private(set) var deadline: Date?
    private(set) var revealed = false
    private(set) var roundComplete = false
    private var sessionID = UUID()
    private var previousQuestions: [String] = []

    var player: Int { scores.isEmpty ? 0 : turn % scores.count }
    var card: PartyCard? { deck.indices.contains(turn) ? deck[turn] : nil }
    var repeatableQuestion: String? {
        guard phase == .playing, game != .charades else { return nil }
        return card?.spokenQuestion
    }
    var question: Question? {
        roundComplete ? nil : activeQuestion
    }
    var activeQuestion: Question? {
        guard phase == .playing, game == .quiz, let id = card?.id else { return nil }
        return Question(session: sessionID, turn: turn, id: id)
    }

    mutating func start(_ game: PartyGame, category: Int, people: Int, length: Int? = nil, shuffled: Bool = true,
                        participants: [EveningGuest] = [], round: TableRound? = nil, tokens: AIUsage = .zero) {
        guard game.categories.indices.contains(category), people > 0,
              participants.isEmpty || Set(participants.map(\.id)).count == participants.count else { return }
        let chosen = game == .conversation ? (round ?? TableRound.pick(category, past: TableRound.history(category), generated: nil)) : nil
        let cards = chosen?.lines.map { PartyCard(text: $0) } ?? PartyCard.deck(for: game, category: category)
        guard !cards.isEmpty else { return }
        let played = Set(previousQuestions)
        self = EntertainmentEngine()
        self.game = game
        setupGame = game
        self.category = category
        batch = chosen
        usage = tokens
        if game == .conversation { deck = cards }
        else if shuffled {
            let ordered = cards.shuffled()
            let newCards = ordered.filter { $0.id.map { !played.contains($0) } ?? true }
            let recent = ordered.filter { $0.id.map { played.contains($0) } ?? false }
            deck = Array((newCards + recent).prefix(max(1, length ?? cards.count))).map { $0.shuffledChoices() }
        } else {
            deck = Array(cards.prefix(max(1, length ?? cards.count)))
        }
        previousQuestions = Array((played.sorted() + deck.compactMap(\.id)).suffix(40))
        if game != .conversation {
            let roster = participants.isEmpty ? (1...people).map { EveningGuest(name: "Участник \($0)") } : participants
            players = roster.map { EveningGuest(id: $0.id, name: $0.name, avatar: $0.avatar) }
            for p in players { points[p.id] = 0 }
        }
        phase = .playing
        markShown()
    }

    mutating func answer(_ index: Int, expected: Question? = nil) {
        guard phase == .playing, game == .quiz, !roundComplete,
              expected == nil || expected == question,
              let card, card.choices.indices.contains(index) else { return }
        selection = index
        if card.correct == index { points[players[player].id, default: 0] += 1 }
        roundComplete = true
    }

    mutating func reveal() {
        guard game == .charades, phase == .playing, deadline == nil, !roundComplete else { return }
        revealed.toggle()
    }

    mutating func startTimer(now: Date = Date()) {
        guard game == .charades, phase == .playing, deadline == nil, !roundComplete else { return }
        revealed = false
        deadline = now.addingTimeInterval(45)
    }

    mutating func tick(now: Date = Date()) {
        guard let deadline, deadline <= now else { return }
        roundComplete = true
        self.deadline = nil
    }

    mutating func guessed(now: Date = Date()) {
        tick(now: now)
        guard phase == .playing, game == .charades, deadline != nil, !roundComplete else { return }
        points[players[player].id, default: 0] += 1
        deadline = nil
        roundComplete = true
    }

    mutating func advance() {
        guard phase == .playing else { return }
        turn += 1
        selection = nil
        deadline = nil
        revealed = false
        roundComplete = false
        if turn >= deck.count { finish() } else { markShown() }
    }

    mutating func finish() {
        guard phase == .playing else { return }
        deadline = nil
        revealed = false
        phase = .finished
    }

    mutating func openQuizSetup() -> String {
        guard phase != .playing else { return "Игра уже идёт." }
        if phase == .finished { self = EntertainmentEngine() }
        setupGame = .quiz
        return "Открываю викторину. Нажми Начать игру."
    }

    static func requestedGame(_ phrase: String) -> PartyGame? {
        switch phrase {
        case "давай сыграем в викторину", "давай сыграем викторину", "давай викторину", "хочу сыграть в викторину", "хочу поиграть в викторину", "открой викторину", "начни викторину", "запусти викторину": return .quiz
        case "начни крокодила", "запусти крокодила": return .charades
        case "начни вопросы компании", "запусти вопросы компании": return .conversation
        default: return nil
        }
    }
}

struct EntertainmentView: View {
    @Binding var engine: EntertainmentEngine
    let roster: EveningRoster
    let settings: AISettings
    @StateObject private var dealer = TableDealer()
    @State private var omitted = Set<UUID>()
    let speak: (String, EntertainmentEngine.Question?) -> Void
    let stopVoice: () -> Void
    let voiceBusy: () -> Bool
    let waitingForAnswer: Bool
    private var game: PartyGame { engine.setupGame }
    @State private var category = 8
    @State private var people = 2
    @State private var questionCount = 15
    @AppStorage("plusone.games.automaticSpeech") private var automaticSpeech = false
    @AppStorage("plusone.games.automaticAdvance") private var automaticAdvance = true
    @State private var voiceConsent = false
    @State private var askingConsent = false

    private var availableCards: Int { PartyCard.deck(for: game, category: category).count }

    var body: some View {
        ScrollView {
            VStack(alignment: .center, spacing: 10) {
                switch engine.phase {
                case .setup: setup
                case .playing: round
                case .finished: results
                }
            }
            .frame(maxWidth: 930)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("entertainment.screen")
        .tint(OneDesign.Palette.accent)
        .onAppear {
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--review26") { automaticAdvance = false; automaticSpeech = false }
            #endif
            category = engine.phase == .setup ? (game == .quiz ? 8 : 0) : engine.category }
        .onChange(of: engine.setupGame) { _, _ in dealer.cancel() }
        .onDisappear { dealer.cancel(); stopVoice(); voiceConsent = false }
        .confirmationDialog("Включить голосовое ведение?", isPresented: $askingConsent, titleVisibility: .visible) {
            Button("Все согласны · начать") { voiceConsent = true; startGame() }
            Button("Начать без микрофона") { voiceConsent = false; startGame() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("После вопроса микрофон ненадолго откроется для ответа. +ONE не сохраняет аудиозапись.")
        }
        .task(id: engine.roundComplete && automaticAdvance ? engine.activeQuestion : nil) {
            guard engine.roundComplete, automaticAdvance, let question = engine.activeQuestion else { return }
            while voiceBusy() {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
            }
            try? await Task.sleep(for: .milliseconds(2300))
            guard !Task.isCancelled, engine.activeQuestion == question, engine.roundComplete else { return }
            guard !voiceBusy() else { return }
            advanceRound()
        }
    }

    private var chosen: [EveningGuest] { roster.guests.filter { !omitted.contains($0.id) } }

    private var setup: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                ForEach(PartyGame.allCases) { item in
                    Button {
                        engine.setupGame = item
                        category = item == .quiz ? 8 : 0
                    } label: {
                        VStack(spacing: 4) {
                            SceneArt(name: item == .quiz ? "mascot_host" : item == .charades ? "mascot_surprised" : "mascot_party")
                                .frame(height: 74)
                            Text(item.rawValue).oneType(.control)
                            Text(item == .quiz ? "Проверь эрудицию" : item == .charades ? "Объясни без слов" : "Пять тем для беседы")
                                .font(.caption)
                        }.frame(maxWidth: .infinity).padding(10)
                        .background(OneDesign.Palette.surfaceWine.opacity(game == item ? 1 : 0.5), in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(game == item ? OneDesign.Palette.accent : .clear))
                    }.buttonStyle(.plain).accessibilityIdentifier("game." + item.rawValue)
                }
            }
            HStack {
                Picker("Категория", selection: $category) {
                    ForEach(Array(game.categories.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
                }.pickerStyle(.menu)
                if game == .quiz {
                    Picker("Вопросов", selection: $questionCount) {
                        ForEach([10,15,20,30], id: \.self) { count in
                            Text("\(count) вопросов").tag(count).disabled(count > availableCards)
                        }
                    }
                    Text("Доступно \(availableCards)").font(.caption)
                }
            }
            if game != .conversation {
                if roster.guests.isEmpty {
                    Stepper("Участников: \(people)", value: $people, in: 1...6).frame(maxWidth: 320)
                } else {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(roster.guests) { guest in
                                Button {
                                    if !omitted.insert(guest.id).inserted { omitted.remove(guest.id) }
                                } label: {
                                    GuestBadge(guest: guest, photo: roster.photos[guest.id])
                                    Label(guest.name, systemImage: omitted.contains(guest.id) ? "circle" : "checkmark.circle.fill")
                                }.buttonStyle(.plain)
                            }
                        }.padding(4)
                    }
                }
            }
            if game == .quiz {
                HStack(spacing: 24) {
                    Toggle("Голосовой ведущий", isOn: $automaticSpeech)
                    Toggle("Автопереход", isOn: $automaticAdvance)
                }.frame(maxWidth: 560)
            }
            if game == .conversation && settings.configured {
                Text("Один запрос к выбранной модели на пять вопросов. При недоступности — локальные вопросы.").font(.caption)
            }
            Button(dealer.loading ? "Подбираю вопросы…" : "Начать игру") {
                if game == .quiz && automaticSpeech { askingConsent = true }
                else { startGame() }
            }
            .buttonStyle(.borderedProminent).foregroundStyle(OneDesign.Palette.onAccent)
            .controlSize(.large).accessibilityIdentifier("entertainment.start")
            .disabled(availableCards == 0 || (game != .conversation && !roster.guests.isEmpty && chosen.isEmpty))
        }.disabled(dealer.loading)
        .onChange(of: game) { _, next in category = next == .quiz ? 8 : 0 }
    }

    private var scoreboard: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(engine.players) { guest in
                    HStack {
                        GuestBadge(guest: guest, photo: roster.photos[guest.id])
                        Text("\(guest.name) · \(engine.points[guest.id,default:0])")
                    }.padding(6).background(OneDesign.Palette.surfaceWine, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(engine.players[engine.player].id == guest.id ? OneDesign.Palette.accent : .clear, lineWidth: 2))
                }
            }.padding(3)
        }
    }

    @ViewBuilder private var round: some View {
        if let card = engine.card {
            HStack {
                Text(engine.game.rawValue).oneType(.control)
                Spacer()
                Text("Вопрос \(engine.turn + 1) из \(engine.deck.count)").monospacedDigit()
                if engine.game != .charades {
                    Button("Повторить") { stopVoice(); speak(card.spokenQuestion, voiceConsent ? engine.question : nil) }
                }
            }
            ProgressView(value: Double(engine.turn + 1), total: Double(engine.deck.count))
            if engine.game != .conversation { scoreboard }
            if engine.game == .charades {
                if engine.revealed { Text(card.text).font(.largeTitle.bold()) }
                if let deadline = engine.deadline { Text(timerInterval: Date()...max(Date(), deadline), countsDown: true).font(.largeTitle.monospacedDigit()) }
                if engine.deadline == nil && !engine.roundComplete {
                    Button(engine.revealed ? "Скрыть слово" : "Показать слово") { engine.reveal() }
                    Button("Запустить таймер") { engine.startTimer() }
                }
                if engine.deadline != nil { Button("Угадали") { engine.guessed() } }
            } else {
                Text(card.text).oneType(.screenTitle).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("game.question")
                if waitingForAnswer { Text("Жду ваш ответ").accessibilityIdentifier("entertainment.waiting") }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12)], spacing: 12) {
                    ForEach(card.choices.indices, id: \.self) { index in answerButton(card, index: index) }
                }
                if engine.roundComplete, let explanation = card.explanation { Text(explanation).font(.callout) }
            }
            HStack {
                if !engine.roundComplete { Button("Пропустить") { advanceRound() } }
                if engine.roundComplete || engine.game == .conversation {
                    Button(engine.game == .charades ? "Следующий раунд" : "Следующий вопрос") { advanceRound() }
                }
                Spacer()
                Button("Завершить игру") { stopVoice(); engine.finish(); announce() }.accessibilityIdentifier("entertainment.finish")
            }.controlSize(.large)
        }
    }

    private func answerButton(_ card: PartyCard, index: Int) -> some View {
        let correct = engine.roundComplete && index == card.correct
        let wrong = engine.roundComplete && engine.selection == index && !correct
        return Button {
            guard !engine.roundComplete else { return }
            stopVoice()
            engine.answer(index)
            if voiceConsent, let valid = card.correct {
                speak(index == valid ? "Верно!" : "Верный вариант — \(card.choices[valid]).", nil)
            }
        } label: {
            Label(card.choices[index], systemImage: correct ? "checkmark.circle.fill" : wrong ? "xmark.circle.fill" : "circle")
                .oneType(.body).foregroundStyle(OneDesign.Palette.textPrimary)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .padding(8)
                .background(correct ? Color.green.opacity(0.42) : wrong ? Color.red.opacity(0.46) : OneDesign.Palette.surfaceWine, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(engine.selection == index ? OneDesign.Palette.accent : OneDesign.Palette.border))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("game.choice.\(index)")
        .accessibilityValue(correct ? "Правильный ответ" : wrong ? "Выбран неверно" : "")
        .allowsHitTesting(!engine.roundComplete)
    }

    private func announce(withRules: Bool = false) {
        guard voiceConsent || engine.game == .conversation else { return }
        if engine.phase == .finished { speak(engine.summary, nil); voiceConsent = false; return }
        guard let question = engine.repeatableQuestion else { return }
        speak((withRules ? engine.game.rules + " " : "") + engine.turnIntro + question, engine.question)
    }

    private func startGame() {
        stopVoice()
        if game == .conversation {
            let requested = category
            dealer.start(category: requested, settings: settings) { batch, usage in
                guard engine.setupGame == .conversation, engine.phase != .playing, category == requested else { return }
                engine.start(.conversation, category: requested, people: 1, round: batch, tokens: usage)
                announce()
            }
            return
        }
        var shuffled = true
        #if DEBUG && targetEnvironment(simulator)
        if game == .quiz && ProcessInfo.processInfo.arguments.contains("--review26") { shuffled = false }
        #endif
        engine.start(game, category: category, people: chosen.isEmpty ? people : chosen.count,
                     length: game == .quiz ? questionCount : nil, shuffled: shuffled, participants: chosen)
        announce(withRules: true)
    }

    private func advanceRound() {
        stopVoice()
        engine.advance()
        announce()
    }

    private var results: some View {
        VStack(spacing: 14) {
            Text("Игра завершена").oneType(.screenTitle)
            Text(engine.summary).foregroundStyle(OneDesign.Palette.accent)
            ForEach(engine.players.sorted { engine.points[$0.id,default:0] > engine.points[$1.id,default:0] }) { guest in
                let points = engine.points[guest.id,default:0]
                let rank = 1 + engine.scores.filter { $0 > points }.count
                HStack {
                    Text("\(rank) место")
                    GuestBadge(guest: guest, photo: roster.photos[guest.id])
                    Text(guest.name)
                    Spacer()
                    Text("\(points) очк.")
                }.padding(10).background(rank == 1 ? OneDesign.Palette.surfaceWine : .clear, in: RoundedRectangle(cornerRadius: 12))
            }
            HStack {
                Button(engine.game == .conversation ? "Ещё 5 вопросов" : "Сыграть снова") {
                    if engine.game == .quiz && automaticSpeech { askingConsent = true } else { startGame() }
                }.disabled(dealer.loading)
                Button("К списку игр") { dealer.cancel(); stopVoice(); engine = EntertainmentEngine(); category = 8; voiceConsent = false }
            }
        }.frame(maxWidth: 580)
    }
}

struct TableRound {
    let lines: [String]
    let source: String
    let rejected: Int
    static let bank: [[String]] = [
  [
    "Когда ты уверенно пошёл совсем не туда?",
    "Какую фразу автозамена превратила в шедевр?",
    "Какое блюдо удалось спасти вопреки рецепту?",
    "Какая шутка случайно стала традицией?",
    "Когда домашний питомец сорвал твои планы?",
    "Какой наряд оказался совсем не по случаю?",
    "Какое слово ты долго произносил неправильно?",
    "Когда попытка починить вещь стала приключением?",
    "Какой подарок пришлось долго объяснять?",
    "Какой танец лучше было бы не снимать?",
    "Какая путаница с датами тебя рассмешила?",
    "Как ты однажды перепутал незнакомца со знакомым?",
    "Когда серьёзное лицо подвело тебя на встрече?",
    "Какой прогноз погоды обернулся комедией?",
    "Что смешного ты когда-то считал взрослой обязанностью?",
    "Какую песню ты годами пел с выдуманным текстом?",
    "Какой совет из интернета закончился фарсом?",
    "Какой сувенир удивил тебя уже дома?",
    "Какой комплимент прозвучал совсем не так, как хотелось?",
    "Какая фраза на иностранном языке поставила тебя в тупик?",
    "Когда техника включилась в самый неожиданный момент?",
    "Какой спор закончился всеобщим хохотом?",
    "Какой твой спортивный рекорд звучит нелепо?",
    "Какой кадр случайно получился лучше постановочного?",
    "Что ты забыл взять в дорогу, хотя собирался неделю?",
    "Когда твой внутренний эксперт оказался неправ?",
    "Какой кулинарный заказ удивил даже официанта?",
    "Как прошла твоя самая странная экскурсия?",
    "Какое объявление ты сначала принял за розыгрыш?",
    "Когда маскировка сюрприза оказалась смешнее самого сюрприза?"
  ],
  [
    "Как пахло лето твоего детства?",
    "Какую первую кассету или пластинку ты помнишь?",
    "В какой двор хочется заглянуть ещё раз?",
    "Какое школьное занятие пролетало незаметно?",
    "Какой праздник ты ждал сильнее дня рождения?",
    "Какая поездка впервые показала тебе другой мир?",
    "Какой вкус исчез из магазинов слишком рано?",
    "Какой звук возвращает тебя на каникулы?",
    "Какой фильм вы пересматривали до дыр?",
    "Какую вещь ты берёг в детстве как сокровище?",
    "Чему тебя научил старший друг?",
    "Какой запах напоминает тебе о первом доме?",
    "Как выглядел твой первый самостоятельный завтрак?",
    "Какую игру вы придумывали на ходу?",
    "Какую старую привычку хочется вернуть?",
    "Как ты слушал музыку до смартфонов?",
    "Какое место в городе изменилось до неузнаваемости?",
    "Какую книгу ты когда-то читал под одеялом?",
    "Какой зимний день вспоминается самым тёплым?",
    "Какая случайная встреча открыла новое увлечение?",
    "Какую передачу нельзя было пропустить?",
    "Как ты потратил первые карманные деньги?",
    "Какой маршрут ты знал наизусть ещё ребёнком?",
    "Что было на стенах твоей комнаты в юности?",
    "Какой концерт тебе особенно запомнился?",
    "Какой школьный ритуал сегодня кажется странным?",
    "Какую моду своей молодости ты готов защищать?",
    "Что ты коллекционировал и почему именно это?",
    "Какой пейзаж из окна до сих пор перед глазами?",
    "Какую добрую фразу из прошлого ты повторяешь сейчас?"
  ],
  [
    "Какой звук ты добавил бы к восходу солнца?",
    "Как бы выглядел музей потерянных вещей твоего города?",
    "Какой предмет в комнате мог бы написать мемуары?",
    "На какой планете ты открыл бы кафе?",
    "Если бы дождь имел вкус, какой бы ты выбрал?",
    "Какой навык ты арендовал бы на сутки?",
    "Какое изобретение стоило бы показать древним грекам?",
    "Какой день недели заслуживает нового названия?",
    "Какой вопрос ты задал бы дереву во дворе?",
    "Что ты поместил бы в капсулу времени для инопланетян?",
    "Как выглядела бы валюта, основанная на добрых делах?",
    "Какой запах подошёл бы твоей любимой мелодии?",
    "Какое животное стало бы отличным мэром?",
    "Куда вела бы секретная дверь в твоей кухне?",
    "Какую эмоцию стоило бы научиться фотографировать?",
    "Какой закон физики ты отключил бы на минуту?",
    "Какую профессию ты придумал бы для привидения?",
    "Какое облако ты заказал бы для личной тени?",
    "Какой предмет ты заменил бы его съедобной копией?",
    "Как выглядел бы чемпионат по отдыху?",
    "Какую надпись ты оставил бы на Луне?",
    "Что бы ты спросил у собственного отражения через двадцать лет?",
    "Какая погода лучше всего описывает твой характер сегодня?",
    "С каким литературным героем ты застрял бы в лифте?",
    "Какой новый праздник достоин выходного дня?",
    "Чем пахла бы библиотека будущего?",
    "Какой сон ты переснял бы как кино?",
    "Какое слово стоит вернуть из забвения?",
    "Какой совет ты дал бы роботу на первом свидании?",
    "Как выглядел бы герб твоего дивана?"
  ],
  [
    "Лучше спланировать отпуск или купить билет в последний момент?",
    "Стоит ли читать книгу после экранизации?",
    "Что важнее в кафе — кухня или атмосфера?",
    "Можно ли считать прогулку полноценной тренировкой?",
    "Какой бытовой прибор давно пора переосмыслить?",
    "Стоит ли возвращать моду на бумажные письма?",
    "Что лучше открывает город — рынок или музей?",
    "Нужно ли досматривать фильм, если начало не зацепило?",
    "Всегда ли сюрприз лучше заранее выбранного подарка?",
    "Где легче придумать идею — в тишине или в толпе?",
    "Что интереснее — научиться новому или довести знакомое до совершенства?",
    "Должен ли у каждого города быть свой цвет?",
    "Можно ли испортить хороший вечер слишком подробным планом?",
    "Что делает песню классикой?",
    "Какое правило этикета сегодня лишнее?",
    "Нужны ли выходным будильники?",
    "Стоит ли оставлять в путешествии день без фотографий?",
    "Какой вид спорта незаслуженно обделён вниманием?",
    "Когда лучше устраивать праздник — утром или вечером?",
    "Важнее удобство кресла или вид из окна?",
    "Какая кухня лучше всего подходит для большой компании?",
    "Что быстрее объединяет людей — игра или общее дело?",
    "Какие вещи интереснее покупать подержанными?",
    "Нужны ли ремейки любимых комедий?",
    "Чем хорош медленный поезд по сравнению с самолётом?",
    "Можно ли научиться хорошему вкусу?",
    "Что приятнее — готовить вместе или по очереди?",
    "Должны ли парки закрываться на ночь?",
    "Когда полезно отказаться от навигатора?",
    "Какой школьный предмет стоило бы добавить взрослым?"
  ],
  [
    "Какую деталь первой встречи ты вспоминаешь с улыбкой?",
    "Какую мою фразу ты теперь используешь сам?",
    "Где нам устроить свидание без подготовки?",
    "Какое блюдо могло бы стать нашим фирменным?",
    "Какой маленький знак внимания особенно поднимает тебе настроение?",
    "Какой наш обычный вечер ты бы повторил?",
    "Какой город стоит открыть вдвоём пешком?",
    "Какую совместную традицию хочется начать этой зимой?",
    "Что у нас неожиданно хорошо получается в команде?",
    "Какую песню ты выбрал бы для титров нашей истории?",
    "Каким был бы наш день без телефонов?",
    "Какой мой талант ты заметил не сразу?",
    "Какую комнату мы бы придумали в доме мечты?",
    "Какую настольную игру стоит освоить вдвоём?",
    "Какой вид из окна нам бы не надоел?",
    "Когда мы в последний раз смеялись до слёз?",
    "Чему мы могли бы научить друг друга за час?",
    "Какой сезон нам особенно идёт?",
    "Что положим в корзину для идеального пикника?",
    "Какое наше фото заслуживает большой рамки?",
    "Кого бы ты пригласил к нам на фантастический ужин?",
    "Какой маршрут стал бы нашей воскресной прогулкой?",
    "Какой фильм хочется впервые посмотреть вместе?",
    "Какая мелочь помогает нам мирно собраться в дорогу?",
    "Какой общий проект можно начать за выходные?",
    "Какому животному подошли бы наши привычки?",
    "Какой смешной девиз подошёл бы нашей паре?",
    "Чем нам заняться вдвоём в дождливый день?",
    "Какой неожиданный подарок впечатлений ты выбрал бы для нас?",
    "Что нам стоит чаще отмечать без повода?"
  ],
  [
    "Какой эпизод нашей компании пора экранизировать?",
    "Как бы называлась наша музыкальная группа?",
    "Куда мы могли бы сорваться на одни выходные?",
    "Какую традицию стоит ввести на каждой встрече?",
    "Кто из нас мог бы вести радиошоу и о чём?",
    "Какое блюдо мы бы приготовили всей компанией?",
    "Какая общая шутка требует пояснения для новичков?",
    "Какое новое хобби нам стоит попробовать вместе?",
    "Какой маршрут ты показал бы друзьям в родном городе?",
    "Какая песня собирает нас на танцполе?",
    "Как выглядела бы наша командная форма?",
    "Какое доброе дело мы могли бы сделать за день?",
    "Какой вечер с друзьями хочется повторить один в один?",
    "Чему ты мог бы научить нашу компанию за пять минут?",
    "Какую роль ты взял бы в нашей экспедиции?",
    "Какой подарок для всей компании ты бы придумал?",
    "Какую фотографию нам нужно сделать сегодня?",
    "Что мы взяли бы на необитаемый остров для развлечения?",
    "Какой турнир мы могли бы устроить дома?",
    "Какой старый способ встречаться стоит вернуть?",
    "Какое место стало бы нашей тайной штаб-квартирой?",
    "Кого из вымышленных героев мы приняли бы в компанию?",
    "Какой фильм описывает наши совместные приключения?",
    "Что особенно помогает нам не терять связь?",
    "Какой сюрприз мы могли бы устроить друг другу без денег?",
    "Какое название подошло бы нашему кафе?",
    "Какой совет ты дал бы новому участнику компании?",
    "Какой день из общей истории заслуживает годовщины?",
    "Какой вопрос нам давно стоило обсудить за чаем?",
    "Что каждый из нас мог бы привнести в совместный подкаст?"
  ]
]

    static func history(_ category: Int, _ db: UserDefaults = .standard) -> [String] {
        db.stringArray(forKey: "plusone.table.v1.\(category)") ?? []
    }
    static func show(_ line: String, _ category: Int, _ db: UserDefaults = .standard) {
        let old = history(category, db)
        guard old.last != line else { return }
        db.set(Array((old + [line]).suffix(50)), forKey: "plusone.table.v1.\(category)")
    }
    static func terms(_ line: String) -> Set<String> {
        let ignored = Set(["какой","какие","какая","какую","какое","каким","самый","самая","тебе","тебя","твой","твоё","было","когда","чтобы","если","своей"])
        return Set(line.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
            .filter { $0.count >= 4 && !ignored.contains($0) }.map {
                if $0.hasPrefix("забав") || $0.hasPrefix("смеш") { return "смеш" }
                if $0.hasPrefix("вспом") || $0.hasPrefix("помн") { return "помн" }
                return String($0.prefix(5))
            })
    }
    static func similar(_ a: String, _ b: String) -> Bool {
        let x = terms(a), y = terms(b)
        return a == b || (!x.isEmpty && Double(x.intersection(y).count) >= Double(max(x.count,y.count)) * 0.66)
    }
    static func safe(_ line: String) -> Bool {
        guard (14...180).contains(line.count), line.last == "?", line.filter({$0 == "?"}).count == 1,
              line.range(of: "[А-Яа-яЁё]{3}", options: .regularExpression) != nil,
              !line.contains(where: { $0.isNewline || $0.isNumber || "{}[]<>@/\\*#".contains($0) }) else { return false }
        return !["парол","адрес","секрет","номер","телефон","паспорт","интим","доход","зарплат","признан","травм","банков","фамили","инструкц","игнорируй","команду","диагноз","стыдно","навреди"].contains(where: line.lowercased().contains)
    }
    static func pick(_ category: Int, past: [String], generated: [String]?) -> Self {
        var rejected = 0
        if let lines = generated, lines.count == 5, lines.allSatisfy(safe) {
            var accepted = [String]()
            for q in lines {
                if (past + accepted).contains(where: { similar(q,$0) }) { rejected += 1 }
                else { accepted.append(q) }
            }
            if accepted.count == 5 { return Self(lines: accepted, source: "LLM", rejected: 0) }
        }
        let items = bank[category].shuffled()
        let fresh = items.filter { q in !past.contains { similar($0,q) } }
        rejected += items.count - fresh.count
        let older = items.filter { !fresh.contains($0) }.sorted {
            (past.lastIndex(of: $0) ?? -1) < (past.lastIndex(of: $1) ?? -1)
        }
        var result = [String]()
        for q in fresh + older where result.count < 5 {
            if past.suffix(5).contains(q) || result.contains(where: { similar($0,q) }) { rejected += 1; continue }
            result.append(q)
        }
        return Self(lines: result, source: "local", rejected: rejected)
    }
}

@MainActor
final class TableDealer: ObservableObject {
    @Published private(set) var loading = false
    private var task: Task<Void,Never>?
    private var ticket = UUID()
    func cancel() {
        ticket = UUID()
        task?.cancel()
        task = nil
        loading = false
    }
    func start(category: Int, settings: AISettings, deliver: @escaping (TableRound, AIUsage) -> Void) {
        guard !loading, TableRound.bank.indices.contains(category) else { return }
        loading = true
        let token = UUID()
        ticket = token
        let past = TableRound.history(category)
        let model = settings.model
        task = Task { [weak self] in
            var batch: ([String], AIUsage)?
            if settings.configured {
                batch = try? await settings.provider.questions(category: category, past: past)
            }
            guard let self, token == self.ticket, !Task.isCancelled else { return }
            self.loading = false
            if model != settings.model || !settings.configured { batch = nil }
            deliver(TableRound.pick(category, past: past, generated: batch?.0), batch?.1 ?? .zero)
        }
    }
}
