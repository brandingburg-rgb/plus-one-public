import UIKit
import CoreGraphics
import Foundation
import XCTest

@MainActor
final class PlusOneUITests: XCTestCase {
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--mock-playback"]
        app.launch()
        return app
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testFiveChangesAndThreeTabs() {
        let app = launch()
        for suffix in ["B","C","A","B","C"] {
            let next = app.buttons["Следующий трек"]
            XCTAssertTrue(next.waitForExistence(timeout: 8))
            next.tap()
            XCTAssertTrue(app.staticTexts["Тестовый трек " + suffix].waitForExistence(timeout: 6))
        }
        for tab in ["tab.karaoke","tab.entertainment","tab.music"] { app.buttons[tab].tap() }
        XCTAssertTrue(app.staticTexts["Тестовый трек C"].exists)
        XCTAssertTrue(app.buttons["Пауза"].exists)
    }

    func testBuild26Review() {
        let app = XCUIApplication()
        app.launchArguments = ["--mock-playback","--review26","--voice-mock","--voice-phrase=пауза"]
        app.launch()
        defer { XCUIDevice.shared.orientation = .landscapeLeft }
        func pair(_ name: String) {
            for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
                XCUIDevice.shared.orientation = orientation
                Thread.sleep(forTimeInterval: 0.65)
                capture("26 " + name + (orientation == .portrait ? " Portrait" : " Landscape"))
            }
        }
        XCTAssertTrue(app.buttons["voice.button"].waitForExistence(timeout: 10))
        pair("Music")
        app.buttons["voice.button"].tap()
        XCTAssertTrue(app.staticTexts["voice.answer"].waitForExistence(timeout: 8))
        pair("Bubble")
        app.buttons["tab.karaoke"].tap()
        pair("Karaoke")
        app.buttons["evening.guests"].tap()
        let add = app.buttons["guest.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.tap()
        pair("Guest")
        let avatar = app.buttons["guest.avatar"]
        let brand = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Фирменный аватар")).firstMatch
        // A SwiftUI `Menu` in this form publishes the whole row as one
        // accessibility element but keeps only its title tappable, so a tap at
        // the row centre never opens it. Tap the title's own coordinates, and
        // retry because a popover can also come and go around the orientation
        // change.
        func openAvatarMenu() -> Bool {
            if brand.exists { return true }
            for _ in 0..<4 {
                let title = avatar.staticTexts["Выбрать аватар"].firstMatch
                let inner = avatar.buttons.firstMatch
                if title.exists {
                    title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                } else if inner.exists {
                    inner.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                } else {
                    avatar.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.5)).tap()
                }
                if brand.waitForExistence(timeout: 3) { return true }
            }
            return brand.exists
        }
        // On iPad a Menu is a popover with a full-screen dismiss region, so a
        // tap outside closes it. Do not tap the item itself: when the popover
        // element's frame is not resolvable, reading `isHittable` fails the
        // test with "Activation point invalid". Dismiss from the outside and
        // verify it actually closed, retrying at another point if needed.
        func dismissAvatarMenu() {
            let outside = [CGVector(dx: 0.12, dy: 0.18), CGVector(dx: 0.9, dy: 0.9)]
            for _ in 0..<3 {
                for point in outside {
                    app.coordinate(withNormalizedOffset: point).tap()
                    if !brand.exists { return }
                }
            }
        }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            Thread.sleep(forTimeInterval: 0.7)
            XCTAssertTrue(openAvatarMenu(), "menu item 'Фирменный аватар' did not appear\n\(app.debugDescription)")
            Thread.sleep(forTimeInterval: 0.4)
            capture(orientation == .portrait ? "26 Avatar Portrait" : "26 Avatar Landscape")
            dismissAvatarMenu()
        }
        func reveal(_ control: XCUIElement) {
            // The green Build 26 test revealed the save button with app.swipeUp,
            // so use the same target. The memory toggle sits above the save
            // button, so after saving it may need the other direction: down
            // first, then up.
            for _ in 0..<4 {
                if control.exists && control.isHittable { return }
                app.swipeUp()
            }
            for _ in 0..<4 {
                if control.exists && control.isHittable { return }
                app.swipeDown()
            }
            XCTAssertTrue(control.isHittable, "\(control) never became hittable")
        }
        let save = app.buttons["Сохранить постоянный профиль"]
        reveal(save)
        save.tap()
        // The toggle's accessibility label can arrive with minor variants once
        // the guest is saved; match on its stable prefix.
        let memory = app.switches.matching(
            NSPredicate(format: "label CONTAINS %@", "Память")).firstMatch
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            Thread.sleep(forTimeInterval: 0.7)
            reveal(memory)
            capture(orientation == .portrait ? "26 Memory Portrait" : "26 Memory Landscape")
        }
        // Several screens have a "Готово" button; prefer the Guests sheet's own
        // navigation bar, fall back to the first match if the title differs.
        let done = app.navigationBars["Гости"].buttons["Готово"].firstMatch
        if done.exists && done.isHittable { done.tap() }
        else { app.buttons["Готово"].firstMatch.tap() }
        app.buttons["tab.entertainment"].tap()
        pair("Games")
        app.buttons["game.Викторина"].tap()
        pair("Quiz setup")
        app.buttons["entertainment.start"].tap()
        pair("Question")
        app.buttons["game.choice.1"].tap()
        pair("Correct")
        app.buttons["Следующий вопрос"].tap()
        app.buttons["game.choice.0"].tap()
        pair("Incorrect")
        app.buttons["entertainment.finish"].tap()
        pair("Results")
        app.buttons["settings.menu"].tap()
        let link = app.buttons["Голос и продолжение разговора"]
        if !link.isHittable { app.swipeUp() }
        if link.isHittable { link.tap(); pair("Voice") }
    }

    func testV11PersonalitySettingsReachAndCapture() {
        let app = launch()
        defer { XCUIDevice.shared.orientation = .landscapeLeft }
        XCTAssertTrue(app.buttons["settings.menu"].waitForExistence(timeout: 10))
        app.buttons["settings.menu"].tap()
        let personality = app.buttons["Характер Плюсика"]
        if !personality.isHittable { app.swipeUp() }
        XCTAssertTrue(personality.waitForExistence(timeout: 6), app.debugDescription)
        if personality.isHittable {
            personality.tap()
            // Assert the new screen is really on show before capturing it.
            let header = app.staticTexts["Инициативность ведущего"]
            XCTAssertTrue(header.waitForExistence(timeout: 6) || app.navigationBars["Характер Плюсика"].exists)
            for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
                XCUIDevice.shared.orientation = orientation
                Thread.sleep(forTimeInterval: 0.6)
                capture(orientation == .portrait ? "27 Personality Portrait" : "27 Personality Landscape")
            }
        }
    }

    func testEveningGuestsDoNotResetPlayback() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 10))
        let queue = app.buttons["music.upNext"].label
        app.buttons["evening.guests"].tap()
        let add = app.buttons["guest.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        add.tap()
        add.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Гость 2")).firstMatch.exists)
        app.buttons["Готово"].tap()
        XCTAssertTrue(app.buttons["Пауза"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["music.upNext"].label, queue)
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].exists)
    }

    func testTransportFitsBothOrientationsAndShortWindow() {
        let app = XCUIApplication()
        app.launchArguments = ["--mock-playback", "--short-player"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        defer { XCUIDevice.shared.orientation = .landscapeLeft }
        XCTAssertTrue(app.staticTexts["voice.answer"].waitForExistence(timeout: 10))
        let next = app.buttons["Следующий трек"]
        let previous = app.buttons["Предыдущий трек"]
        let queue = app.buttons["music.upNext"]
        let pause = app.buttons["Пауза"]
        let seek = app.descendants(matching: .any).matching(identifier: "playback.seek").firstMatch
        let volume = app.descendants(matching: .any).matching(identifier: "music.volume").firstMatch
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            let tab = app.buttons["tab.music"]
            XCTAssertTrue(tab.waitForExistence(timeout: 5))
            for control in [next, previous, pause, queue, seek, app.buttons["voice.button"]] {
                XCTAssertTrue(control.isHittable, control.label)
                XCTAssertGreaterThanOrEqual(control.frame.minY, app.textFields["music.search"].frame.maxY)
                XCTAssertLessThanOrEqual(control.frame.maxY, tab.frame.minY)
                XCTAssertTrue(app.frame.contains(control.frame))
            }
            XCTAssertTrue(volume.exists)
            XCTAssertLessThanOrEqual(seek.frame.maxY, pause.frame.minY)
            XCTAssertLessThanOrEqual(pause.frame.maxY, volume.frame.minY)
            XCTAssertLessThanOrEqual(volume.frame.maxY, tab.frame.minY)
            XCTAssertFalse(queue.frame.intersects(next.frame))
            XCTAssertLessThanOrEqual(app.staticTexts["voice.answer"].frame.maxY, queue.frame.minY)
            capture(orientation == .portrait ? "13 Portrait" : "14 Short landscape")
        }
        pause.tap()
        app.buttons["Воспроизвести"].tap()
        next.tap()
        XCTAssertTrue(app.staticTexts["Тестовый трек B"].waitForExistence(timeout: 5))
        previous.tap()
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 5))
        queue.tap()
        XCTAssertTrue(app.navigationBars["Далее"].waitForExistence(timeout: 5))
        app.buttons["Готово"].tap()
        app.terminate()
        app.launchArguments = ["--mock-playback", "--empty-player"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Найди песню выше или нажми Play."].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Воспроизвести"].isHittable)
        XCTAssertTrue(queue.isHittable)
        capture("15 Empty")
    }

    func testEntertainmentAndVisibleQueueKeepMockMusicPlaying() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["music.upNext"].exists)
        app.buttons["tab.entertainment"].tap()
        XCTAssertTrue(app.buttons["entertainment.start"].waitForExistence(timeout: 5))
        app.buttons["entertainment.start"].tap()
        XCTAssertTrue(app.buttons["entertainment.finish"].exists)
        app.buttons["entertainment.finish"].tap()
        XCTAssertTrue(app.staticTexts["Игра завершена"].exists)
        capture("12 Entertainment")
        app.buttons["tab.music"].tap()
        XCTAssertTrue(app.buttons["Пауза"].exists)
    }

    private func launchVoice(_ phrase: String, extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--mock-playback", "--voice-mock", "--voice-phrase=\(phrase)"] + extra
        app.launch()
        return app
    }

    func testKaraokeTabsPlaybackAndRetry() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Пауза"].exists)
        capture("01 Music")
        app.buttons["tab.karaoke"].tap()
        let active = app.descendants(matching: .any).matching(identifier: "karaoke.activeLine").firstMatch
        XCTAssertTrue(active.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["voice.button"].exists)
        let karaokeSeek = app.descendants(matching: .any).matching(identifier: "playback.seek").firstMatch
        XCTAssertTrue(karaokeSeek.exists)
        XCTAssertEqual(karaokeSeek.frame.midX, app.frame.midX, accuracy: 30)
        XCTAssertEqual(active.label, "Строка A1")
        app.buttons["Раньше"].tap()
        XCTAssertTrue(app.staticTexts["+0.25 с"].exists)
        capture("02 Karaoke")
        app.buttons["tab.music"].tap()
        XCTAssertTrue(app.buttons["Пауза"].exists)
        app.buttons["Пауза"].tap()
        app.buttons["Следующий трек"].tap()
        app.buttons["tab.karaoke"].tap()
        XCTAssertTrue(app.staticTexts["Текст не загрузился"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Строка A1"].exists)
        app.buttons["Повторить запрос"].tap()
        XCTAssertTrue(active.waitForExistence(timeout: 5))
        XCTAssertEqual(active.label, "Строка B1")
        XCTAssertTrue(app.buttons["Воспроизвести"].exists)
        let seek = app.descendants(matching: .any).matching(identifier: "playback.seek").firstMatch
        XCTAssertTrue(seek.exists)
        seek.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap()
        waitForLabel("Строка B2", on: active)
        seek.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
        waitForLabel("Строка B1", on: active)
        app.buttons["Следующий трек"].tap()
        XCTAssertTrue(app.staticTexts["Текст пока не найден"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Повторить запрос"].exists)
        capture("03 Lyrics unavailable")
    }

    private func waitForLabel(_ text: String, on element: XCUIElement) {
        let label = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", text), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [label], timeout: 4), .completed)
    }

    func testKaraokeShowsOnlyThreeLinesAroundTheCurrentOne() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 8))
        app.buttons["tab.karaoke"].tap()
        let active = app.descendants(matching: .any).matching(identifier: "karaoke.activeLine").firstMatch
        XCTAssertTrue(active.waitForExistence(timeout: 5))
        XCTAssertEqual(active.label, "Строка A1")
        // The upcoming line is visible before it becomes active.
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "karaoke.line.1").firstMatch.exists)
        // The previous/current/next window never becomes a wall of text: at most
        // two neighbour identifiers exist next to the single active line.
        let lines = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'karaoke.line.'"))
        XCTAssertLessThanOrEqual(lines.count, 2)
        capture("04 Karaoke window")
    }

    func testKaraokeVerticalScrollKeepsLineIdentityAcrossChanges() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 8))
        // The button extends across its entire highlighted area, including
        // space away from the icon and label.
        app.buttons["tab.karaoke"].coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        let active = app.descendants(matching: .any).matching(identifier: "karaoke.activeLine").firstMatch
        XCTAssertTrue(active.waitForExistence(timeout: 5))
        XCTAssertEqual(active.label, "Строка A1")
        // Seek forward: line 2 becomes the single current line and line 1 moves
        // up to be the previous line, keeping its identity.
        let seek = app.descendants(matching: .any).matching(identifier: "playback.seek").firstMatch
        XCTAssertTrue(seek.exists)
        seek.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)).tap()
        waitForLabel("Строка A2", on: active)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "karaoke.line.0").firstMatch.exists)
        // Only one line is ever the active (centred) line during the animation.
        let actives = app.descendants(matching: .any).matching(identifier: "karaoke.activeLine")
        XCTAssertEqual(actives.count, 1)
        capture("05 Karaoke vertical scroll")
    }

    func testSearchFieldStaysPutWhileTheKeyboardIsOpen() {
        let app = launch()
        let field = app.textFields["music.search"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        let resting = field.frame
        let submit = app.buttons["Найти"]
        field.tap()
        field.typeText("Test")
        XCTAssertTrue(field.isHittable)
        XCTAssertEqual(field.value as? String, "Test")
        // The top bar stays pinned in the safe area; the player area and the
        // mascot step aside so the field, the typed text and "Найти" always fit
        // above the keyboard and never slip under the clock/date area.
        XCTAssertGreaterThanOrEqual(field.frame.minY, 8)
        XCTAssertTrue(submit.isHittable)
        if app.keyboards.firstMatch.exists {
            XCTAssertLessThan(field.frame.maxY, app.keyboards.firstMatch.frame.minY)
        }
        // Submitting closes the keyboard and restores the normal layout.
        submit.tap()
        XCTAssertTrue(app.staticTexts["Ничего не найдено. Уточни запрос."].waitForExistence(timeout: 8))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertEqual(field.frame.minY, resting.minY, accuracy: 8)
    }

    func testLocalLikeSurvivesRelaunch() {
        let app = launch()
        let remove = app.buttons["Убрать лайк +ONE"]
        let add = app.buttons["Поставить лайк +ONE"]
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 8))
        if remove.exists { remove.tap() }
        add.tap()
        XCTAssertTrue(remove.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(remove.waitForExistence(timeout: 8))
        remove.tap()
        XCTAssertTrue(add.exists)
    }

    func testQueueEntryPointKeepsCurrentPlayback() {
        let app = launch()
        XCTAssertTrue(app.buttons["Пауза"].waitForExistence(timeout: 8))
        app.buttons["settings.menu"].tap()
        app.buttons["Поиск и очередь"].tap()
        XCTAssertTrue(app.textFields["queue.trackLink"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Очередь пуста"].exists)
        app.buttons["Готово"].tap()
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Пауза"].exists)
    }

    func testSearchCleanupAfterSubmitAndManualClear() {
        let app = launch()
        let field = app.textFields["music.search"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Test")
        app.buttons["Найти"].tap()
        XCTAssertTrue(app.staticTexts["Ничего не найдено. Уточни запрос."].waitForExistence(timeout: 8))
        // The query is kept so it can be retried after an error.
        XCTAssertEqual(field.value as? String, "Test")
        // The manual X clears the visible field and the results. An empty text
        // field reports its placeholder, so accept either form.
        app.buttons["music.search.clear"].tap()
        let cleared = field.value as? String
        XCTAssertTrue(cleared == "" || cleared == "Песня или исполнитель", "field value was \(String(describing: cleared))")
        XCTAssertFalse(app.staticTexts["Ничего не найдено. Уточни запрос."].exists)
    }

    func testLandscapeSearchRemainsVisibleAndSubmissionRestoresControls() {
        let app = launch()
        let field = app.textFields["music.search"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Test Artist")
        // The keyboard can finish before accessibility publishes the final characters.
        let fullQuery = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Test Artist"), object: field
        )
        XCTAssertEqual(XCTWaiter.wait(for: [fullQuery], timeout: 8), .completed)
        XCTAssertEqual(field.value as? String, "Test Artist")
        XCTAssertTrue(field.isHittable)
        if app.keyboards.firstMatch.exists {
            XCTAssertLessThan(field.frame.maxY, app.keyboards.firstMatch.frame.minY)
        }
        app.buttons["Найти"].tap()
        XCTAssertTrue(app.staticTexts["Ничего не найдено. Уточни запрос."].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Пауза"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    func testSearchClosesOnEnqueueAndRetappingMusic() {
        let app = launch()
        let field = app.textFields["music.search"]
        for action in ["В очередь", "tab.music"] {
            XCTAssertTrue(field.waitForExistence(timeout: 8))
            field.tap()
            field.typeText("Flow Fixture")
            app.buttons["Найти"].tap()
            XCTAssertTrue(app.staticTexts["Fixture Track"].waitForExistence(timeout: 8))
            app.buttons[action].tap()
            XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["Fixture Track"].waitForNonExistence(timeout: 5))
            XCTAssertFalse((field.value as? String ?? "").contains("Flow Fixture"))
            XCTAssertTrue(app.buttons["Пауза"].exists)
        }
        app.buttons["settings.menu"].tap()
        app.buttons["Поиск и очередь"].tap()
        let item = app.staticTexts["Fixture Track"]
        XCTAssertTrue(item.waitForExistence(timeout: 6))
        item.swipeLeft()
        if app.buttons["Удалить"].exists { app.buttons["Удалить"].tap() }
        XCTAssertTrue(app.staticTexts["Очередь пуста"].waitForExistence(timeout: 5))
    }

    // MARK: - Voice foundation

    func testDislikeOnPausePersistsAndCanBeRemovedInSettings() {
        let app = launch()
        let item = app.buttons["music.dislike"]
        XCTAssertTrue(item.waitForExistence(timeout: 8))
        XCTAssertEqual(item.label, "Поставить дизлайк +ONE")
        app.buttons["Пауза"].tap()
        item.tap()
        XCTAssertEqual(item.label, "Снять дизлайк +ONE")
        XCTAssertTrue(app.buttons["Воспроизвести"].exists)
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(item.waitForExistence(timeout: 8))
        XCTAssertEqual(item.label, "Снять дизлайк +ONE")
        // An explicit Play is still possible for an excluded song.
        app.buttons["Пауза"].tap()
        app.buttons["Воспроизвести"].tap()
        XCTAssertTrue(app.buttons["Пауза"].exists)
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].exists)

        app.buttons["settings.menu"].tap()
        let restore = app.buttons["Вернуть в подбор: Тестовый трек A"]
        for _ in 0..<4 where !restore.isHittable {
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(restore.exists)
        restore.tap()
        XCTAssertTrue(app.staticTexts["Исключённых композиций пока нет"].exists)
        app.buttons["Готово"].tap()
        XCTAssertEqual(item.label, "Поставить дизлайк +ONE")
    }

    func testVoiceButtonShowsStateAndAnswer() {
        let app = launchVoice("пауза")
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 8))
        // The Plusik area exposes the host name and the resting state.
        XCTAssertTrue(app.staticTexts["Плюсик"].exists)
        let button = app.buttons["voice.button"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        let seek = app.descendants(matching: .any).matching(identifier: "playback.seek").firstMatch
        XCTAssertTrue(seek.exists)
        XCTAssertLessThan(seek.frame.maxX, button.frame.midX)
        XCTAssertLessThan(app.buttons["Следующий трек"].frame.maxX, button.frame.midX)
        capture("06 Plusik area")
        button.tap()
        // The recognized phrase and the short answer appear.
        let answer = app.staticTexts["voice.answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 8))
        XCTAssertTrue(answer.label.contains("паузу"))
        capture("07 Voice answer")
    }

    func testVoicePauseThenMusicStaysPaused() {
        let app = launchVoice("поставь на паузу")
        XCTAssertTrue(app.buttons["Пауза"].waitForExistence(timeout: 8))
        app.buttons["voice.button"].tap()
        // After the answer the music must not have resumed on its own.
        XCTAssertTrue(app.staticTexts["voice.answer"].waitForExistence(timeout: 8))
        sleep(2)
        XCTAssertTrue(app.buttons["Воспроизвести"].exists, "music must stay paused after an explicit pause")
        capture("08 Voice pause")
    }

    func testVoiceNextTrackThroughExistingController() {
        let app = launchVoice("следующая песня")
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 8))
        app.buttons["voice.button"].tap()
        let answer = app.staticTexts["voice.answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Тестовый трек B"].waitForExistence(timeout: 8))
        capture("09 Voice next")
    }

    /// P0 (Build 33): a voice turn only DUCKS the music; it must never pause it.
    /// Cancelling the turn therefore leaves the same track playing. The previous
    /// version of this test asserted the opposite (music paused for the turn and
    /// was restored on cancel) — that was exactly the "music stops" bug.
    func testVoiceCancellationKeepsMusicPlayingOnTheSameTrack() {
        let app = launchVoice("", extra: ["--voice-hold"])
        let voice = app.buttons["voice.button"]
        let cancel = app.buttons["Отменить"]
        let pause = app.buttons["Пауза"]
        let play = app.buttons["Воспроизвести"]
        XCTAssertTrue(pause.waitForExistence(timeout: 8))
        voice.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        // The music keeps playing (ducked) while the turn is active.
        XCTAssertTrue(pause.exists, "music must keep playing during a voice turn")
        XCTAssertFalse(play.exists, "a voice turn must never pause the music")
        cancel.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].exists)

        voice.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        app.buttons["Следующий трек"].tap()
        XCTAssertTrue(app.staticTexts["Тестовый трек B"].waitForExistence(timeout: 5))
        cancel.tap()
        // Cancelling must not stop the music or switch away from the new track.
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Тестовый трек B"].exists)
    }

    func testVoicePermissionDeniedReportsHonestly() {
        let app = launchVoice("включи музыку", extra: ["--voice-permission-denied"])
        XCTAssertTrue(app.staticTexts["Тестовый трек A"].waitForExistence(timeout: 8))
        app.buttons["voice.button"].tap()
        let answer = app.staticTexts["voice.answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 8))
        XCTAssertTrue(answer.label.contains("микрофон") || answer.label.contains("доступ"))
        capture("10 Voice permission")
    }

    func testSearchKeepsResultsWhenKeyboardIsDismissedByTappingOutside() {
        let app = launchVoice("пауза")
        let field = app.textFields["music.search"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Test")
        app.buttons["Найти"].tap()
        let empty = app.staticTexts["Ничего не найдено. Уточни запрос."]
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        // A tap on empty space (the dimmed player area behind the results)
        // dismisses the keyboard, and the visible results survive it. The
        // soft keyboard is asserted only when the simulator shows one.
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: keyboard)
            waitForExpectations(timeout: 5)
        }
        XCTAssertTrue(empty.waitForExistence(timeout: 4))
        capture("11 Search results kept")
    }
}
