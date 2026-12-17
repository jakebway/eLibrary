import XCTest
import UIKit

/// Taps every button of the tab pill (or bottom bar) and checks that the page really changes, in portrait and landscape.
/// Saves a screenshot and the accessibility tree at every step, so a failure shows what was on screen.
final class TabUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchArguments += ["-uitestDebug"]
        app.launch()
    }

    func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    func note(_ name: String, _ text: String) {
        print("TABTEST \(name): \(text)")
        let a = XCTAttachment(string: text)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    func settle(_ s: Double = 1.2) { Thread.sleep(forTimeInterval: s) }

    /// The page title ("Library", "Discover", "Settings") that is on screen right now.
    func currentPage() -> String {
        for t in ["Library", "Discover", "Settings"] {
            let e = app.staticTexts.matching(NSPredicate(format: "label == %@", t)).firstMatch
            if e.exists && e.frame.minY < 200 { return t }
        }
        return "?"
    }

    func debug() -> String {
        let d = app.staticTexts["debug.root"]
        return d.exists ? d.label : "no readout"
    }

    func runTabs(_ tag: String) {
        settle(2)
        shot("\(tag)-00-start")
        note("\(tag)-window", "\(app.windows.firstMatch.frame)")
        for t in ["Discover", "Settings", "Library"] {
            let b = app.buttons.matching(NSPredicate(format: "label == %@", t)).firstMatch
            let exists = b.waitForExistence(timeout: 5)
            note("\(tag)-\(t)-button", "exists=\(exists) hittable=\(exists && b.isHittable) frame=\(exists ? "\(b.frame)" : "-")")
            if exists { b.tap() }
            settle()
            let page = currentPage()
            note("\(tag)-\(t)-page", page + " | " + debug())
            shot("\(tag)-\(t)")
            XCTAssertEqual(page, t, "\(tag): tapping \(t) left the page on \(page)")
            if page != t {
                note("\(tag)-\(t)-tree", app.debugDescription)
                // Second try: tap the button's centre by coordinate, to tell a hit-test problem from a state problem.
                if exists {
                    b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                    settle()
                    note("\(tag)-\(t)-page-after-coordinate-tap", currentPage() + " | " + debug())
                    shot("\(tag)-\(t)-coord")
                }
            }
        }
        // Scroll the library and come back up, then make sure the tabs still work.
        app.swipeUp(); settle(0.8); shot("\(tag)-scrolled")
        app.swipeDown(); app.swipeDown(); settle(1); shot("\(tag)-back-top")
        let d = app.buttons.matching(NSPredicate(format: "label == %@", "Discover")).firstMatch
        if d.waitForExistence(timeout: 3) { d.tap() }
        settle()
        note("\(tag)-after-scroll-page", currentPage())
        shot("\(tag)-after-scroll")
        XCTAssertEqual(currentPage(), "Discover", "\(tag): tabs stopped working after scrolling")
        let l = app.buttons.matching(NSPredicate(format: "label == %@", "Library")).firstMatch
        if l.exists { l.tap(); settle() }
    }

    /// Where on the screen do touches reach the app? And does the pill work when it sits further left?
    /// Multi-select: pick two books, put them in a new collection, and see the collection count change.
    func testSelect() {
        settle(2)
        shot("sel-00-start")
        let sel = app.buttons["Select books"]
        note("sel-button", "exists=\(sel.waitForExistence(timeout: 5)) hittable=\(sel.isHittable)")
        sel.tap(); settle()
        shot("sel-01-mode")
        let covers = app.buttons.matching(NSPredicate(format: "label CONTAINS 'UITest Comic'"))
        note("sel-covers", "count=\(covers.count)")
        if covers.count >= 2 {
            covers.element(boundBy: 0).tap(); settle(0.6)
            covers.element(boundBy: 1).tap(); settle(0.6)
        }
        shot("sel-02-picked")
        note("sel-tree-bar", app.debugDescription)
        let add = app.buttons["Add to collection"]
        note("sel-add", "exists=\(add.waitForExistence(timeout: 3)) hittable=\(add.exists && add.isHittable) enabled=\(add.exists && add.isEnabled) frame=\(add.exists ? "\(add.frame)" : "-")")
        add.tap(); settle()
        shot("sel-03-menu")
        let newItem = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New collection'")).firstMatch
        note("sel-new", "exists=\(newItem.waitForExistence(timeout: 3))")
        newItem.tap(); settle()
        shot("sel-04-alert")
        let field = app.alerts.textFields.firstMatch
        note("sel-field", "exists=\(field.waitForExistence(timeout: 3))")
        field.typeText("Favs")
        app.alerts.buttons["Save"].tap(); settle(1.5)
        shot("sel-05-after")
        let chip = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Favs'")).firstMatch
        note("sel-chip", chip.exists ? chip.label : "no chip")
        XCTAssertTrue(chip.exists, "the new collection should appear")
        if chip.exists {
            chip.tap(); settle(1.2); shot("sel-06-collection")
            let inside = app.buttons.matching(NSPredicate(format: "label CONTAINS 'UITest Comic'")).count
            note("sel-inside", "books shown in the collection: \(inside)")
            XCTAssertEqual(inside, 2, "the collection should show the 2 selected books")
        }
        // Back to All, pick two other books and add them to the existing collection.
        app.buttons["All"].tap(); settle()
        app.buttons["Select books"].tap(); settle()
        let again = app.buttons.matching(NSPredicate(format: "label CONTAINS 'UITest Comic'"))
        again.element(boundBy: 2).tap(); settle(0.5)
        again.element(boundBy: 3).tap(); settle(0.5)
        app.buttons["Add to collection"].tap(); settle()
        shot("sel-07-menu-existing")
        let favs = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Favs'"))
        note("sel-menu-favs", "count=\(favs.count) labels=\(favs.allElementsBoundByIndex.map { $0.label })")
        let item = favs.allElementsBoundByIndex.first(where: { $0.isHittable }) ?? favs.element(boundBy: 0)
        item.tap(); settle(1)
        shot("sel-08-added")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Favs'")).firstMatch.tap(); settle(1.2)
        shot("sel-09-collection-4")
        let n = app.buttons.matching(NSPredicate(format: "label CONTAINS 'UITest Comic'")).count
        note("sel-inside-4", "books shown in the collection: \(n)")
        XCTAssertEqual(n, 4, "adding to an existing collection should give 4 books")
    }

    func testProbe() {
        app.terminate(); app = XCUIApplication(); app.launchArguments = ["-uitestDebug", "-v_probe"]; app.launch(); settle(3)
        let w = app.windows.firstMatch
        for (x, y) in [(100, 300), (300, 548), (380, 548), (424, 548), (424, 300), (424, 100), (450, 548), (300, 660), (424, 660)] {
            w.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).tap(); settle(0.8)
            note("probe-\(x)-\(y)", debug())
        }
        app.terminate(); app = XCUIApplication(); app.launchArguments = ["-uitestDebug", "-v_left"]; app.launch(); settle(3)
        let b = app.buttons.matching(NSPredicate(format: "label == %@", "Discover")).firstMatch
        note("left-button", "\(b.waitForExistence(timeout: 5)) \(b.frame)")
        b.tap(); settle()
        note("left-after-tap", currentPage() + " | " + debug())
        shot("left-after-tap")
    }

    /// Do taps reach the app at all on this simulator? Tapping the search field should bring up the keyboard.
    func testAnyTap() {
        settle(3)
        note("screens", "\(XCUIScreen.screens.count) screens; main=\(XCUIScreen.main)")
        let f = app.textFields.firstMatch
        note("field", "exists=\(f.waitForExistence(timeout: 5)) frame=\(f.frame)")
        f.tap(); settle(2)
        note("after-field-tap", debug() + " keyboards=\(app.keyboards.count)")
        shot("after-field-tap")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.12)).tap(); settle(2)
        note("after-coord-tap", debug() + " keyboards=\(app.keyboards.count)")
        let b = app.buttons.matching(NSPredicate(format: "label == %@", "Discover")).firstMatch
        b.press(forDuration: 0.15); settle()
        note("after-press-discover", currentPage() + " | " + debug())
        shot("after-press")
    }

    /// Launch once per suspect turned off and tap Discover: whichever makes the tap land is the culprit.
    func testSuspects() {
        for v in ["none", "glass", "hidemods", "safe", "glass hidemods safe"] {
            app.terminate()
            app = XCUIApplication()
            app.launchArguments = ["-uitestDebug"] + (v == "none" ? [] : v.split(separator: " ").map { "-v_" + $0 })
            app.launch()
            settle(3)
            let b = app.buttons.matching(NSPredicate(format: "label == %@", "Discover")).firstMatch
            if b.waitForExistence(timeout: 5) { b.tap() }
            settle()
            note("suspect-\(v.replacingOccurrences(of: " ", with: ""))", currentPage() + " | " + debug())
            shot("suspect-\(v.replacingOccurrences(of: " ", with: ""))")
        }
    }

    func testTabs() {
        XCUIDevice.shared.orientation = .portrait
        runTabs("portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        settle(2)
        runTabs("landscape")
        XCUIDevice.shared.orientation = .portrait
    }
}
