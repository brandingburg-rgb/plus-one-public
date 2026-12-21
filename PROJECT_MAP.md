# +ONE — карта проекта

- v10.6.4: `DiagnosticReport.swift` — типизированная история и FileDocument, `VoiceSessionCoordinator.swift` — игровой захват и уточнения, `ThemeRefill.swift` — следующие направления, `ContentView.swift` — единственный MPVolumeView. [Отчёт](docs/V10_6_4_REPORT.md)

- v10.6.3: `App/DiagnosticReport.swift` — локальный экспорт, `App/SpeechRecognitionService.swift` — диапазоны распознавания, `App/PartyQuizBank.json` — банк викторины. [Отчёт](docs/V10_6_3_REPORT.md) · [Диагностика](docs/DIAGNOSTICS_SCHEMA.md) · [Поведение ведущего](docs/AI_HOST_BEHAVIOR.md) · [Музыкальные рекомендации](docs/MUSIC_RECOMMENDATION_SPEC.md)

- v10.6.2: `App/Entertainment.swift` — локальные игры и состояние раунда, `App/ThemeRefill.swift` — ограниченный тематический резерв, `App/LocalBackup.swift` — схема 1 и файловый импорт, `App/Assets.xcassets/AppIcon.appiconset` — иконка владельца. [Отчёт](docs/V10_6_2_REPORT.md)

- v10.6.1: `App/VoiceSessionCoordinator.swift` — предварительный голосовой ход и окно, `App/AIProvider.swift` — схема `MusicSelection` и лимиты RouterAI, `App/ContentView.swift` — подтверждение каталога и «Далее», `App/SpeechSynthesisService.swift` — системные голоса. [Спецификация](docs/VOICE_INTERACTION_SPEC.md) · [Отчёт](docs/V10_6_1_REPORT.md)

- Stage C: `App/AIProvider.swift` — RouterAI, Keychain и учёт. `App/AIHost.swift` — отменяемый запрос и проверка плана. `App/SpeechRecognitionService.swift` — общий PCM-вход ручного режима и локального ожидания имени. [Отчёт](docs/V10_6_STAGE_C_REPORT.md)

Краткая навигация. Подробности — в указанных документах; всю историю не загружай.

## Экономный порядок загрузки контекста
1. `PROJECT_STATUS.md` (актуальный верхний раздел) и `PROJECT_MAP.md` (этот файл).
2. `HANDOFF.md` — рабочая точка, архитектура, следующий приоритет в одном месте.
3. Под конкретную задачу — её документы из таблицы «Документация».
4. Историю (`docs/history/`, `PROJECT_STATUS_2026-12-02.md`, `reference/legacy/`) открывай только при конкретном вопросе.

## Исходный код приложения
- `App/PlusOneApp.swift` — точка входа SwiftUI.
- `App/ContentView.swift` — самодостаточный основной модуль: SwiftUI-интерфейс, `LyricsAPI` (LRCLIB), `KaraokeStore`, `OneSeekBar`, `PlaybackClock`, WebKit bridge и Media Session, нативный поиск Яндекс Музыки (`CatalogProbe`, `CatalogSearch`, `CatalogTrack`), локальная очередь с метаданными, караоке, Apple Translation, типизированный музыкальный контроллер `MusicCommandHandling`/`MusicCommand`. Базовый коммит импорта `af6cb1a`.
- Голосовая основа v10.5 (отдельные файлы): `App/VoiceIntentParser.swift` (локальный офлайн-разбор русской команды и однозначный подбор трека), `App/SpeechRecognitionService.swift` (одна ограниченная сессия `SFSpeechRecognizer`, приоритет on-device), `App/SpeechSynthesisService.swift` (`AVSpeechSynthesizer`, реальный русский голос), `App/AudioSessionCoordinator.swift` (сохранение/восстановление общей аудиосессии, `playAndRecord`+`allowBluetoothA2DP`), `App/VoiceSessionCoordinator.swift` (единственный владелец одного голосового хода, типы `VoiceState`/`VoiceDiagnostics`/`VoiceCommandRouting`, политика ответа `VoiceResponsePolicy`), `App/MockVoiceServices.swift` (только DEBUG-моки для тестов).
- AI/wake v10.6, этап A/B (отдельные файлы, без реальной сети): `App/AIProvider.swift` (`AIAction`/`AIUsage`/`AIRequest`/`AIResponse`/`AIProvider`), `App/AIConversation.swift` (`ConversationContext`, `UsageTracker`), `App/ActionValidator.swift` (структурная проверка плана), `App/IntentRouter.swift` (локально vs модель), `App/OfflineAIProvider.swift` (запасной провайдер), `App/AIHost.swift` (ограниченный таймаут, отдельная отмена `.cancelled`, учёт, офлайн-деградация), `App/WakeWordService.swift` (честная помодульная диагностика активации по имени и opt-in панель, `SpeechAnalyzer`/`DictationTranscriber` под iPadOS 26). Реальный провайдер не подключён.
- `App/Info.plist` — конфигурация бандла. Содержит `NSMicrophoneUsageDescription` и `NSSpeechRecognitionUsageDescription`.
- `PlusOne.xcodeproj` — Xcode-проект, общая схема `PlusOne`.

