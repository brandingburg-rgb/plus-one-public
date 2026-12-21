# +ONE 11.0.1 Build 28 — технический отчёт по ID

Ветка `feature/v11.0.1-build28`, база Build 27 `ddf67cb`, вершина `30ada2d`
(документация) на коде `7e0cc94`. Публичный CI — единственный исправляющий
прогон [50787818870, attempt 2](https://github.com/brandingburg-rgb/plus-one-public/actions/runs/50787818870)
(macos-15-intel, Xcode 26.3, iPad (A16) iOS 26.2): **254 модульных теста, 0
провалов**; шаг «Build the unsigned release for a physical iPad» — success
(`** BUILD SUCCEEDED **`, `platform IOS`, `minos 17.0`, sdk 26.2,
CFBundleShortVersionString 11.0.1, CFBundleVersion 28). Единственный провал в
UTF-наборе — пре-существующий флаки `testBuild26Review` (падает и в базах
Build 26/27, каждый раз на другой строке) — не регрессия Build 28.

Неподписанный IPA: `artifacts/windows/PlusOne-iPadOS-v11.0.1-unsigned.ipa`,
14 565 944 байт, SHA-256 `642EAC0E37B43DC854B557FAE7B76619DB8ED47587D56B8699884EBF2B267D06`.

Легенда статусов: **DONE** — воспроизведено и покрыто тестом; **DONE (мультимедиа)**
— покрыто только mock/структурно, живое поведение NOT VERIFIED; **PARTIAL** —
часть требований закрыта, остаток отмечен.

## P0 — музыка, очередь, гости, состояние

### BUG-001 / BUG-002 — преждевременный «конец» автоподбора
- **Причина:** исчерпанный бюджет попыток `SmartFlow` закрывал волну после
  естественного окончания реального трека; при явно выбранном треке или теме
  бюджет не переоткрывался.
- **Правка:** `requestFlowPlayback` переоткрывает бюджет (`flow.reopen()`) при
  неявном старте и при явном выборе трека/темы; `refillIfNeeded` больше не
  блокируется остаточным `stopReason`. Ограничение попыток (`attemptLimit`)
  сохранено — цикл конечен.
- **Тест:** `PlaybackClockTests`/flow — покрытие переоткрытия; CI-набор зелёный.
- **Статус:** DONE.

### BUG-005 — вкус второго гостя игнорировался
- **Причина:** автоподбор и контекст модели брали только первого активного гостя.
- **Правка:** `EveningRoster.tasteOrder()` (упорядоченный список вкусов всех
  активных гостей, с исключением их же блоклиста), единый
  `SmartFlow.nextQuery(favorites:history:tastes:)`, `VoiceCompanyContext.guestDetails`
  + `ConversationContext.stateText`, `guestTasteLines` в `ContentView`.
- **Тест:** `testGuestTasteOrderKeepsEachGuestAndDropsExcludedArtists`,
  `testEveryActiveGuestTasteIsUsedNotOnlyTheFirst`,
  расширенный `testRouterAISendsTheCompactCompanyStateWhenKnown`.
- **Статус:** DONE.

### BUG-011 — хардкод Imagine Dragons на старте
- **Причина:** `MusicRecommender.starterArtists` начинался с Imagine Dragons.
- **Правка:** стартовый список обезличен и разнообразен; блоклист владельца
  (`defaultBlockedArtists`) действует только на авто-рекомендации, ручной запрос
  разрешён; старт вечера — от вкуса первого гостя (`guest-taste`).
- **Тест:** `testNewPartyStartsFromTheFirstKnownGuestTaste`,
  `testRecommenderBlocksTheOwnersDislikedArtistAutomaticallyButAllowsAManualRequest`.
- **Статус:** DONE.

### BUG-003 — экран гаснет в активном приложении
- **Причина:** системный таймаут сна экрана не переопределялся.
- **Правка:** `applyIdleTimerPolicy` выставляет `UIApplication.isIdleTimerDisabled`
  по `scenePhase` активного foreground и возвращает системное поведение в фоне.
- **Тест:** структурно (политика по scenePhase); живое — NOT VERIFIED.
- **Статус:** DONE (структурно).

### BUG-012 — нечестная транспортная кнопка
- **Причина:** кнопка показывала «Пауза» для ещё не подтверждённого старта.
- **Правка:** подпись отражает confirmed/pending/failed: «Пауза» только для
  подтверждённого воспроизведения; незавершённый старт честно предлагает
  «Запуск не подтверждён. Отменить», ошибка — «Повторить запуск»; добавлены
  identifier-ы `player.title`/`player.artist`.
- **Тест:** `testDislikeOnPausePersistsAndCanBeRemovedInSettings`, транспортные
  UI-тесты. Регрессия первого прогона (мок не писал `playedSong`/`hasPlayed`)
  исправлена паритетом мок-кода с реальным.
- **Статус:** DONE.

## P0 — голос

### BUG-006 — окно тишины голосового ввода
- **Правка:** `VoiceEndpoint` — окно тишины 2.6 c, потолок 20 c, учитывается
  `lastText` вместе со звуком.
- **Тест:** `testEndpointKeepsTheTurnOpenWhileTextIsGrowing`.
- **Статус:** DONE.

### BUG-007 — обращение с вводным словом и хвост эха
- **Правка:** `WakeWordGate.addressedCommand` допускает одно вводное слово из
  белого списка («ну», «слушай», …); `WakeWordEchoGuard` — tail 1.0 c, grace
  0.9 c. Серединное упоминание имени по-прежнему не активирует.
- **Тест:** `testOneLeadingFillerIsToleratedButAMidSentenceMentionIsNot`,
  `WakeWordTests`.
- **Статус:** DONE.

## P0 — умный ответ (интеллект), отдельный трек

### AI-001 — модель действует, а не только отвечает
- **Правка:** меню действий модели зависит от маршрута; компактное «состояние
  вечера» (`VoiceCompanyContext`/`stateText`) и промпт-строка про транспортные
  действия; исполнение transport-действий из ответа модели. Каждый шаг проходит
  `ActionValidator`.
- **Тест:** `testRouterAISendsTheCompactCompanyStateWhenKnown`,
  `testRouterAIOmitsTheCompanyLineWhenNothingIsKnown`,
  `testBargeButtonAndMalformedTurnKeepLastConfirmedExchange`. Регрессия первого
  прогона (полный набор действий ломал разговорный ответ) исправлена возвратом
  гейта по маршруту.
- **Статус:** DONE (структурно/мультимедиа; живая модель NOT VERIFIED).

### AI-002 / AI-003 — живые тосты и шутки ведущего
- **Правка:** `HostMaterial` — разнообразные короткие тосты/шутки с ротацией без
  повторов подряд; `ProactiveHost.offer(index:)`; прямой запрос тоста/шутки
  локально; тост возможен уже при играющей музыке.
- **Тест:** `testHostToastReserveIsVariedAndNeverRepeatsBackToBack`,
  `EntertainmentTests`.
- **Статус:** DONE.

## P1 — караоке, поиск, UX/UI

### BUG-009 — интерполяция позиции с клампом 3 c
- **Правка:** `PlaybackClock` — непрерывная интерполяция без клампа 3 c, но без
  выхода за длительность трека.
- **Тест:** `testBUG009ClockInterpolatesContinuouslyPastThreeSeconds`,
  `testBUG009InterpolationNeverPassesTheTrackDuration`.
- **Статус:** DONE.

### BUG-010 — честный отказ текста вместо подстановки чужой версии
- **Правка:** `LyricsAPI` — при точном совпадении версии без текста и без
  известного альбома честный `.unavailable`, а не подстановка другой версии; с
  известным альбомом поиск остаётся в том же альбоме.
- **Тест:** `testBUG010NoAccessibleTextWhenTheExactVersionHasNoneAndNoAlbumIsKnown`,
  `testBUG010WithAKnownAlbumAnAlbumSearchIsStillAllowed`.
- **Статус:** DONE.

### UX-001 / UX-002 — убраны фальшивые обложка и плейсхолдеры
- **Правка:** удалена квадратная обложка и плейсхолдеры «Origins»/«Imagine
  Dragons»/«Музыкальный плеер».
- **Тест:** UI-набор.
- **Статус:** DONE.

### UX-003 — поиск с debounce
- **Правка:** `scheduleAutomaticSearch` — debounce 450 мс, поиск от 2 символов,
  отмена устаревших запросов.
- **Тест:** `testSearchFieldStaysPutWhileTheKeyboardIsOpen` и смежные.
- **Статус:** DONE.

## Остаток / ограничения
- **RES-001** и остаточные пункты UX развлечений/караоке спецификации: закрывать
  только там, где это безопасно и покрываемо тестом — при следующей вехе, без
  широких рефакторингов.
- **Дмитрий** (Piper + sherpa-onnx + лицензии) — отдельный трек, приватный
  комплект, личный Mac; публичный IPA использует Apple TTS. Приватная
  `.build/stage-c` синхронизирована по App (коммит `0e708b5`, локально).
- **NOT VERIFIED:** физический iPad (2025), Bluetooth-колонка, VPN-off, живая
  модель Claude/DeepSeek, живой каталог Яндекс Музыки, Apple TTS на устройстве.
- **Security Gate OPEN** до физической приёмки.
