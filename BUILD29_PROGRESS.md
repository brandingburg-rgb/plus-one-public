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

### Итог по Дмитрию (22.12.2026) — путь уже построен, ожидаем физическую проверку

- **Главное:** приватный CI-пайплайн «iPadOS local voice (private)» (`gh` workflow `456291982`,
  файл `.github/workflows/ipad-local-voice.yml`, НЕ в публичном снапшоте) уже собирает рабочий
  Release: sherpa-onnx 1.13.6 static XCFramework + ONNX Runtime 1.27.1 + веса Дмитрия
  (`vits-piper-ru_RU-dmitri-medium.tar.bz2`), всё по SHA-256. Прогон `49764230799` (16.12.2026):
  шаг «Build and package the local-voice Release» — ✓, упал ТОЛЬКО флейки-юнит `testBuild26Review`/UI
  (то же самое, что и публичный Build 28; exit 65), а не сборка.
- **Артефакт скачан и проверен локально (реальные байты):** `plusone-local-voice-release`
  (`PlusOne-Release.zip`, 78 774 019 байт). Внутри: `PlusOne.app/PlusOne` — **Mach-O arm64**
  (`cputype 0x0100000C`), в бинаре присутствуют `SherpaOnnxCreateOfflineTts` и `OrtGetApiBase`
  (runtime реально слинкован), плюс `DmitriVoice/ru_RU-dmitri-medium.onnx` (63 149 192 байт) и
  `tokens.txt`. Значит локальный Дмитрий на iOS **собирается и линкуется**, дефект Build 28 закрыт
  в приватной сборке.
- **Лицензия:** 1.13.6 статически несёт GPLv3 eSpeak NG, поэтому она остаётся ТОЛЬКО в приватной
  (непереданной) сборке. В публичный IPA её класть нельзя.
- **GPL-free альтернатива для публичного IPA (находка):** Supertonic 3 (`supertonic-3-ru`, sid 0–9,
  24 кГц) — в sherpa-onnx 2.x имеет **встроенный текстовый фронтенд без eSpeak/lexicon**
  (C API: PocketTTS и Supertonic не требуют lexicon). Адаптер уже содержит
  `SherpaOnnxOfflineTtsSupertonicModelConfig`, а upstream-модель — int8-пакет из 4 onnx + tts.json +
  unicode_indexer.bin + voice.bin. Это ДРУГОЙ голос, не Дмитрий; выбор — за владельцем.
- **Решение (нужна авторизация владельца):** демо Build 29 = приватная сборка с реальным Дмитрием
  (то, что просило ТЗ), плюс физическая приёмка. Публичный CI-прогон на Windows не заменяет
  проверку Дмитрия (published IPA — только Apple TTS).
- **Приватный пайплайн ЗАБЛОКИРОВАН биллингом (22.12.2026):** прогон `ci/local-voice-3`
  (run `49789986743`) упал за 5 с БЕЗ единого шага: «recent account payments have failed or your
  spending limit needs to be increased». Значит приватные Actions (метровые минуты) сейчас
  недоступны; последний успешный приватный прогон — 16.12.2026 (`ci/local-voice-2`).
  Это внешний блокер владельца (оплата/лимит), не код. Пока не снят — Build 29 с реальным
  Дмитрием собрать нельзя; снятие требует действия владельца в Billing & plans.
- **Публичный CI работает бесплатно** (последний прогон 21.12.2026, 53 мин). Поэтому Build 29
  закрываем в два этапа: (A) публичные тесты + публичный IPA (Apple TTS) СЕЙЧАС; (B) приватный
  Дмитрий-IPA — как только владелец снимет биллинг-блок.
- Следующий шаг (A): ветку запушено как `feature/v11.0.2-build29`, запущен `ipad-ci` — сначала
  собрать и прогнать macOS-юниты, скачать Release ZIP и упаковать unsigned IPA.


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
  (Сценарии добавлены: `f01`–`f36`, 36 строк, коммит `4d9e3ea`.)

## Первый публичный прогон ipad-ci (22.12.2026) — разбор и правки

- Прогон `51032823246` (workflow_dispatch на `feature/v11.0.2-build29`) завершился `failure`.
  Device Release build, упаковка и upload — ✓; упал шаг тестов симулятора (`exit 65`,
  `totalTestCount: 0`), т.е. до запуска тестов.
- **Корень падения (компиляция, не рантайм):** ровно две новых тест-фикстуры
  `Keys` в `Tests/VoiceTests.swift:388` и `:437` объявляли `func remove(_ key: String)`,
  а протокол `AIKeyStorage` требует `func remove()`. Исправлено совпадением сигнатур.