## Тесты
- `Tests/media-bridge.test.mjs` — локальный Node-тест встроенного JS-моста медиаплеера (синтетический Media Session). Запуск: `node --test Tests/media-bridge.test.mjs`.
- `Tests/catalog-search.test.mjs` — локальный Node-тест чистого парсера выдачи поиска Яндекс Музыки (синтетическая разметка, повторяющая реальную).
- `Tests/LyricsTests.swift` — XCTest парсера и резолвера текстов.
- `Tests/PlaybackClockTests.swift` — XCTest часов караоке и разбора каталога/очереди.
- `Tests/VoiceTests.swift` — XCTest локального разбора команд и жизненного цикла голосового хода (одно исполнение на финал, устаревший результат, отказ доступа, отсутствие «в сети» без согласия, отсутствие самовозобновления после паузы, неоднозначный трек).
- `Tests/AITests.swift` — XCTest маршрутизации, валидатора, mock-провайдера, таймаута/отмены, учёта токенов/контекста и политики ответа (`SilentSuccessTests`).
- `Tests/WakeWordTests.swift` — XCTest гейта имени, жизненного цикла активации, преролла, недоступного устройства и честности проверки.
- `Tests/ai-bench.test.mjs` — локальный Node-тест стенда: разбор, структурная проверка, сценарии, mock-прогон, аргументы.
- `Tests/snapshot.test.mjs` — локальный Node-тест публичного снимка: сканирование, белые списки, правила исключения, нейтрализация путей.
- `UITests/PlusOneUITests.swift` — UI-тесты интерфейса на симуляторе с имитацией плеера.
- `fixtures/` — синтетические фикстуры метаданных LRCLIB (без защищённых текстов).

## Скрипты и сборка
- `scripts/test-ipad.sh` — выбор iPad-симулятора и запуск XCTest на macOS.
- `scripts/package-ipad.ps1` — перепаковка Release ZIP в неподписанный IPA на Windows.
- `bench/run.mjs` — стенд сравнения моделей (mock по умолчанию, `--live` только с ключом владельца из окружения; пределы `--max-requests`/`--max-spend-micros`).
- `bench/providers.mjs` — адаптеры mock/RouterAI/GigaChat (ключи только из окружения).
- `bench/scenarios.mjs`, `bench/action-contract.json`, `bench/prices.json` — 50 сценариев по 11 категориям, общий контракт действий и реальный прайс для предела стоимости.
- `bench/snapshot-check.mjs`, `bench/snapshot-build.mjs`, `bench/snapshot-policy.mjs` — проверка и сборка чистой публичной копии (allowlist, path-safety, скраббер; без сети, по умолчанию без публикации; `--sync` пишет в публичную папку).
- `.github/workflows/ipad-ci.yml` — CI: XCTest + Release для устройства. Запуск вручную или тегом `ci/ipad-*`. Не запускать без подтверждения бюджетной квоты.

