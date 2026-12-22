# +ONE 11.0.2 Build 29 — технический отчёт по ID

Ветка `feature/v11.0.2-build29`, база Build 28 — код `7e0cc94`, документы `bc89204`.
Коммиты Build 29: `f5997a4` (свободная речь и музыкальная волна), `4d9e3ea`
(36 сценариев `f01`–`f36`), `8db03b6` (версия 29 / 11.0.2), `68cf093` (свободная
правка музыки внутри окна), `38da7c8` (проверенный артефакт Дмитрия и публичный
голос), `269a55f` (биллинг-блокер и план из двух стадий), `5ab5a11` (окно
follow-up живёт до хода модели), `db5644c` (запись разбора CI).

Публичный CI — единственный прогон Build 29
[51047303183](https://github.com/brandingburg-rgb/plus-one-public/actions/runs/51047303183)
(макос-15-intel, Xcode 26.3, iPad (A16) iOS 26.2): `test-summary.json` —
**283 всего, 282 прошло, 1 провал**; единственный провал — пре-существующий флаки
`PlusOneUITests/testBuild26Review` (`Switch (First Match) never became hittable`,
`Failed to tap "Готово"`), который падает и в базах Build 26/27. Отдельно шаг
юнит-тестов вывел **261 тест, 0 провалов**. Шаг «Build the unsigned release for a
physical iPad» — **success**: `platform IOS`, `minos 17.0`, `iphoneos26.2`,
CFBundleShortVersionString 11.0.2, CFBundleVersion 29.

Неподписанный публичный IPA:
`artifacts/windows/PlusOne-iPadOS-v11.0.2-unsigned.ipa`, 14 582 694 байт,
SHA-256 `AB0F5E3FD0A2CD6B6E2EA7399AF085A8EAD56A32AFC1DCE471A43B13F9663647`
(упакован на Windows `scripts/package-ipad.ps1` из Release-ZIP прогона; скрипт
проверил arm64 и платформу iOS device, минимальную ОС 17.0 и отсутствие профиля).
Публичный IPA использует Apple TTS — реального Дмитрия в нём нет (см. P0-1).

Легенда статусов: **DONE** — воспроизведено и покрыто тестом; **DONE
(структурно)** — покрыто mock/структурно, живое поведение NOT VERIFIED;
**BLOCKED** — требует внешней среды/действия владельца.

## P0-1 — Голос Дмитрий (реальный)

- **Причина Apple-only Build 28:** sherpa-onnx 1.13.6 статически несёт GPLv3
  eSpeak NG; в публичный IPA его класть нельзя. Это лицензия, а не дефект модели.
- **Доказательство, что путь рабочий (не mock):** приватный CI-пайплайн «iPadOS
  local voice (private)» (`ipad-local-voice.yml`, в публичном снапшоте отсутствует)
  собрал arm64-Release с sherpa-onnx + ONNX Runtime и весами Дмитрия. Прогон
  `49764230799` (16.12.2026): шаг сборки — ✓, упал только флаки-юнит
  `testBuild26Review` (как публичный Build 28), не сборка.
- Артефакт скачан и проверен по байтам: `PlusOne.app/PlusOne` — Mach-O arm64
  (`cputype 0x0100000C`), в бинаре `SherpaOnnxCreateOfflineTts` и `OrtGetApiBase`,
  рядом `DmitriVoice/ru_RU-dmitri-medium.onnx` (63 149 192 байт) + `tokens.txt`.
  Модель SHA-256 `f98e751ed00b34b3e1b09ff8c3a7cfbd620fc24777e500e1605e10e7bbb86ea2`.
- **Дополнительно:** реальный Windows-smoke тем же движком/моделью синтезировал
  фразу (RTF 0.087), т.е. модель и движок рабочие; дефект Build 28 — отсутствие
  слинкованного runtime в Release, а не модель.
- **Статус демо:** реальный Дмитрий собирается приватной (непереданной) сборкой,
  GPL-eSpeak остаётся только в ней. **BLOCKED** для Build 29: приватные Actions
  недоступны по биллингу (см. ниже), поэтому «собрать сейчас» нельзя.
- **GPL-free альтернатива для публичного IPA (нужна авторизация владельца):**
  Supertonic 3 (`supertonic-3-ru`) в sherpa-onnx 2.x имеет встроенный текстовый
  фронтенд без eSpeak/lexicon. Это **другой голос**, не Дмитрий.
- **Статус:** DONE (структурно/мультимедиа); живой Дмитрий на устройстве NOT VERIFIED.

## P0-2 — Плюсик понимает свободную речь

- **Свободное продолжение в окне 10 c после ответа** (ТЗ стр. 28): принимается
  любое осмысленное продолжение без имени. `acceptsFreeFollowUp(_:expectsShortReply:)`
  отклоняет пустое, цитату чужой команды и один филлер («эм»), принимает
  адресованное, просьбу громкости, любой распознанный intent или ≥2 значимых слова.
  `handleWakeSegment`: `freeContinuation`, `eligible` расширен.
- **Свободная музыка без списков слов** (ТЗ стр. 25 запрещает хардкод
  жанров/годов/имён): `IntentRouter.isDescriptivePlayQuery` — чисто структурный
  предикат (≥2 слова). Запрос идёт обычным локальным поиском; только
  пустой/неоднозначный результат даёт РОВНО один recovery-вызов модели
  (`forceModel: true` на `AIHost.handle`). Токен `localRecoveryPending` снимается
  при любом исходе и принимается лишь для того же запроса — второго цикла нет.
- **Свободная музыкальная правка внутри окна** (`68cf093` + `5ab5a11`):
  расширение решается структурно (`opensMusicMenuForFreeFollowUp(windowActive:trackConfirmed:)`),
  без списка фраз/настроений. Найден и исправлен реальный дефект: окно закрывалось
  до `processPhrase`, поэтому флаг всегда был `false`; состояние фиксируется в
  `acceptedInFollowUpWindow`, сбрасывается в `beginWakeCandidate`/`start()`,
  расходуется один раз в начале `processPhrase`.
- **Тесты:** `testFreeDescriptionStartsAsALocalSearchWithoutAnyHardcodedList`,
  `testFreeDescriptionRecoversOnceThroughTheModelOnAnEmptySearch`,
  `testInWindowFreeAdjustmentReachesTheModelWithTheMusicMenuOpen`,
  `testOutsideTheWindowAFreeAdjustmentKeepsTheDialogueOnlyMenu` — все прошли в CI.
- **Статус:** DONE (структурно/мультимедиа; живая модель NOT VERIFIED).

## P0-3 — Музыка: непрерывная разнообразная волна

- `MusicRecommender.recommend` — 3 стадии поверх тех же строк каталога (без API/id):
  1) генерация/фильтр (не-музыка, блок-лист, дизлайки, очередь/недавние, версии);
  2) скоринг (kind + лайки владельца + вкусы гостей с учётом co-credit);
  3) переранжирование по основному исполнителю — 4+ разных артиста на 10 авто-треков,
  без повтора подряд, пока есть альтернатива. Тема и исключения — жёсткие ограничения.
