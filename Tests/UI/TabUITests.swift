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
