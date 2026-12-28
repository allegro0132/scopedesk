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
    private func checkZoomButtons() {
        let fit=app.buttons["pad.fit"]
        XCTAssertTrue(fit.waitForExistence(timeout:8))
        XCTAssertTrue(fit.isHittable)
        let bounds=fit.frame
        XCTAssertGreaterThanOrEqual(bounds.height,44)
        XCTAssertGreaterThanOrEqual(bounds.width,44)
        for key in ["zoomOut","zoomIn"] {
            let button=app.buttons["pad."+key]
            XCTAssertTrue(button.isHittable,key)
            let frame=button.frame
            XCTAssertEqual(frame.width,bounds.width,accuracy:1,key)
            XCTAssertEqual(frame.height,bounds.height,accuracy:1,key)
            XCTAssertEqual(frame.midY,bounds.midY,accuracy:1,key)
        }
    }
    private func close(_ name:String) {
        let key=name+".done"
        tap(key)
        let closed=expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:item(key))
        wait(for:[closed],timeout:6)
    }
    private func openExample(_ kind:String) {
        #if !PXIE_PAD_MINI
        tap("examples")
        #endif
        tap("example."+kind)
    }
    func testOfflineAndGuide() {
        #if PXIE_PAD_MINI
        XCTAssertTrue(item("example.analog").waitForExistence(timeout:15))
        for hidden in ["start","prepare","card","guide","diagnostics","scan"] {
            XCTAssertFalse(item(hidden).exists)
        }
        capture("Library-Portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(item("open").waitForExistence(timeout:8))
        XCTAssertGreaterThan(app.windows.firstMatch.frame.width,app.windows.firstMatch.frame.height)
        capture("Library-Landscape")
        #else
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
        #endif
        openExample("analog")
        XCTAssertTrue(item("input.A0").waitForExistence(timeout:12))
        tap("input.A1")
        selected("input.A1")
        checkZoomButtons()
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
        checkZoomButtons()
        capture("Inspector-Portrait")
        close("inspector")
        tap("back")
        XCTAssertTrue(item("open").waitForExistence(timeout:8))
        XCTAssertFalse(item("start").exists)
    }
    #if PXIE_PAD_MINI
    private func openSettingsMenu() {
        let menu=app.buttons["pad.settings"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout:10))
        // In iPadOS 17 SwiftUI exposes both the label and the menu button at the same position.
        menu.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5)).tap()
        XCTAssertTrue(item("systemSettings").waitForExistence(timeout:5))
    }
    func testSystemSettings() throws {
        // Use real saved preferences here. The language launch argument would
        // otherwise override changes made by Settings.
        app.terminate()
        app.launchArguments=[]
        app.launch()
        let url=try XCTUnwrap(Bundle(for:Self.self).url(forResource:"Settings",withExtension:"bundle"))
        let labels=try XCTUnwrap(Bundle(url:url))
        func title(_ key:String) -> String {labels.localizedString(forKey:key,value:nil,table:"Root")}
        let settings=XCUIApplication(bundleIdentifier:"com.apple.Preferences")
        func openPage() {
            openSettingsMenu()
            tap("systemSettings")
            XCTAssertTrue(settings.wait(for:.runningForeground,timeout:10))
            XCTAssertTrue(settings.staticTexts[title("InterfaceLanguage")].firstMatch.waitForExistence(timeout:8))
        }
        func change(_ key:String,_ option:String) {
            let row=settings.cells.containing(.staticText,identifier:title(key)).firstMatch
            row.tap()
            let value=settings.staticTexts[option].firstMatch
            XCTAssertTrue(value.waitForExistence(timeout:5))
            value.tap()
            if !row.exists {settings.navigationBars.buttons["ScopeDesk"].firstMatch.tap()}
            XCTAssertTrue(row.waitForExistence(timeout:5))
        }
        func saved(_ key:String) throws -> String {
            let cell=settings.cells.containing(.staticText,identifier:title(key)).firstMatch
            return try XCTUnwrap(cell.staticTexts.allElementsBoundByIndex.map(\.label).first {$0 != title(key)})
        }
        let open=item("open")
        XCTAssertTrue(open.waitForExistence(timeout:8))
        let initial=open.label
        openPage()
        capture("System-Settings")
        let language=try saved("InterfaceLanguage"),unit=try saved("WaveformUnits")
        let millivolts=unit==title("Volts")
        change("InterfaceLanguage",title(initial=="Open file" ? "SimplifiedChinese":"English"))
        change("WaveformUnits",title(millivolts ? "Millivolts":"Volts"))
        capture("System-Changed")
        app.activate()
        let changed=expectation(for:NSPredicate(format:"label != %@",initial),evaluatedWith:open)
        wait(for:[changed],timeout:6)
        openSettingsMenu()
        capture("Library-System-Changes")
        let selected=app.descendants(matching:.any).matching(NSPredicate(format:"label == %@",millivolts ? "≈ mV":"≈ V")).firstMatch.isSelected
        tap("systemSettings")
        XCTAssertTrue(settings.staticTexts[title("InterfaceLanguage")].firstMatch.waitForExistence(timeout:8))
        change("InterfaceLanguage",language)
        change("WaveformUnits",unit)
        XCTAssertEqual(try saved("InterfaceLanguage"),language)
        XCTAssertEqual(try saved("WaveformUnits"),unit)
        app.activate()
        XCTAssertTrue(selected)
        let restored=expectation(for:NSPredicate(format:"label == %@",initial),evaluatedWith:open)
        wait(for:[restored],timeout:6)
    }

    func testFitEnglish() {
        app.terminate()
        app.launchArguments=["-AppleLanguages","(en)","-AppleLocale","en_US",
                             "-ScopeDesk.interfaceLanguage","en"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        openExample("analog")
        checkZoomButtons()
        XCTAssertEqual(item("fit").label,"Fit")
        tap("fit")
        let full=item("timebase").label
        zoom {tap("zoomIn")}
        zoom {tap("zoomIn")}
        zoom {tap("zoomOut")}
        zoom {tap("fit")}
        XCTAssertEqual(item("timebase").label,full)
        capture("Fit-English")
    }
    func testCompactLibrary() {
        XCTAssertTrue(item("example.radio").waitForExistence(timeout:12))
        capture("Library-Launch")
        for key in ["open","example.analog","example.audio","example.logic","example.radio"] {
            let control=app.buttons["pad."+key].firstMatch
            XCTAssertTrue(control.waitForExistence(timeout:5),key)
            XCTAssertTrue(control.isHittable,key)
            XCTAssertGreaterThanOrEqual(control.frame.height,44,key)
        }
        let menu=app.buttons["pad.settings"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout:5))
        XCTAssertGreaterThanOrEqual(menu.frame.height,44)
        XCTAssertGreaterThanOrEqual(menu.frame.width,44)
        openSettingsMenu()
        for label in ["mV","English"] {
            let option=app.descendants(matching:.any).matching(NSPredicate(format:"label CONTAINS %@",label)).firstMatch
            XCTAssertTrue(option.waitForExistence(timeout:5),label)
        }
        capture("Library-Settings")
        // Dismiss over the title. The lower part of the library can contain recordings.
        app.coordinate(withNormalizedOffset:CGVector(dx:0.16,dy:0.05)).tap()
        openExample("analog")
        tap("run")
        tap("run")
        tap("input.B1")
        selected("input.B1")
        tap("back")
        XCTAssertTrue(item("example.analog").waitForExistence(timeout:8))
    }
    #else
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
    #endif
    func testLocalSnapshot() {
        openExample("analog")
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
        #if !PXIE_PAD_MINI
        tap("open")
        #endif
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
            openExample(kind)
            XCTAssertTrue(item("results").waitForExistence(timeout:10))
            capture("Example-"+kind)
            tap("results")
            close("results")
            tap("back")
        }
    }
}