- `roster.artists(\.artists)` передаётся в `buildReserve` как `guestArtists`.
- Сценарии: `bench/scenarios.mjs` `f01`–`f36` (36 строк).
- **Тесты:** `testRecommenderSpreadsArtistsAcrossTheAutomaticTail`,
  `testRecommenderCountsGuestTasteInScoring` — прошли в CI.
- **Статус:** DONE. Живой каталог Яндекс Музыки NOT VERIFIED.

## Сохранено (без регрессий)

- Развлечения, викторина (музыка 10%), Крокодил, вопросы компании, караоке, дизайн,
  Bluetooth, запрет сна экрана, ручная кнопка перебивания, контекст, профиль/память,
  рабочая авторизация, бан Imagine Dragons в автоподборе. Парсер `ActionValidator`
  и правило «объявляем только подтверждённые действия» не тронуты.

## Локальные гейты (Windows, без сети)

- `node --test Tests/*.mjs` → 87/87 pass.
- Tree-sitter Swift parse — OK для 7 правленых файлов.
- `node bench/snapshot-check.mjs` → CLEAN (350 файлов, секретов/PII нет).

## Блокеры и ограничения

- **Стадия B (приватный Дмитрий-IPA) BLOCKED биллингом владельца:** приватный
  прогон `ci/local-voice-3` (`49789986743`) упал за 5 с без единого шага —
  «recent account payments have failed or your spending limit needs to be
  increased». Снятие — действие владельца в GitHub → Billing & plans. Публичные
  Actions работают бесплатно.
- **NOT VERIFIED:** физический iPad (2025), Bluetooth-колонка, VPN-off, живая
  модель Claude/DeepSeek, живой каталог Яндекс Музыки, Apple TTS на устройстве,
  реальный голос Дмитрий на устройстве.
- **Security Gate OPEN** до физической приёмки. Merge в main не выполнялся,
  публичного Release нет.
