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
        case .quiz: return ["Общие знания", "Кино", "Музыка", "Ностальгия"]
        case .charades: return ["Животные", "Профессии", "Предметы"]
        case .conversation: return ["Смешные истории", "Воспоминания", "Необычные вопросы", "Лёгкие дискуссии", "Для пары", "Для друзей"]
        }
    }
}

struct PartyCard: Equatable {
    let text: String
    var choices: [String] = []
    var correct: Int? = nil

    static func deck(for game: PartyGame, category: Int) -> [PartyCard] {
        let decks: [[PartyCard]]
        switch game {
        case .quiz:
            decks = [
                [quiz("Какая планета ближе всего к Солнцу?", ["Венера", "Меркурий", "Марс"], 1),
                 quiz("Сколько сторон у шестиугольника?", ["Пять", "Семь", "Шесть"], 2),
                 quiz("Какой океан крупнейший по площади?", ["Тихий", "Атлантический", "Индийский"], 0)],
                [quiz("Как зовут ковбоя в «Истории игрушек»?", ["Вуди", "Базз", "Рекс"], 0),
                 quiz("Кто снял фильм «Парк юрского периода» 1993 года?", ["Джеймс Кэмерон", "Стивен Спилберг", "Ридли Скотт"], 1),
                 quiz("Кто снял фильм «Матильда» 1996 года?", ["Крис Коламбус", "Дэнни Де Вито", "Тим Бёртон"], 1)],
                [quiz("На каком инструменте есть педали и клавиши?", ["Балалайка", "Арфа", "Фортепиано"], 2),
                 quiz("Сколько струн у обычной классической гитары?", ["Шесть", "Четыре", "Восемь"], 0),
                 quiz("Как называется ансамбль из четырёх исполнителей?", ["Дуэт", "Квартет", "Трио"], 1)],
                [quiz("Чем на кассете перематывали ленту вручную?", ["Карандашом", "Кнопкой громкости", "Магнитом"], 0),
                 quiz("Как называлась карманная игрушка с виртуальным питомцем?", ["Тетрис", "Тамагочи", "Калейдоскоп"], 1),
                 quiz("Какой носитель читается лазером?", ["Пластинка", "Аудиокассета", "Компакт-диск"], 2)]
            ]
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

    private static func quiz(_ text: String, _ choices: [String], _ correct: Int) -> PartyCard {
        PartyCard(text: text, choices: choices, correct: correct)
    }
}

struct EntertainmentEngine {
    enum Phase: Equatable { case setup, playing, finished }
    private(set) var phase: Phase = .setup
    private(set) var game: PartyGame = .quiz
    private(set) var deck: [PartyCard] = []
    private(set) var scores: [Int] = []
    private(set) var turn = 0
    private(set) var selection: Int?
    private(set) var deadline: Date?
    private(set) var revealed = false
    private(set) var roundComplete = false

    var player: Int { scores.isEmpty ? 0 : turn % scores.count }
    var card: PartyCard? { deck.indices.contains(turn) ? deck[turn] : nil }

    mutating func start(_ game: PartyGame, category: Int, people: Int, shuffled: Bool = true) {
        let cards = PartyCard.deck(for: game, category: category)
        guard !cards.isEmpty, (1...6).contains(people) else { return }
        self = EntertainmentEngine()
        self.game = game
        deck = shuffled ? cards.shuffled() : cards
        scores = Array(repeating: 0, count: people)
        phase = .playing
    }

    mutating func answer(_ index: Int) {
        guard phase == .playing, game == .quiz, !roundComplete,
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

    static func requestedGame(_ phrase: String) -> PartyGame? {
        switch phrase {
        case "начни викторину", "запусти викторину": return .quiz
        case "начни крокодила", "запусти крокодила": return .charades
        case "начни вопросы компании", "запусти вопросы компании": return .conversation
        default: return nil
        }
    }
}

struct EntertainmentView: View {
    @Binding var engine: EntertainmentEngine
    let speak: (String) -> Void
    @State private var game: PartyGame = .quiz
    @State private var category = 0
    @State private var people = 2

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
    }

    private var setup: some View {
        Group {
            Picker("Игра", selection: $game) {
                ForEach(PartyGame.allCases) { Text($0.rawValue).tag($0) }
            }
            .onChange(of: game) { _, _ in category = 0 }
            Text(game.rules)
            Picker("Категория", selection: $category) {
                ForEach(Array(game.categories.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
            }
            Stepper("Участников: \(people)", value: $people, in: 1...6)
            Button("Начать игру") { engine.start(game, category: category, people: people) }
                .accessibilityIdentifier("entertainment.start")
        }
    }

    @ViewBuilder private var round: some View {
        if let card = engine.card {
            Text("\(engine.game.rawValue) · участник \(engine.player + 1) · \(engine.turn + 1)/\(engine.deck.count)")
            if engine.game == .charades {
                if engine.revealed { Text(card.text).font(.largeTitle.bold()) }
                if let deadline = engine.deadline { Text(timerInterval: Date()...max(Date(), deadline), countsDown: true).font(.largeTitle.monospacedDigit()) }
                if engine.deadline == nil && !engine.roundComplete {
                    Button(engine.revealed ? "Скрыть слово" : "Показать слово") { engine.reveal() }
                    Button("Запустить таймер") { engine.startTimer() }
                }
                if engine.deadline != nil { Button("Угадали") { engine.guessed() } }
            } else {
                Text(card.text).font(.title2.bold())
                Button("Озвучить вопрос") { speak(card.text) }
                ForEach(card.choices.indices, id: \.self) { index in
                    Button(card.choices[index]) { engine.answer(index) }.disabled(engine.roundComplete)
                }
                if engine.roundComplete, let correct = card.correct {
                    Text("Ответ: " + card.choices[correct])
                }
            }
            HStack {
                Button(engine.roundComplete ? "Следующий раунд" : "Пропустить") { engine.advance() }
                Button("Завершить игру") { engine.finish() }.accessibilityIdentifier("entertainment.finish")
            }
        }
    }

    private var results: some View {
        Group {
            Text("Игра завершена").font(.title2.bold())
            ForEach(engine.scores.indices, id: \.self) { Text("Участник \($0 + 1) · \(engine.scores[$0]) очк.") }
            Button("К списку игр") { engine = EntertainmentEngine() }
        }
    }
}
