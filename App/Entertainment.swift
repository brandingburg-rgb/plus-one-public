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
            decks = [
                ["Какой безобидный промах теперь смешно вспоминать?", "Как бы назывался ситком про сегодняшний вечер?"],
                ["Какая игра из детства всё ещё приносит радость?", "Какой звук напоминает о каникулах?"],
                ["Какую бесполезную суперспособность ты выберешь?", "Что ты взял бы напрокат у будущего?"],
                ["Что лучше для выходного: заранее придуманный маршрут или спонтанная прогулка?", "Какую бытовую вещь давно пора переизобрести?"],
                ["Какой маленький общий ритуал приятно придумать?", "Как бы выглядел идеальный совместный выходной?"],
                ["Что мы хотели бы когда-нибудь сделать вместе?", "Как бы мы описали нашу компанию одним добрым словом?"]
            ].map { $0.map { PartyCard(text: $0) } }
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
    private(set) var scores: [Int] = []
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

    mutating func start(_ game: PartyGame, category: Int, people: Int, length: Int? = nil, shuffled: Bool = true) {
        let cards = PartyCard.deck(for: game, category: category)
        guard !cards.isEmpty, (1...6).contains(people) else { return }
        let played = Set(previousQuestions)
        self = EntertainmentEngine()
        self.game = game
        if shuffled {
            let ordered = cards.shuffled()
            let newCards = ordered.filter { $0.id.map { !played.contains($0) } ?? true }
            let recent = ordered.filter { $0.id.map { played.contains($0) } ?? false }
            deck = Array((newCards + recent).prefix(max(1, length ?? cards.count))).map { $0.shuffledChoices() }
        } else {
            deck = Array(cards.prefix(max(1, length ?? cards.count)))
        }
        previousQuestions = Array((played.sorted() + deck.compactMap(\.id)).suffix(40))
        scores = Array(repeating: 0, count: people)
        phase = .playing
    }

    mutating func answer(_ index: Int, expected: Question? = nil) {
        guard phase == .playing, game == .quiz, !roundComplete,
              expected == nil || expected == question,
              let card, card.choices.indices.contains(index) else { return }
        selection = index
        if card.correct == index { scores[player] += 1 }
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
        scores[player] += 1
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
        if turn >= deck.count { finish() }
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
            VStack(alignment: .leading, spacing: 18) {
                Text("Развлечения").font(.title.bold())
                switch engine.phase {
                case .setup: setup
                case .playing: round
                case .finished: results
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("entertainment.screen")
        .onDisappear { stopVoice(); voiceConsent = false }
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

    private var setup: some View {
        Group {
            Picker("Игра", selection: $engine.setupGame) {
                ForEach(PartyGame.allCases) { Text($0.rawValue).tag($0) }
            }
            .onChange(of: game) { _, next in category = next == .quiz ? 8 : 0 }
            Text(game.rules)
            Picker("Категория", selection: $category) {
                ForEach(Array(game.categories.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
            }
            if game == .quiz {
                if availableCards >= 10 {
                    Picker("Вопросов в раунде", selection: $questionCount) {
                        ForEach([10, 15, 20, 30], id: \.self) { count in
                            Text("\(count)").tag(count).disabled(count > availableCards)
                        }
                    }
                }
                Text("В категории доступно: \(availableCards)")
                    .font(.caption)
            }
            Stepper("Участников: \(people)", value: $people, in: 1...6)
            if game == .quiz {
                Toggle("Голосовой ведущий", isOn: $automaticSpeech)
                Toggle("Автоматически перейти после ответа", isOn: $automaticAdvance)
            }
            Button("Начать игру") {
                if game == .quiz && automaticSpeech { askingConsent = true }
                else { startGame() }
            }
                .accessibilityIdentifier("entertainment.start")
                .disabled(availableCards == 0)
        }
    }

    @ViewBuilder private var round: some View {
        if let card = engine.card {
            Label("Участник \(engine.player + 1) · \(engine.turn + 1)/\(engine.deck.count)", systemImage: "person.fill")
                .font(.headline)
            ProgressView(value: Double(engine.turn + 1), total: Double(engine.deck.count))
            Text(engine.scores.enumerated().map { "Игрок \($0.offset + 1) · \($0.element)" }.joined(separator: "   "))
                .font(.caption)
            if engine.game == .charades {
                if engine.revealed { Text(card.text).font(.largeTitle.bold()) }
                if let deadline = engine.deadline { Text(timerInterval: Date()...max(Date(), deadline), countsDown: true).font(.largeTitle.monospacedDigit()) }
                if engine.deadline == nil && !engine.roundComplete {
                    Button(engine.revealed ? "Скрыть слово" : "Показать слово") { engine.reveal() }
                    Button("Запустить таймер") { engine.startTimer() }
                }
                if engine.deadline != nil { Button("Угадали") { engine.guessed() } }
            } else {
                Text(card.text).font(.title.bold())
                if waitingForAnswer { Text("Жду ваш ответ").accessibilityIdentifier("entertainment.waiting") }
                Button("Озвучить вопрос") { speak(card.spokenQuestion, voiceConsent ? engine.question : nil) }
                ForEach(card.choices.indices, id: \.self) { index in
                    answerButton(card, index: index)
                }
                if engine.roundComplete, let explanation = card.explanation {
                    Text(explanation).font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button(engine.roundComplete ? "Следующий раунд" : "Пропустить") { advanceRound() }
                Button("Завершить игру") { stopVoice(); engine.finish(); announce() }.accessibilityIdentifier("entertainment.finish")
            }
        }
    }

    private func answerButton(_ card: PartyCard, index: Int) -> some View {
        let correct = engine.roundComplete && index == card.correct
        let wrong = engine.roundComplete && engine.selection == index && index != card.correct
        return Button {
            guard !engine.roundComplete else { return }
            stopVoice()
            engine.answer(index)
            if voiceConsent, let valid = card.correct {
                speak(index == valid ? "Верно!" : "Верный вариант — \(card.choices[valid]).", nil)
            }
        } label: {
            Label(card.choices[index], systemImage: correct ? "checkmark.circle.fill" : wrong ? "xmark.circle.fill" : "circle")
                .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        }
        .tint(correct ? .green : wrong ? .red : .accentColor)
        .accessibilityValue(correct ? "Правильный ответ" : wrong ? "Выбран неверно" : "")
        .allowsHitTesting(!engine.roundComplete)
    }

    private func announce(withRules: Bool = false) {
        guard voiceConsent, engine.game == .quiz else { return }
        if engine.phase == .finished { speak("Игра завершена.", nil); voiceConsent = false; return }
        guard let card = engine.card else { return }
        speak((withRules ? engine.game.rules + " " : "") + card.spokenQuestion, engine.question)
    }

    private func startGame() {
        engine.start(game, category: category, people: people, length: game == .quiz ? questionCount : nil)
        announce(withRules: true)
    }

    private func advanceRound() {
        stopVoice()
        engine.advance()
        announce()
    }

    private var results: some View {
        Group {
            Text("Игра завершена").font(.title2.bold())
            ForEach(engine.scores.indices, id: \.self) { Text("Участник \($0 + 1) · \(engine.scores[$0]) очк.") }
            Button("К списку игр") { stopVoice(); engine = EntertainmentEngine(); voiceConsent = false }
        }
    }
}
