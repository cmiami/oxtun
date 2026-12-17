import XCTest

final class AccessibilityTests: XCTestCase {
    @MainActor
    private func report(_ issue: XCUIAccessibilityAuditIssue) {
        let e = issue.element
        print("AUDIT|\(issue.compactDescription)|\(issue.detailedDescription)|type=\(e.map { String(describing: $0.elementType) } ?? "nil")|id=\(e?.identifier ?? "")|label=\(e?.label ?? "")|title=\(e?.title ?? "")|value=\(String(describing: e?.value ?? ""))|frame=\(e?.frame ?? .zero)")
    }

    @MainActor
    func testAccessibility() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "-AppleLanguages", "(en)"]
        app.launch()
        XCTAssertTrue(app.buttons["Pause graph"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Measuring…"].waitForNonExistence(timeout: 5))
        try app.performAccessibilityAudit { issue in self.report(issue); return false }

        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 5))
        try app.performAccessibilityAudit { issue in self.report(issue); return false }
        app.buttons["Cancel"].click()

        // The audit samples screen pixels for every window, including those behind Settings.
        app.typeKey("w", modifierFlags: .command)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["Open at login"].waitForExistence(timeout: 5))
        try app.performAccessibilityAudit { issue in self.report(issue); return false }
    }
}
