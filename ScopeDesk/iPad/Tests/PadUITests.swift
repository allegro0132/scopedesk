import XCTest

/// This target is generated for Simulator only and has no DriverKit rights.
final class PadUITests: XCTestCase {
    private let app = XCUIApplication()
    override func setUpWithError() throws {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments=["-AppleLanguages","(zh-Hans)","-AppleLocale","zh_CN",
                             "-ScopeDesk.interfaceLanguage","zh-Hans"]
        app.launch()
    }
    override func tearDownWithError() throws {
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
    }
    private func item(_ name:String) -> XCUIElement {
        app.descendants(matching:.any).matching(identifier:"pad."+name).firstMatch
    }
    private func tap(_ name:String,file:StaticString=#filePath,line:UInt=#line) {
        let button=item(name)
        XCTAssertTrue(button.waitForExistence(timeout:10),"Missing \(name)",file:file,line:line)
        button.tap()
    }
    private func capture(_ name:String) {
        let screenshot=XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        screenshot.name=name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
    private func selected(_ name:String,file:StaticString=#filePath,line:UInt=#line) {
        let changed=expectation(for:NSPredicate(format:"selected == true"),evaluatedWith:item(name))
        wait(for:[changed],timeout:6)
        XCTAssertTrue(item(name).isSelected,file:file,line:line)
    }
    private func zoom(_ operation:() -> Void) {
        let timebase=item("timebase")
        XCTAssertTrue(timebase.waitForExistence(timeout:8))
        let before=timebase.label
        operation()
        let changed=expectation(for:NSPredicate(format:"label != %@",before),evaluatedWith:timebase)
        wait(for:[changed],timeout:6)
    }
    private func close(_ name:String) {
        let key=name+".done"
        tap(key)
        let closed=expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:item(key))
        wait(for:[closed],timeout:6)
    }
    func testOfflineAndGuide() {
        XCTAssertTrue(item("examples").waitForExistence(timeout:15))
        XCTAssertFalse(item("start").exists)
        XCTAssertFalse(item("prepare").exists)
        XCTAssertFalse(item("plot.Time").exists)
        capture("Devices-Portrait")
        tap("guide")
        capture("Connection-Guide")
        close("guide")
        tap("diagnostics")
        close("diagnostics")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(item("examples").waitForExistence(timeout:8))
        XCTAssertGreaterThan(app.windows.firstMatch.frame.width,app.windows.firstMatch.frame.height)
        capture("Devices-Landscape")
        tap("examples")
        tap("example.analog")
        XCTAssertTrue(item("input.A0").waitForExistence(timeout:12))
        tap("input.A1")
        selected("input.A1")
        zoom {tap("zoomIn")}
        zoom {item("waveform").doubleTap()}
        zoom {item("waveform").pinch(withScale:0.6,velocity:-1.5)}
        selected("input.A1")
        capture("Waveform-Landscape")
        tap("plot.Spectrum")
        selected("plot.Spectrum")
        XCTAssertTrue(item("fft").waitForExistence(timeout:10))
        XCTAssertTrue(item("fft").label.contains("FFT"))
        capture("Spectrum-Landscape")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(item("input.A1").waitForExistence(timeout:10))
        tap("plot.Time")
        selected("plot.Time")
        XCTAssertTrue(item("waveform").waitForExistence(timeout:8))
        capture("Waveform-Portrait")
        tap("inspector")
        close("inspector")
        tap("back")
        XCTAssertTrue(item("examples").waitForExistence(timeout:8))
        XCTAssertFalse(item("start").exists)
    }
    func testCardSelectionWithoutHardware() {
        let choice=app.segmentedControls["pad.card"]
        XCTAssertTrue(choice.waitForExistence(timeout:10))
        choice.buttons["B"].tap()
        XCTAssertTrue(item("wiring.B1").waitForExistence(timeout:4))
        XCTAssertFalse(item("wiring.A1").exists)
        choice.buttons["A + B"].tap()
        for channel in ["A0","A1","B0","B1"] {
            XCTAssertTrue(item("wiring."+channel).waitForExistence(timeout:4))
        }
        XCTAssertFalse(item("start").exists)
        XCTAssertFalse(item("prepare").exists)
    }
    func testLocalSnapshot() {
        tap("examples")
        tap("example.analog")
        XCTAssertTrue(item("waveform").waitForExistence(timeout:10))
        tap("export")
        tap("snapshot")
        // The system sheet previews a file already saved in Documents.
        // Never choose an external destination during this test.
        let file=app.descendants(matching:.any).matching(NSPredicate(format:"label BEGINSWITH 'ScopeDesk-'")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout:12))
        let name=String(file.label.prefix(18))
        app.terminate()
        app.launch()
        tap("open")
        let latest=item("recent.0")
        XCTAssertTrue(latest.waitForExistence(timeout:8))
        XCTAssertTrue(latest.label.hasPrefix(name))
        latest.tap()
        XCTAssertTrue(item("waveform").waitForExistence(timeout:10))
        XCTAssertTrue(item("input.B1").exists)
        XCTAssertFalse(item("run").exists)
        tap("back")
    }
    func testExamples() {
        for kind in ["logic","audio","radio"] {
            tap("examples")
            tap("example."+kind)
            XCTAssertTrue(item("results").waitForExistence(timeout:10))
            capture("Example-"+kind)
            tap("results")
            close("results")
            tap("back")
        }
    }
}
