//
//  Lab_AnalyzerUITests.swift
//  Lab AnalyzerUITests
//
//  Created by Ivan on 04.06.2026.
//

import XCTest

extension XCUIApplication {
    /// Point the app at a throwaway data folder so UI tests never read the
    /// real medical data. Call before `launch()`.
    func useTempDataDir() {
        launchEnvironment["LAB_ANALYZER_DATA_DIR"] = FileManager.default.temporaryDirectory
            .appendingPathComponent("lab-analyzer-ui-\(UUID().uuidString)").path
    }
}

final class Lab_AnalyzerUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = XCUIApplication()
        app.useTempDataDir()
        app.launch()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
        // XCUIAutomation Documentation
        // https://developer.apple.com/documentation/xcuiautomation
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            let app = XCUIApplication()
            app.useTempDataDir()
            app.launch()
        }
    }
}