## Документация (корень)
- `PROJECT_STATUS.md` — актуальный статус, контрольные прогоны, следующий шаг.
- `PROJECT_MAP.md` — эта карта.
- `AGENTS.md` — постоянные инструкции агента (OpenCode + DeepSeek).
- `GOALS.md` — цели и границы вех.
- `TASK.md` — текущая задача вехи.
- `HANDOFF.md` — компактная передача проекта.
- `CHANGELOG.md` — журнал изменений по датам.
- `README.md` — обзор, бесплатная установка с Personal Team.
- `PROJECT_STATUS_2026-12-02.md` — историческая редакция (только при вопросе).

## Документация (docs/)
- `docs/PRODUCT_REQUIREMENTS.md`, `docs/FUNCTIONAL_SPEC.md` — требования и функциональная спецификация.
- `docs/ACCEPTANCE.md` — критерии приёмки.
- `docs/CI_WINDOWS.md` — локальная проверка на Windows.
- `docs/V10_2_IPAD_RETEST.md` — короткий чек-лист проверки v10.2 на iPad (поиск, очередь, регрессии).
- `docs/V10_3_IPAD_RETEST.md` — чек-лист проверки v10.3 на iPad (караоке из трёх строк, системная громкость, клавиатура и поиск, мелкие правки).
- `docs/V10_4_IPAD_RETEST.md` — чек-лист проверки v10.4 на iPad (однокнопочный поток и автоподбор, вертикальная прокрутка караоке, компактная громкость, закреплённое поле поиска, очистка запроса).
- `docs/V10_4_1_IPAD_RETEST.md` — чек-лист проверки v10.4.1 на iPad (объединённые жизненные циклы поиска, естественный переход, приоритет ручной очереди).
- `docs/V10_5_IPAD_RETEST.md` — чек-лист проверки v10.5 «Голосовая основа» на iPad (микрофон, разрешения, команды, Bluetooth, честность, поиск, регрессии).
- `docs/V10_5_1_IPAD_RETEST.md` — предыдущая физическая приёмка голосовой сессии.
- `docs/V10_5_2_IPAD_RETEST.md` — проверка слышимости после голоса, выбора конкретной записи и музыкальных исключений на iPad.
- `docs/V10_5_3_IPAD_RETEST.md` — приёмка контрольной версии, фактическая пауза, возврат звука, повторное прослушивание, Bluetooth и автопоток.
- `docs/V10_5_4_IPAD_RETEST.md` — проверка непрерывности музыки, приглушения, надёжности A2DP и фильтра автопотока.
- `docs/V10_5_5_IPAD_RETEST.md` — устойчивость воспроизведения после голосового хода, звук 10–40%, измерение времени переключения маршрута и классификация каталога.
- `docs/V10_5_6_IPAD_RETEST.md` — физическое сравнение постоянной аудиосессии и восстановления на каждый голосовой ход, A2DP и отсутствие фонового захвата.
- `docs/PLUSIK_CONTEXTUAL_HOST.md` — утверждённое будущее поведение контекстного ведущего.
- `docs/V10_6_PUBLIC_SNAPSHOT.md` — стратегия и результат проверки безопасной публичной копии v10.6 (копия создана как `plus-one-public`, приватный архив сохранён).
- `docs/V10_6_IPAD_RETEST.md` — чек-лист физической проверки сборки этапа B v10.6 (регрессия аудио v10.5.6, молчаливый успех, честность панели активации по имени).
- `docs/V10_6_STAGE_B_REPORT.md` — отчёт этапа B v10.6: зелёный CI-прогон, тесты, диагностический IPA, ограничения.
- `docs/IPAD_WINDOWS.md` — подпись и установка на iPad с Windows.
- `docs/ROADMAP.md` — последовательность вех.
- `docs/TECHNICAL_ARCHITECTURE.md`, `docs/PRODUCT_VISION.md`, `docs/DESIGN_PRINCIPLES.md`.
- `docs/reference/UI_APPROVED.webp` — утверждённый визуальный референс.
- `docs/reference/` — копии верхнеуровневых спецификаций для справки.
- `docs/SOURCES.md`, `docs/SPECIALIST_SKILLS.md`, `docs/PROJECT_INSTRUCTIONS.md`.
- `docs/history/` — исторические материалы, открывать редко.
- `docs/PROJECT_STATUS.md` — устаревшая редакция статуса v8.

