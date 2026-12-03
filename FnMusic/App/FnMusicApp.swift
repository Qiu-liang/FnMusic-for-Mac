import SwiftUI
import AppKit

enum MainWindowPresentationAction: Equatable {
    case focus(NSWindow)
    case deminiaturize(NSWindow)
    case openNew
}

/// Manages macOS application lifecycle hooks for FnMusic:
/// - removes the untranslated system "Toggle Sidebar" menu/toolbar control;
/// - tracks the single main window and keeps it out of AppKit state restoration;
/// - reopens or focuses the main window on Dock reopen and as a post-launch fallback.
@MainActor
final class ApplicationMenuLocalizer: NSObject, NSApplicationDelegate {
    static weak var shared: ApplicationMenuLocalizer?
    private static let systemSidebarSelector = NSSelectorFromString("toggleSidebar:")

    private(set) weak var mainWindow: NSWindow?
    private(set) var hasPresentedMainWindowSinceLaunch = false
    var openMainWindow: (@MainActor () -> Void)?
    var activateApplication: @MainActor (NSApplication) -> Void = { $0.activate() }
    private var sidebarSweepTask: Task<Void, Never>?

    override init() {
        super.init()
        if Self.shared == nil {
            Self.shared = self
        }
    }

    func registerMainWindow(_ window: NSWindow) {
        mainWindow = window
        hasPresentedMainWindowSinceLaunch = true
        window.isRestorable = false
    }

    static func resolveMainWindowAction(trackedWindow: NSWindow?) -> MainWindowPresentationAction {
        guard let window = trackedWindow else { return .openNew }
        if window.isMiniaturized {
            return .deminiaturize(window)
        }
        if window.isVisible {
            return .focus(window)
        }
        return .openNew
    }

    @discardableResult
    func presentMainWindow(using app: NSApplication = .shared) -> Bool {
        switch Self.resolveMainWindowAction(trackedWindow: mainWindow) {
        case .deminiaturize(let window):
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
            activateApplication(app)
            return true
        case .focus(let window):
            window.makeKeyAndOrderFront(nil)
            activateApplication(app)
            return true
        case .openNew:
            guard let openMainWindow else { return false }
            openMainWindow()
            activateApplication(app)
            scheduleSidebarControlSweep()
            return true
        }
    }

    func ensureMainWindowAfterLaunch(using app: NSApplication = .shared) {
        guard !hasPresentedMainWindowSinceLaunch else { return }
        _ = presentMainWindow(using: app)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        scheduleSidebarControlSweep()
        guard !FnMusicApp.isRunningTests else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.ensureMainWindowAfterLaunch()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        return !presentMainWindow(using: sender)
    }

    private func scheduleSidebarControlSweep() {
        sidebarSweepTask?.cancel()
        sidebarSweepTask = Task {
            // SwiftUI can install the toolbar item after the window appears,
            // so sweep after the window and toolbar have settled.
            for delay in [250, 600, 1400] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled else { return }
                Self.removeSystemSidebarControls()
            }
        }
    }

    private static func removeSystemSidebarControls() {
        if let mainMenu = NSApp.mainMenu {
            for topLevel in mainMenu.items {
                guard let submenu = topLevel.submenu else { continue }
                for item in submenu.items where item.action == systemSidebarSelector {
                    submenu.removeItem(item)
                }
            }
        }

        for window in NSApp.windows {
            guard let toolbar = window.toolbar else { continue }
            for (index, item) in toolbar.items.enumerated().reversed()
            where item.action == systemSidebarSelector {
                toolbar.removeItem(at: index)
            }
        }
    }
}

private struct MainWindowTracker: NSViewRepresentable {
    let onAttach: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.onAttach = onAttach
        return view
    }

    func updateNSView(_ nsView: TrackerView, context: Context) {
        nsView.onAttach = onAttach
        nsView.reportWindowIfAttached()
    }

    final class TrackerView: NSView {
        var onAttach: (@MainActor (NSWindow) -> Void)?
        private weak var reportedWindow: NSWindow?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportWindowIfAttached()
        }

        func reportWindowIfAttached() {
            guard let window else {
                reportedWindow = nil
                return
            }
            guard reportedWindow !== window else { return }
            reportedWindow = window
            onAttach?(window)
        }
    }
}

