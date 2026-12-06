import AppKit
import XCTest

@MainActor
final class MenuBarUITests: XCTestCase {
    func testPinnedAccountsPersistAndAllAccountsStayInOverview() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bundle = repository.appendingPathComponent("dist/PromptFuel.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path), "Run Scripts/package.sh first.")
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.dileep-kishore.PromptFuel").isEmpty else {
            XCTFail("The app is already open. Close your interactive PromptFuel before this isolated test.")
            return
        }
        let id = UUID().uuidString
        let suite = "io.github.dileep-kishore.PromptFuel.ui-testing." + id
        let app = XCUIApplication(url: bundle)
        app.launchArguments = ["--ui-testing", id]
        app.launch()
        defer {
            app.terminate()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }

        let status = app.descendants(matching: .any).matching(identifier: "PromptFuel.status").firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertTrue(status.label.contains("Claude Work, 62% left"))
        XCTAssertTrue(status.label.contains("Codex Personal, 28% left"))
        status.click()
        let workRow = app.descendants(matching: .any).matching(identifier: "PromptFuel.account.codexWork").firstMatch
        XCTAssertTrue(workRow.waitForExistence(timeout: 3))
        XCTAssertTrue(workRow.label.contains("55%"))
        let settings = app.buttons["PromptFuel.settings"]
        settings.click()
        let personal = app.checkBoxes["PromptFuel.pin.codexPersonal"]
        let work = app.checkBoxes["PromptFuel.pin.codexWork"]
        XCTAssertTrue(personal.waitForExistence(timeout: 3))
        personal.click()
        work.click()
        XCTAssertTrue(status.label.contains("Codex Work, 55%"))
        XCTAssertFalse(status.label.contains("Codex Personal"))
        app.terminate()
        app.launch()
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertTrue(status.label.contains("Codex Work, 55%"))
        XCTAssertFalse(status.label.contains("Codex Personal"))
        status.click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "PromptFuel.account.codexPersonal").firstMatch.waitForExistence(timeout: 3))
    }
}
