# +ONE v10.6 — отчёт по этапу B (AI & Wake Word Foundation)

Версия **10.6**, сборка **14**, идентификатор `app.plusone.ipad`, минимум iPadOS 17.
Ветка `feature/v10.6-ai-wake-foundation` от принятой v10.5.6 (`06d7fe4`, метка
`v10.5.6-recovery-point`). Это **диагностическая** сборка-основа: реальная модель к
живому голосовому ходу не подключена, активация по имени — только opt-in proof of
concept из технической панели. Аудиопуть принятой v10.5.6 не изменён.

## 1. Итог

- **macOS CI на публичном репозитории прошёл полностью.**
  [Прогон 48048185099](https://github.com/brandingburg-rgb/plus-one-public/actions/runs/48048185099)
  на коммите `c39b3f5` (`main`, `brandingburg-rgb/plus-one-public`) — **успех, 24m8s**,
  раннер `macos-15-intel`.
- **164 автотеста, 0 отказов, 0 пропусков:** 148 модульных + 16 UI. Xcode **26.3**
  (сборка `17C529`), симулятор **iPad (A16) / iOS 26.2**.
- **Диагностический IPA этапа B собран** и проверен (см. §4).
- Локально на Windows: `node --test Tests/*.mjs` — **71/71**, статический разбор Swift
  (Tree-sitter) — OK, `git diff --check` — чисто.

## 2. Воспроизводимые команды и доказательства

**Локальные (Windows, без Swift/iOS SDK):**

```
node --test Tests/*.mjs
git diff --check
node .build/validation/swift-parse-check.mjs \
  .build/validation/node_modules/tree-sitter-wasms/out/tree-sitter-swift.wasm <файлы>
```

**macOS CI (публичный репозиторий, бесплатные GitHub-раннеры):**

```
gh workflow run ipad-ci.yml --repo brandingburg-rgb/plus-one-public
gh run view 48048185099 --repo brandingburg-rgb/plus-one-public --log
gh run download 48048185099 --repo brandingburg-rgb/plus-one-public --dir artifacts/ci-48048185099
```

Внутри `bash scripts/test-ipad.sh` выполняет `xcodebuild test` для iPad-симулятора,
затем Release-сборку `generic/platform=iOS` с `CODE_SIGNING_ALLOWED=NO`.

**Артефакт CI:** `plusone-ipad-48048185099-1`
(id `16164635311`, ~95 МБ) — сохранён в `artifacts/ci-48048185099/`. Содержит
`PlusOne.xcresult`, `test-summary.json`, 11 PNG-скриншотов, `xcodebuild.log`,
`platform.log`, `version.log` и неподписанный Release ZIP + IPA для устройства.

**Отчёт тестов (`test-summary.json`):**

| Всего | Пройдено | Отказов | Ожидаемых отказов | Пропущено |
|------:|---------:|--------:|------------------:|----------:|
| 164 | 164 | 0 | 0 | 0 |

Выписка из `--log` (`Test Suite 'All tests' passed`):

```
Executed 148 tests, with 0 failures (0 unexpected) in 17.454 (17.614) seconds
Executed 16 tests, with 0 failures (0 unexpected) in 400.223 (400.251) seconds
```

**Платформа устройства (`platform.log`, `version.log`):**

```
platform IOS   minos 17.0   sdk 26.2   tool LD 1230.1
version 10.6
```

## 3. Что сделано в этапе B

- **§3 — P0 независимого обзора.** Честная асинхронная проверка Apple Speech с явным
  состоянием `WakeWordAvailability`; чистые `WakeWordGate`/`WakeWordEchoGuard`;
  реальный ограниченный таймаут `AIHost` (`TimeoutRace`) с владением requestID и
  отдельным исходом `.cancelled`; разбор отрицаний, команд третьих лиц в кавычках,
  неоднозначности, ментальных пожеланий и запрет противоположного действия; общий
  контракт действий `bench/action-contract.json`.
- **§4 — безопасный публичный snapshot.** `bench/snapshot-policy.mjs` (allowlist +
  path-safety + скраббер PII/секретов), усиленные `snapshot-build.mjs`/`snapshot-check.mjs`
  (сборка из закреплённого `git archive`, гейт безопасного сброса, скан секретов с
  отказом публиковать). Результат проверки: **CLEAN**. `docs/reference/UI_APPROVED.webp`
  исключён (права не подтверждены).
- **§5 — публичный репозиторий.** `brandingburg-rgb/plus-one-public` — чистая
  одноразовая копия с GitHub noreply-автором, без старой истории; приватный архив
  `brandingburg-rgb/plus-one` сохранён.
- **§6–7 — провайдеры и стенд.** Реальные адаптеры RouterAI/GigaChat (ключи только из
  окружения), пределы `--max-requests` и `--max-spend-micros` по реальному прайсу;
  50 синтетических сценариев по 11 категориям с раздельными метриками.
- **§8 — честная активация по имени.** Помодульная диагностика, `validatedOnDevice=false`
  по умолчанию, opt-in панель (по умолчанию выключена), одно действие отключает,
  фоновый разговор в LLM не уходит, на собственную озвучку не реагирует.
- **§9–10 — без регрессии.** `App/AudioSessionCoordinator.swift` побайтово совпадает с
  меткой `v10.5.6-recovery-point`; `.silentSuccess` подтверждён тестами.
- **§11 — что выявил CI.** Три реальные ошибки компиляции этапа B (несоответствие
  `Error`, `@MainActor` в default-аргументах, `await` внутри autoclosure `XCTAssertEqual`),
  затем **один реальный дефект продукта** — `WakeWordGate.startsWithName` считал более
  длинное слово с дефисом («плюсик-друг») именем (`normalize` превращает дефис в
  пробел; теперь требуется настоящий разделитель) — и четыре отказавших теста, плюс
  20-минутный предел задания.
- **§12 — версия.** `MARKETING_VERSION=10.6`, `CURRENT_PROJECT_VERSION=14`.

## 4. Диагностический IPA

```
scripts/package-ipad.ps1 -ReleaseZip <Release ZIP из CI> `
  -OutputIpa artifacts/windows/PlusOne-iPadOS-v10.6-stageB-unsigned.ipa
```

- Файл: `artifacts/windows/PlusOne-iPadOS-v10.6-stageB-unsigned.ipa` (900 824 байта).
- **SHA-256:** `F7ABED2D5C9F466CAB14D3F7C6FF6B70F57659F6DDDC8F058E8D52FA5E3DBAB4`.
- Архитектура **arm64**, платформа **iOS device**, минимум **17.0.0**.
- Состав: `Payload/PlusOne.app/{PlusOne, Info.plist, PkgInfo}` — минимальный бандл.
- `Info.plist`: идентификатор `app.plusone.ipad`, версия `10.6`, сборка `14`,
  наличие `NSMicrophoneUsageDescription` и `NSSpeechRecognitionUsageDescription`.
- **Секретов нет:** скан содержимого ZIP на маркеры `ROUTERAI_API_KEY`,
  `GIGACHAT_CREDENTIALS`, `sk-*`, `Bearer *`, `api_key` — находок нет; модель и ключи в
  IPA не входят.

## 5. Ограничения

- **BLOCKED до ключей владельца:** реальные прогоны моделей (RouterAI/GigaChat) не
  выполнялись — ключей в окружении нет, бюджет ≤ 50 ₽ не расходовался. Модель **не** в
  живом голосовом контуре: план к исполнению проверен mock- и юнит-тестами.
- **BLOCKED до устройства:** качество активации по имени, ложные срабатывания на
  собственную озвучку и живой звук подтверждаются только на iPad. Статус — «НЕ
  подтверждена на устройстве».
- Аудиопуть принятой v10.5.6 не изменялся; это подтверждается побайтовым совпадением
  `AudioSessionCoordinator.swift` с меткой и прохождением регрессионных тестов, а также
  требует физической проверки на iPad ([чек-лист `docs/V10_6_IPAD_RETEST.md`](V10_6_IPAD_RETEST.md)).
- Публичная копия — без старой истории и с noreply-автором; приватный архив сохранён.

## 6. Следующий шаг

1. Физическая проверка на iPad по [`docs/V10_6_IPAD_RETEST.md`](V10_6_IPAD_RETEST.md):
   отсутствие регрессии аудио v10.5.6, молчаливый успех очевидных команд, честность
   панели активации по имени.
2. При появлении ключей владельца — реальный прогон стенда §6/§7 в пределах 50 ₽ и
   выбор модели.
