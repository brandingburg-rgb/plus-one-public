# Установка +ONE на iPad с Windows

Пакет содержит Release-бинарник +ONE для iPadOS 17 и новее. Sideloadly подписывает его для конкретного iPad с помощью Apple Account. Для установки достаточно Windows и подключённого iPad.

Для проверки v10.5.6 используй `<workspace>\Desktop\+ONE\artifacts\windows\PlusOne-iPadOS-v10.5.6-unsigned.ipa`. [Чек-лист v10.5.6](V10_5_6_IPAD_RETEST.md)

## Первый запуск через Sideloadly

1. Скачай Windows-версию Sideloadly с сайта разработчика и установи указанные там компоненты Apple, если их нет. На время первой установки подключи разблокированный iPad кабелем и подтверди доверие к компьютеру. [Загрузки Sideloadly](https://sideloadly.io/#download) · [Требования для Windows](https://sideloadly.io/faq)
2. Выбери свой iPad и файл `PlusOne-iPadOS-v10.5.6-unsigned.ipa` в Sideloadly. Для обновления поверх прежней сборки используй тот же Apple Account и идентификатор `app.plusone.ipad`. Нажми **Start**. Учётные данные вводятся только в Sideloadly. [Руководство Sideloadly](https://sideloadly.io/faq)
3. Если iPad запросит доверие, открой **Настройки → Основные → VPN и управление устройством** и подтверди профиль. Если запросит режим разработчика, включи его в **Настройки → Конфиденциальность и безопасность → Режим разработчика** и подтверди после перезапуска iPad. Затем запусти +ONE с домашнего экрана. [Режим разработчика Apple](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)

При бесплатной подписи приложение действует 7 дней. До истечения срока подпиши его заново тем же Apple Account и с тем же идентификатором пакета. Так обновление может сохранить локальную очередь и настройки. Windows нужна для подписи и продления. Для обычного запуска установленного приложения ПК не нужен. [FAQ Sideloadly](https://sideloadly.io/faq)

## Запасной способ через AltServer

На Windows установи AltServer и необходимые компоненты Apple по руководству. С подключённым iPad нажми значок AltServer, удерживая **Shift**, и выбери **Sideload .ipa…**. Прямая установка через AltServer требует повторной подписи каждые 7 дней. Для обновлений через AltStore Classic используй штатное обновление срока подписи. [Установка AltServer на Windows](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows) · [Прямая установка IPA](https://faq.altstore.io/release-notes/altserver)

## Подготовка и границы проверки

CI собирает пакет для `generic/platform=iOS` и публикует IPA с `Payload/PlusOne.app`. Для уже скачанного Release ZIP на Windows можно запустить `./scripts/package-ipad.ps1 -ReleaseZip <путь-к-zip> -OutputIpa <путь-к-ipa>`. Проверяются формат пакета, arm64 и платформа iOS устройства. Фактическую подпись и установку подтверждает запуск на подключённом iPad.

## Проверка на физическом iPad

См. [сценарий приёмки v10.4.1](V10_4_1_IPAD_RETEST.md).
