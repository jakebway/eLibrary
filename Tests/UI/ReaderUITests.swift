import XCTest
import UIKit

/// Opens the test book in the simulator and drives the reader like a finger would, saving a screenshot at every step.
final class ReaderUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchArguments += ["-freshReaderPrefs"]
        app.launch()
    }

    // MARK: helpers

    @discardableResult
    func shot(_ name: String) -> UIImage {
        let s = XCUIScreen.main.screenshot()
        let a = XCTAttachment(screenshot: s)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        return s.image
    }

    func at(_ x: Double, _ y: Double) -> XCUICoordinate {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }

    func settle(_ s: Double = 1.0) { Thread.sleep(forTimeInterval: s) }

    /// Mean difference (0...1) between two screenshots.
    func diff(_ a: UIImage, _ b: UIImage) -> Double {
        func pixels(_ im: UIImage) -> [UInt8] {
            let w = 48, h = 96
            var data = [UInt8](repeating: 0, count: w * h)
            let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            if let cg = im.cgImage { ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h)) }
            return Array(data[(w * 6)...])
        }
        let p = pixels(a), q = pixels(b)
        var total = 0
        for i in 0..<min(p.count, q.count) { total += abs(Int(p[i]) - Int(q[i])) }
        return Double(total) / Double(min(p.count, q.count) * 255)
    }

    func openBook() {
        settle(3)
        shot("01-library")
        let title = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'UITest Book'")).firstMatch
        // The shelf is full of test comics, so search for the book (the filter chips sit under the status widget).
        let field = app.textFields.firstMatch
        if field.waitForExistence(timeout: 5) { field.tap(); field.typeText("UITest Book"); settle(1.5) }
        _ = title.waitForExistence(timeout: 6)
        XCTAssertTrue(title.exists, "could not find the test book on the shelf")
        title.tap()
        settle(20)                                  // first launch: the web engine can take a while to start
    }

    // MARK: tests

    func pageNumber() -> (page: Int, total: Int)? {
        at(0.5, 0.5).tap(); settle(0.8)           // show the bars
        defer { at(0.5, 0.5).tap(); settle(0.6) }  // and hide them again
        let pred = NSPredicate(format: "label MATCHES '.*Page [0-9]+ of [0-9]+.*'")
        let e = app.descendants(matching: .any).matching(pred).firstMatch
        guard e.waitForExistence(timeout: 4) else { return nil }
        let nums = e.label.components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }.compactMap { Int($0) }
        guard nums.count >= 2 else { return nil }
        return (nums[nums.count - 2], nums[nums.count - 1])
    }

    /// Pages must stay centred deep into a chapter, even with a margin that isn't a whole number of points.
    /// (Each page used to be a fraction of a point short, so by page 30 the text sat off centre with the next page peeking in.)
    func testAlignment() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments += ["-freshReaderPrefs", "-unevenMargins"]
        app.launch()
        openBook()
        var seen: [Int] = []
        for i in 1...30 {
            at(0.93, 0.5).tap(); settle(0.9)
            if i % 10 == 0 {
                shot("align-\(i)")
                if let p = pageNumber() { seen.append(p.page) }
            }
        }
        print("PAGETEST align pages: \(seen)")
    }

    /// One swipe must be one page, and leaving the app and coming back must land on the same page.
    func debugTable() -> String {
        let e = app.staticTexts["pageDebug"]
        return e.exists ? e.label : "(no debug)"
    }

    /// Press, drag and Highlight: the passage is tinted on the page and listed in the Notes tab.
    func testHighlight() {
        openBook()
        at(0.93, 0.5).tap(); settle(1.5)              // a page that is all text
        shot("hl-01-page")
        at(0.25, 0.35).press(forDuration: 0.9, thenDragTo: at(0.75, 0.45)); settle(1.5)
        shot("hl-02-picked")
        let item = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Highlight'")).firstMatch
        let menu = item.waitForExistence(timeout: 4)
        print("HLTEST menu shown: \(menu)")
        if menu { item.tap(); settle(2) }
        shot("hl-03-highlighted")
        at(0.5, 0.5).tap(); settle(1)
        let contents = app.buttons["Contents and bookmarks"]
        if contents.waitForExistence(timeout: 3) { contents.tap(); settle(1.2) }
        let notes = app.buttons["Notes"]
        if notes.waitForExistence(timeout: 3) { notes.tap(); settle(1.2) }
        shot("hl-04-notes")
        let count = app.staticTexts.matching(NSPredicate(format: "label MATCHES '[0-9]+ highlights?'")).firstMatch
        print("HLTEST notes: \(count.waitForExistence(timeout: 3) ? count.label : "none")")
        XCTAssertTrue(count.exists, "the highlight didn't reach the Notes tab")
    }

    /// The server list is read from the plugin's repository when the app opens; Settings says how long it is and how fresh.
    func testServerList() {
        app.terminate()
        app.launchArguments += ["-freshServerList"]
        app.launch()
        settle(25)
        app.buttons.matching(NSPredicate(format: "label == 'Settings'")).firstMatch.tap()
        settle(2)
        let line = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'servers, updated'")).firstMatch
        for _ in 0..<8 where !(line.exists && line.isHittable) { app.swipeUp(); settle(1) }
        print("PAGETEST servers: \(line.exists ? line.label : "missing")")
        shot("30-server-list")
        XCTAssertTrue(line.exists, "no server list line in Settings")
    }

    /// Makes the text bigger and smaller; the time each new layout takes is logged (`-relayoutTiming`). The simulator can't turn the phone, but this runs the same code.
    func testMorph() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments += ["-freshReaderPrefs", "-relayoutTiming"]
        app.launch()
        openBook()
        at(0.93, 0.5).tap(); settle(1.5)
        at(0.5, 0.5).tap(); settle(1)
        let look = app.buttons["Appearance"]
        XCTAssertTrue(look.waitForExistence(timeout: 4), "no Appearance button")
        look.tap(); settle(1.2)
        app.buttons["Font"].tap(); settle(1)
        shot("mo-00-before")
        let bigger = app.buttons.matching(NSPredicate(format: "label == 'A'")).element(boundBy: 1)
        XCTAssertTrue(bigger.waitForExistence(timeout: 3), "no bigger-text button")
        settle(1)
        bigger.tap(); bigger.tap(); settle(4)          // one smooth change (the video shows it)
        bigger.tap(); bigger.tap(); settle(4)
        let smaller = app.buttons.matching(NSPredicate(format: "label == 'A'")).element(boundBy: 0)
        smaller.tap(); smaller.tap(); smaller.tap(); smaller.tap(); settle(4)
        shot("mo-99-after")
    }

    func testPageNumbers() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments += ["-freshReaderPrefs", "-pageDebug"]
        app.launch()
        openBook()
        print("PAGETEST debug open: \(debugTable())")
        var seen: [Int] = []
        var totals: [Int] = []
        let first = pageNumber()
        print("PAGETEST start: \(String(describing: first))")
        if let f = first { seen.append(f.page) }
        for _ in 0..<10 {
            at(0.93, 0.5).tap(); settle(1.3)
            if let p = pageNumber() { seen.append(p.page); totals.append(p.total) }
        }
        print("PAGETEST pages: \(seen)")
        print("PAGETEST debug read: \(debugTable())")
        shot("pg-before-leaving")
        XCTAssertGreaterThan(seen.count, 5, "couldn't read the page number")
        XCTAssertEqual(Set(totals).count, 1, "total changed while reading: \(totals)")
        for i in 1..<max(seen.count, 1) { XCTAssertEqual(seen[i] - seen[i - 1], 1, "turn \(i) moved \(seen[i] - seen[i - 1]) pages: \(seen)") }
        let before = pageNumber()
        // Leave the app and come back (a full relaunch, so the saved place is what counts).
        XCUIDevice.shared.press(.home); settle(2)
        app.terminate()
        app = XCUIApplication()
        app.launchArguments += ["-pageDebug"]
        app.launch()
        openBook()
        print("PAGETEST debug reopen: \(debugTable())")
        shot("pg-after-return")
        let after = pageNumber()
        print("PAGETEST before=\(String(describing: before)) after=\(String(describing: after))")
        XCTAssertEqual(after?.total, before?.total, "total changed after reopening")
        XCTAssertEqual(after?.page, before?.page, "came back to page \(String(describing: after?.page)) instead of \(String(describing: before?.page))")
    }

    func testPaging() {
        openBook()
        var prev = shot("02-reader-open")

        at(0.5, 0.5).tap(); settle(1)               // hide the menus
        prev = shot("03-menus-hidden")

        at(0.93, 0.5).tap(); settle(2.5)            // right edge: next page
        var now = shot("04-next-page")
        XCTAssertGreaterThan(diff(prev, now), 0.002, "right edge tap should turn to the next page")
        prev = now

        at(0.07, 0.5).tap(); settle(2.5)            // left edge: back
        now = shot("05-previous-page")
        XCTAssertGreaterThan(diff(prev, now), 0.002, "left edge tap should go back")

        // Drag a page across (finger curl) and let go partway to see the curl.
        let start = at(0.9, 0.7), end = at(0.1, 0.7)
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.0)
        settle(2)
        shot("06-after-drag")

        // Turn forward many times to cross into the next chapter and time it.
        let t0 = Date()
        for i in 0..<30 { at(0.93, 0.5).tap(); settle(0.35); if i == 15 { shot("07-mid-run") } }
        let seconds = Date().timeIntervalSince(t0)
        print("UITEST thirty page turns took \(seconds) seconds")
        settle(3)
        shot("08-after-30-turns")
    }

    func testFormatAndScroll() {
        openBook()
        // Open the Aa sheet.
        let aa = app.buttons["Appearance"]
        XCTAssertTrue(aa.waitForExistence(timeout: 5), "Aa button")
        aa.tap(); settle(1.5)
        shot("10-format-sheet")
        let scroll = app.buttons["Scroll"]
        if scroll.waitForExistence(timeout: 3) { scroll.tap() } else { XCTFail("no Scroll option") }
        settle(1)
        at(0.115, 0.44).tap(); settle(5)              // the sheet's close button
        shot("11-scroll-mode")
        at(0.5, 0.8).press(forDuration: 0.05, thenDragTo: at(0.5, 0.3)); settle(1.5)
        shot("12-scrolled")
        at(0.5, 0.5).tap(); settle(1)
        shot("13-scroll-chrome")
    }

    func testLinks() {
        openBook()
        at(0.5, 0.5).tap(); settle(1)               // hide menus
        let before = shot("20-footnote-page")
        at(0.767, 0.896).tap(); settle(4)            // the [1] marker on page 1 ("Back to page" shows for 12 seconds)
        let after = shot("21-after-footnote-tap")
        XCTAssertGreaterThan(diff(before, after), 0.02, "tapping the footnote should jump to its note")
        // The menus should show a way back.
        at(0.5, 0.5).tap(); settle(1)
        shot("22-back-pill")
        let back = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'Back to page'")).firstMatch
        if back.waitForExistence(timeout: 3) { back.tap(); settle(3) } else { XCTFail("no Back to page pill") }
        shot("23-after-back")
    }

    // MARK: comics

    /// Library with a comic, the comic reader (Panel Zoom, edge taps, controls), then Discover's compass browser.
    func testComic() {
        settle(4)
        shot("c1-library")
        let title = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'UITest Comic'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 15), "comic on the shelf")
        title.tap()
        settle(8)
        shot("c2-open")
        at(0.5, 0.5).tap(); settle(1.5)              // first middle tap only hides the controls
        shot("c3-first")
        at(0.95, 0.5).tap(); settle(1.5)
        shot("c4-next")
        at(0.95, 0.5).tap(); settle(1.5)
        shot("c5-next")
        at(0.5, 0.3).press(forDuration: 0.05, thenDragTo: at(0.5, 0.75)); settle(1.5)   // swipe down: controls
        shot("c6-controls")
        let close = app.buttons["Close"]
        if close.waitForExistence(timeout: 3) { close.tap() } else { at(0.08, 0.07).tap() }
        settle(2)
        app.buttons["Discover"].tap(); settle(3)
        shot("c7-discover")
        let browser = app.buttons["Browser"]
        XCTAssertTrue(browser.waitForExistence(timeout: 5), "compass button")
        browser.tap()
        settle(30)                                   // first run compiles the ad-block lists, then loads GetComics
        shot("c8-browser")
    }

    /// Converts the test book and comic every way the converter offers and screenshots the results list.
    func testConvert() {
        app.terminate()
        app.launchArguments += ["-convertSelfTest"]
        app.launch()
        let done = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'DONE'")).firstMatch
        _ = done.waitForExistence(timeout: 180)
        shot("v1-convert")
    }
}
