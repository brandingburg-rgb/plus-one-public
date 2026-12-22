# +ONE Build 29 — рабочий прогресс

Одна короткая запись на блок: SHA, завершено, проверка, блокер, следующий шаг. Без секретов.

## Точка старта

- Рабочая копия: `.build/stage-public`, новая ветка `feature/v11.0.2-build29` от `bc89204`
  (документы) / код `7e0cc94` — проверенный IPA Build 28 v11.0.1 (28).
- Кэш Дмитрия: `artifacts/private/v11.0/Build27` + `PlusOne-v11.0-Build27-personal-mac.zip`
  (SHA256SUMS: model.tar.bz2 / sherpa.zip / ort.zip / source.tar.gz / personal-build27.sh — совпадают).
- Локальные проверки до правок: `node --test Tests/*.mjs` → 87/87 pass.

## P0-1 Дмитрий — инвентаризация и дешёвый proof (22.12.2026)

- Комплект Build27 на месте, хеши совпадают. Модель `ru_RU-dmitri-medium.onnx`
  SHA-256 `f98e751ed00b34b3e1b09ff8c3a7cfbd620fc24777e500e1605e10e7bbb86ea2` — совпадает с pin.
- **Реальный Windows smoke (не mock):** `sherpa-onnx-offline-tts.exe` (1.13.6) с ТОЙ ЖЕ моделью и
  espeak-ng-data синтезировал «Привет, друзья, за этот вечер» → 1.72 c PCM, RTF 0.087.
  Значит движок и модель рабочие; дефект Build 28 — отсутствие слинкованного runtime в Release,
  а не модель/переключатель.
- Причина Apple-only публичного IPA: sherpa-onnx 1.13.6 статически несёт GPL eSpeak-ng.
- **Новый путь:** sherpa-onnx v2.0.4 (09.12.2026) удалил eSpeak и piper-phonemize (PR #4055),
  выпущен iOS Swift package/XCFramework → можно линковать в публичный IPA.
  Нужен не-GPL русский lexicon/G2P. Проверяю voicegarden-lexicons + пример tts-vits-lexicon.
- Следующий шаг: Windows smoke 2.x runtime + русский lexicon с ТОЙ ЖЕ моделью; затем адаптер/линковка.

## P0-2 Плюсик понимает свободную речь (22.12.2026)

- Требование ТЗ (стр. 28) свежее старого теста: в ограниченном окне 10 c после ответа
  принимается любое осмысленное продолжение без имени — это НЕ ослабление guards.
- `App/VoiceSessionCoordinator.swift`: `acceptsFreeFollowUp(_:expectsShortReply:)` — отклоняет
  пустое, цитату чужой команды, один филлер («эм»), принимает адресованное, просьбу громкости,
  любой распознанный intent или ≥2 значимых слова; в `handleWakeSegment` добавлен `freeContinuation`,
  `eligible` расширен до `(followUpAllowed && (continuation || freeContinuation))`.
- **Свободная музыка без списков слов** (ТЗ стр. 25 запрещает хардкод жанров/годов/имён):
  `IntentRouter.isDescriptivePlayQuery` — чисто структурный предикат (≥2 слова). Запрос идёт
  обычным локальным поиском; только пустой/неоднозначный результат даёт РОВНО один recovery-вызов
  модели (`forceModel: true` на `AIHost.handle`). Токен `localRecoveryPending` снимается при любом
  исходе поиска и принимается лишь для того же запроса — второго цикла быть не может.
- Вынесен общий `handleModelOutcome(_:phrase:continuing:restore:)`, чтобы recovery и обычный путь
  исполнялись одинаково и проходили те же guards.
- Тесты: `testFreeDescriptionStartsAsALocalSearchWithoutAnyHardcodedList` (AITests),
  `testFreeDescriptionRecoversOnceThroughTheModelOnAnEmptySearch` (VoiceTests) — проверяет, что
  слова владельца доходят до модели без переписывания и второго вызова нет.
- Локально: `node --test Tests/*.mjs` → 87/87; Tree-sitter Swift parse OK для 7 файлов.

## P0-3 Музыка — непрерывная волна (22.12.2026)

- `MusicRecommender.recommend`: 3 стадии поверх тех же строк каталога (без API/id):
  1) генерация/фильтр (не-музыка, блок-лист, дизлайки, очередь/недавние, версии);
  2) скоринг (kind + лайки владельца + вкусы гостей с учётом co-credit);
  3) переранжирование по основному исполнителю — 4+ разных артиста на 10 авто-треков,
  без повтора подряд, пока есть альтернатива. Тема и исключения — жёсткие ограничения.
- `roster.artists(\.artists)` теперь передаётся в `buildReserve` как `guestArtists`.
- Тесты: `testRecommenderSpreadsArtistsAcrossTheAutomaticTail`, `testRecommenderCountsGuestTasteInScoring`.
- Осталось: семантическое расширение музыкальных запросов и ≥30 сценариев в `bench/scenarios.mjs`.