## Ресурсы и артефакты
- `design/` — визуальные материалы владельца (`01_Logo` … `09_Backgrounds`), интеграция ждёт отдельной команды.
- `incoming/` — оригинал пользовательского TXT v10 (в `.gitignore`, не коммитится). `incoming/README.md` — описание.
- `reference/` и `reference/legacy/` — старые версии v7–v9 только для сравнения.
- `artifacts/` — результаты CI и локальные IPA (в `.gitignore`). Актуальный пакет: `artifacts/windows/PlusOne-iPadOS-v11.0.1-unsigned.ipa` (11.0.1, Build 28, SHA-256 `642EAC0E…`).
- `.agents/skills/` — проектные навыки: `plusone-ios-development`, `plusone-lyrics-debug`, `plusone-ci-qa`, `plusone-design-review`, `plusone-project-handoff`.

## Проверенная точка
- Актуальная веха — **v11.0.1 Build 28** (ветка `feature/v11.0.1-build28`, код `7e0cc94`). CI [50787818870](https://github.com/brandingburg-rgb/plus-one-public/actions/runs/50787818870): 254 модульных теста 0 провалов, Release для устройства success, единственный провал в UTF — пре-существующий флаки `testBuild26Review`. Неподписанный IPA `artifacts/windows/PlusOne-iPadOS-v11.0.1-unsigned.ipa`, 14 565 944 байт, SHA-256 `642EAC0E37B43DC854B557FAE7B76619DB8ED47587D56B8699884EBF2B267D06`. Физический iPad NOT VERIFIED.
- Принятая физически контрольная версия — **v10.5.6** (ветка `feature/v10.5.6-persistent-audio-session`, код `06d7fe4`, метка `v10.5.6-recovery-point`). Приёмка 07.12.2026: 18 PASS, 0 FAIL, 0 BLOCKED. Последний коммит сверяй через `git log -1 --oneline`.
- Текущая рабочая ветка Stage C — `feature/v10.6-live-ai-host` в `brandingburg-rgb/plus-one-public`. Приватный архив — `brandingburg-rgb/plus-one`. Базовая контрольная точка Stage B — `v10.6-stageB-recovery-point` (`c39b3f5`, 164 теста). [Отчёт Stage B](docs/V10_6_STAGE_B_REPORT.md) · [Отчёт Stage C](docs/V10_6_STAGE_C_REPORT.md)
- CI v10.5.6: 47793853634 (99 модульных + 16 UI-тестов, Release для устройства). Локальный IPA v10.5.6: `artifacts/windows/PlusOne-iPadOS-v10.5.6-unsigned.ipa`, SHA-256 `53C29EB131FBA198C27DFC1EE69FD0EA26EB623A0DE50899EA35EC64ECF1D8B4`.
- Этап B v10.6: **CI зелёный** ([48048185099](https://github.com/brandingburg-rgb/plus-one-public/actions/runs/48048185099), 164 теста, 0 отказов); диагностический IPA `artifacts/windows/PlusOne-iPadOS-v10.6-stageB-unsigned.ipa`, SHA-256 `F7ABED2D5C9F466CAB14D3F7C6FF6B70F57659F6DDDC8F058E8D52FA5E3DBAB4`; отчёт — `docs/V10_6_STAGE_B_REPORT.md`.
- Предыдущие принятые версии: v10.5.3 (`2c330aa`, `v10.5.3-recovery-point`), v10.5 (`98c514c`), v10.2.2 (`5879d0f`).
- Для сборки IPA локально: `scripts/package-ipad.ps1` требует PowerShell 7+; на PowerShell 5.1 совместимая копия использует предзагрузку `System.IO.Compression` и удаление существующего назначения перед `Move`.