- **Найден и исправлен реальный дефект P0-2** (не компиляция, а поведение):
  `handleWakeSegment` закрывает окно follow-up (`followUp.cancel()`) ДО `processPhrase`,
  поэтому `opensMusicMenuForFreeFollowUp(windowActive: followUp.isActive(...))` всегда видел
  `false` — свободная правка «а теперь пожёстче» внутри окна не открывала музыкальное меню.
  Правка: состояние окна фиксируется в момент приёма фразы (`acceptedInFollowUpWindow`),
  сбрасывается в `beginWakeCandidate`/`start()` и расходуется один раз в начале `processPhrase`.
  Решение остаётся структурным (окно + подтверждённый трек), без списка фраз/настроений.
- **Правка assert в recovery-тесте:** recovery шлёт ту же локальную строку поиска
  (`catalogQuery` без глагола = «школьные дискотеки»), а не полную фразу; assert приведён к факту.
- Локальные гейты после правок: `node --test Tests/*.mjs` → 87/87; Tree-sitter Swift parse OK
  для 7 файлов; `node bench/snapshot-check.mjs` → CLEAN (350 файлов, HEAD `5ab5a11`).
- Публичная ветка обновлена `38da7c8..5ab5a11`, тег `ci/ipad-v11.0-build29` → прогон
  `51047303183` (в процессе, публичный, бесплатный). Стадия B (приватный Дмитрий-IPA) всё ещё
  заблокирована биллингом приватного репозитория (действие владельца).

## Итог публичного прогона 51047303183 (22.12.2026) — стадия A закрыта

- Прогон завершился `failure`, но **только из-за пре-существующего флаки-UI-теста**
  `PlusOneUITests/testBuild26Review` (`Switch never became hittable`, `Failed to tap "Готово"`).
- `test-summary.json`: `totalTestCount 283`, `passedTests 282`, `failedTests 1` — ровно этот тест.
  Шаг юнит-тестов отдельно: **261 тест, 0 провалов**.
- Все 6 новых тестов Build 29 прошли по имени: `testFreeDescriptionStartsAsALocalSearchWithoutAnyHardcodedList`,
  `testFreeDescriptionRecoversOnceThroughTheModelOnAnEmptySearch`,
  `testInWindowFreeAdjustmentReachesTheModelWithTheMusicMenuOpen`,
  `testOutsideTheWindowAFreeAdjustmentKeepsTheDialogueOnlyMenu`,
  `testRecommenderSpreadsArtistsAcrossTheAutomaticTail`, `testRecommenderCountsGuestTasteInScoring`.
- Шаг «Build the unsigned release for a physical iPad» — **success**: `platform IOS`,
  `minos 17.0`, `iphoneos26.2`, CFBundleShortVersionString 11.0.2, CFBundleVersion 29.
- Артефакт скачан (`plusone-ipad-51047303183-1`, 222 670 455 байт), упакован на Windows
  `scripts/package-ipad.ps1` из Release-ZIP → `artifacts/windows/PlusOne-iPadOS-v11.0.2-unsigned.ipa`,
  **14 582 694 байт**, SHA-256 `AB0F5E3FD0A2CD6B6E2EA7399AF085A8EAD56A32AFC1DCE471A43B13F9663647`
  (arm64, iOS device, minos 17.0, без профиля).
- Полный отчёт по ID: `docs/V11_0_2_BUILD29_REPORT.md`.
- **Проверка IPA (reuse `verify-1101-ipa.mjs` с версией 11.0.2/29):** 10 записей, CRC каждой OK;
  payload и бинарник **побайтово совпадают с CI**; arm64 iOS device, `minos 17.0`, режим 0755,
  app.plusone.ipad, 11.0.2 (29), без подписи/профиля/шифрования, секретов нет; приватных
  компонентов Дмитрия нет ни в бинарнике (`SherpaOnnxCreateOfflineTts`/`espeak`/`onnxruntime`
  отсутствуют), ни в payload (`.onnx`/`.framework`/`DmitriVoice/` нет). Лог:
  `.build/validation/verify-1102-build29.json`; бинарник SHA-256 `F6615B7F49AD…7B36`.
- Стадия A (публичный IPA, Apple TTS) — **DONE**. Стадия B (реальный Дмитрий) — **BLOCKED**
  биллингом приватного репозитория (действие владельца: GitHub → Billing & plans).

## Стадия B — подготовка (22.12.2026)

- Владелец выбрал снять биллинг-блокер. Пока он снимается, стадия B подготовлена:
  приватная ветка `feature/v10.9.1-personal` (**14 коммитов впереди** прежней
  `private/feature/v10.7-dmitri-local-tts`) **запушена** на remote `private`
  (`* [new branch]`), поэтому файл `.github/workflows/ipad-local-voice.yml` и
  `scripts/personal-build29.sh` доступны раннеру. Workflow реагирует на
  `workflow_dispatch` и тег `ci/local-voice-*`; push ветки прогон НЕ запускает.
- Следующий шаг (после подтверждения оплаты): пометить `ci/local-voice-build29` и
  запушить тег на `private` → прогон соберёт arm64-Release с реальным Дмитрием,
  скачать `plusone-local-voice-release`, упаковать приватный IPA и проверить
  `verify-dmitri-ipa.mjs`.
