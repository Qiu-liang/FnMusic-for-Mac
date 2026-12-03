import AppKit
import XCTest
@testable import FnMusic

@MainActor
final class AppLifecycleTests: XCTestCase {
    private final class MockLifecycleWindow: NSWindow {
        var stubIsVisible = false
        var stubIsMiniaturized = false
        var deminiaturizeCallCount = 0
        var makeKeyAndOrderFrontCallCount = 0

        override var isVisible: Bool { stubIsVisible }
        override var isMiniaturized: Bool { stubIsMiniaturized }

        override func deminiaturize(_ sender: Any?) {
            deminiaturizeCallCount += 1
            stubIsMiniaturized = false
            stubIsVisible = true
        }

        override func makeKeyAndOrderFront(_ sender: Any?) {
            makeKeyAndOrderFrontCallCount += 1
            stubIsVisible = true
        }
    }

    private func makeMockWindow(visible: Bool = false, miniaturized: Bool = false) -> MockLifecycleWindow {
        let window = MockLifecycleWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.stubIsVisible = visible
        window.stubIsMiniaturized = miniaturized
        return window
    }

    func testConfigureWindowPersistenceSetsFalseOutsideTestsAndSkipsDuringTests() throws {
        let suiteName = "dev.fnmusic.mac.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        FnMusicApp.configureWindowPersistence(defaults: defaults, isRunningTests: true)
        XCTAssertNil(defaults.object(forKey: FnMusicApp.quitAlwaysKeepsWindowsKey))

        defaults.set(true, forKey: FnMusicApp.quitAlwaysKeepsWindowsKey)
        FnMusicApp.configureWindowPersistence(defaults: defaults, isRunningTests: false)
        XCTAssertEqual(defaults.object(forKey: FnMusicApp.quitAlwaysKeepsWindowsKey) as? Bool, false)
    }

    func testRegisterMainWindowDisablesRestorableFlagAndMarksLaunched() {
        let delegate = ApplicationMenuLocalizer()
        let window = makeMockWindow(visible: true)
        window.isRestorable = true

        XCTAssertFalse(delegate.hasPresentedMainWindowSinceLaunch)
        XCTAssertNil(delegate.mainWindow)

        delegate.registerMainWindow(window)

        XCTAssertTrue(delegate.mainWindow === window)
        XCTAssertTrue(delegate.hasPresentedMainWindowSinceLaunch)
        XCTAssertFalse(window.isRestorable, "Main window must opt out of AppKit state restoration")
    }

    func testResolveMainWindowActionCoversNilClosedVisibleAndMiniaturized() {
        XCTAssertEqual(ApplicationMenuLocalizer.resolveMainWindowAction(trackedWindow: nil), .openNew)

        let closedWindow = makeMockWindow(visible: false, miniaturized: false)
        XCTAssertEqual(ApplicationMenuLocalizer.resolveMainWindowAction(trackedWindow: closedWindow), .openNew)

        let visibleWindow = makeMockWindow(visible: true, miniaturized: false)
        XCTAssertEqual(ApplicationMenuLocalizer.resolveMainWindowAction(trackedWindow: visibleWindow), .focus(visibleWindow))

        let minimizedWindow = makeMockWindow(visible: false, miniaturized: true)
        XCTAssertEqual(ApplicationMenuLocalizer.resolveMainWindowAction(trackedWindow: minimizedWindow), .deminiaturize(minimizedWindow))
    }

    func testApplicationShouldHandleReopenRespectsHasVisibleWindowsAndOpener() {
        let delegate = ApplicationMenuLocalizer()
        var openCalls = 0
        var activateCalls = 0
        delegate.activateApplication = { _ in activateCalls += 1 }

        // Without an opener registered, fall back to AppKit/SwiftUI default handling.
        XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        XCTAssertEqual(activateCalls, 0)

        delegate.openMainWindow = { openCalls += 1 }

        // When another window (such as Settings) is already visible, keep standard macOS behavior.
        XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true))
        XCTAssertEqual(openCalls, 0)
        XCTAssertEqual(activateCalls, 0)

        // When no windows are visible and main window was closed, invoke opener and activate app.
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        XCTAssertEqual(openCalls, 1)
        XCTAssertEqual(activateCalls, 1)

        // When the tracked main window is minimized, deminiaturize instead of creating a new window.
        let minimized = makeMockWindow(visible: false, miniaturized: true)
        delegate.registerMainWindow(minimized)
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        XCTAssertEqual(openCalls, 1)
        XCTAssertEqual(minimized.deminiaturizeCallCount, 1)
        XCTAssertEqual(minimized.makeKeyAndOrderFrontCallCount, 1)
        XCTAssertEqual(activateCalls, 2)
    }

    func testClosingLastWindowKeepsApplicationRunningForBackgroundPlayback() {
        let delegate = ApplicationMenuLocalizer()
        XCTAssertFalse(
            delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp),
            "Closing the single main Window scene must keep the music player running in the background"
        )
    }

    func testLaunchFallbackOpensMainWindowOnlyWhenNeverPresented() {
        let delegate = ApplicationMenuLocalizer()
        var openCalls = 0
        var activateCalls = 0
        delegate.openMainWindow = { openCalls += 1 }
        delegate.activateApplication = { _ in activateCalls += 1 }

        delegate.ensureMainWindowAfterLaunch(using: NSApp)
        XCTAssertEqual(openCalls, 1)
        XCTAssertEqual(activateCalls, 1)

        // Once the main window has appeared at least once, closing it right after launch
        // must not cause the post-launch fallback to unexpectedly reopen it.
        let closedAfterLaunch = makeMockWindow(visible: false, miniaturized: false)
        delegate.registerMainWindow(closedAfterLaunch)
        delegate.ensureMainWindowAfterLaunch(using: NSApp)
        XCTAssertEqual(openCalls, 1)
        XCTAssertEqual(activateCalls, 1)
    }
}
