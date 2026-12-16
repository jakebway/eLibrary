import XCTest

/// Minimal check copied onto older commits: does tapping the Discover tab open Discover?
final class BisectUITests: XCTestCase {
    func testDiscoverTab() {
        let app = XCUIApplication()
        app.launch()
        Thread.sleep(forTimeInterval: 4)
        let b = app.buttons.matching(NSPredicate(format: "label == %@", "Discover")).firstMatch
        let found = b.waitForExistence(timeout: 5)
        if found { b.tap() }
        Thread.sleep(forTimeInterval: 2)
        let d = app.staticTexts.matching(NSPredicate(format: "label == %@", "Discover")).firstMatch
        let onDiscover = d.exists && d.frame.minY < 200
        // Also: does a plain SwiftUI tap anywhere do anything? Tap the "Reading" filter chip.
        print("BISECT button=\(found) onDiscover=\(onDiscover)")
        XCTAssertTrue(onDiscover)
    }
}