private extension Scene {
    func mainWindowLaunchBehavior() -> some Scene {
        if #available(macOS 15.0, *) {
            return self
                .restorationBehavior(.disabled)
                .defaultLaunchBehavior(.presented)
        } else {
            return self
        }
    }
}

@main
struct FnMusicApp: App {
    static let mainWindowID = "main"
    static let quitAlwaysKeepsWindowsKey = "NSQuitAlwaysKeepsWindows"

    @NSApplicationDelegateAdaptor(ApplicationMenuLocalizer.self) private var menuLocalizer
    @Environment(\.openWindow) private var openWindow
    @State private var app = AppState()
    @State private var menuBarPlayer = MenuBarPlayerController()
    @AppStorage("appearance") private var appearance = "system"

    init() {
        Self.configureWindowPersistence()
    }

    var body: some Scene {
        let _ = bindMainWindowOpener()
        Window("FnMusic", id: Self.mainWindowID) {
            Group {
                if app.isRestoring {
                    ProgressView("正在恢复会话…")
                } else if let library = app.library {
                    RootView().environment(library)
                } else {
                    ConnectionView()
                }
            }
            .environment(app)
            .frame(minWidth: 820, minHeight: 600)
            .tint(.pink)
            .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
            .modifier(WindowTitlebarChromeModifier())
            .background(
                MainWindowTracker { window in
                    menuLocalizer.registerMainWindow(window)
                }
                .allowsHitTesting(false)
            )
            .focusEffectDisabled()
            .onAppear { Self.syncAppAppearance(appearance) }
            .onChange(of: appearance) { _, value in Self.syncAppAppearance(value) }
            .task { menuBarPlayer.start(app: app) }
            .task {
                // Hosted tests inject their own clients/windows. Never let test
                // launch access the user's real Keychain or restore a NAS session.
                if Self.isRunningTests {
                    app.isRestoring = false
                    return
                }
                await app.restore()
            }
        }
        .defaultSize(width: 1280, height: 880)
        .windowStyle(.hiddenTitleBar)
        .mainWindowLaunchBehavior()
        .commands {
            CommandMenu("播放") {
                Button("播放 / 暂停") { app.library?.player.toggle() }
                    .keyboardShortcut(" ", modifiers: [])
                    .disabled(app.library?.player.currentTrack == nil)
                Button("下一首") { app.library?.player.next() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("上一首") { app.library?.player.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Button(app.library?.nowPlayingExpanded == true ? "关闭歌词页" : "打开歌词页") {
                    app.library?.nowPlayingExpanded.toggle()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(app.library?.player.currentTrack == nil)
            }
            CommandGroup(after: .textEditing) {
                Button("搜索音乐") {
                    if let library = app.library { library.toolbarSearchFocus = UUID() }
                    else { app.selection = .search }
                }
                    .keyboardShortcut("f", modifiers: .command)
            }
            // Suppress the system View-menu sidebar toggle as well.
            CommandGroup(replacing: .sidebar) {}
        }

        Settings {
            SettingsView().environment(app).tint(.pink)
                .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
                .focusEffectDisabled()
        }
    }

    private func bindMainWindowOpener() {
        let openWindow = self.openWindow
        menuLocalizer.openMainWindow = {
            openWindow(id: Self.mainWindowID)
        }
    }

    static var isRunningTests: Bool {
        #if DEBUG
        NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #else
        false
        #endif
    }

    static func configureWindowPersistence(
        defaults: UserDefaults = .standard,
        isRunningTests: Bool = isRunningTests
    ) {
        guard !isRunningTests else { return }
        defaults.set(false, forKey: quitAlwaysKeepsWindowsKey)
    }

    static func nsAppearance(for setting: String) -> NSAppearance? {
        switch setting {
        case "light": NSAppearance(named: .aqua)
        case "dark": NSAppearance(named: .darkAqua)
        default: nil
        }
    }

    private static func syncAppAppearance(_ setting: String) {
        guard !Self.isRunningTests else { return }
        NSApp.appearance = nsAppearance(for: setting)
    }

}
