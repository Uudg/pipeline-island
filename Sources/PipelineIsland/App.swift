import AppKit
import SwiftUI

/// Application entry point.
@main
enum PipelineIslandApp {
    @MainActor
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)

        let arguments = CommandLine.arguments
        let command = arguments.count > 1 ? arguments[1] : "run"

        switch command {
        case "store", "delete", "verify", "migrate":
            CommandLineHarness.run(command: command, arguments: arguments)
        case "run":
            launchUI()
        case "--snapshot-settings", "--snapshot-busy":
            launchUI(snapshotPath: arguments.count > 2 ? arguments[2] : "preview.png")
        case "--snapshot":
            let out = arguments.count > 2 ? arguments[2] : "island.png"
            launchUI(snapshotPath: out)
        case "--snapshot-fail":
            let outFail = arguments.count > 2 ? arguments[2] : "island-fail.png"
            launchUI(snapshotPath: outFail, snapshotMulti: true, snapshotFailure: true)
        case "--snapshot-notch":
            // Render the NOTCHED layout (simulated cutout) for review.
            NotchGeometry.simulateNotch = true
            let outNotch = arguments.count > 2 ? arguments[2] : "island-notch.png"
            launchUI(snapshotPath: outNotch, snapshotMulti: true, snapshotNotch: true)
        case "--snapshot-multi":
            let outMulti = arguments.count > 2 ? arguments[2] : "island-multi.png"
            launchUI(snapshotPath: outMulti, snapshotMulti: true)
        case "--diagnose":
            Diagnostics.run()
            exit(0)
        case "--login-status":
            // Report SMAppService state, for verifying launch-at-login works
            // from inside a real bundle.
            LaunchAtLogin.printStatus()
            exit(0)
        case "--record-notch":
            NotchGeometry.simulateNotch = true
            let notchDir = arguments.count > 2 ? arguments[2] : "demo-frames-notch"
            launchUI(demo: true, recordTo: notchDir, recordNotch: true)
        case "--record":
            // Record the island to a PNG sequence for the README demo.
            NotchGeometry.simulateNotch = true
            let dir = arguments.count > 2 ? arguments[2] : "demo-frames"
            launchUI(demo: true, recordTo: dir)
        case "--demo-notch":
            NotchGeometry.simulateNotch = true
            launchUI(demo: true)
        case "--demo":
            launchUI(demo: true)
        case "--verify-ui":
            launchUI(verifyOnly: true)
        default:
            print("usage: PipelineIsland [run | --demo | --demo-notch | --record <dir> | --record-notch <dir> | --verify-ui | --snapshot <path> | store | migrate <https-origin> | delete | verify]")
            exit(1)
        }
    }

    @MainActor
    private static func launchUI(verifyOnly: Bool = false, snapshotPath: String? = nil, demo: Bool = false, recordTo: String? = nil, recordNotch: Bool = false, snapshotMulti: Bool = false, snapshotFailure: Bool = false, snapshotNotch: Bool = false) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // Never pin the app — Theme Auto/Light/Dark is content-scoped only.
        app.appearance = nil
        // Accessory apps have no menu bar, but ⌘X/C/V/A in text fields are
        // routed through the main menu's key equivalents — so install one.
        app.mainMenu = editOnlyMainMenu()

        let delegate = AppDelegate(verifyOnly: verifyOnly, snapshotPath: snapshotPath, demo: demo, recordTo: recordTo, recordNotch: recordNotch, snapshotMulti: snapshotMulti, snapshotFailure: snapshotFailure, snapshotNotch: snapshotNotch)
        app.delegate = delegate
        app.run()
    }

    @MainActor
    private static func editOnlyMainMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let editItem = NSMenuItem()
        editItem.submenu = edit
        let menu = NSMenu()
        menu.addItem(NSMenuItem()) // app menu slot
        menu.addItem(editItem)
        return menu
    }
}

/// Owns the monitor, the model and the panel for the lifetime of the process.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = IslandModel()
    private let account = AccountSession()
    private var monitor: PipelineMonitor?
    private var panelController: NotchPanelController?
    private var streamTask: Task<Void, Never>?
    private var scopeTask: Task<Void, Never>?
    private var sleeping = false

    private let verifyOnly: Bool
    private let snapshotPath: String?
    private let demo: Bool
    private let recordTo: String?
    private let recordNotch: Bool
    private let snapshotMulti: Bool
    private let snapshotFailure: Bool
    private let snapshotNotch: Bool
    private var demoTask: Task<Void, Never>?
    private var recorder: DemoRecorder?
    private var statusItem: StatusItemController?
    private var settingsWindow: SettingsWindowController?

    init(verifyOnly: Bool, snapshotPath: String?, demo: Bool = false, recordTo: String? = nil, recordNotch: Bool = false, snapshotMulti: Bool = false, snapshotFailure: Bool = false, snapshotNotch: Bool = false) {
        self.verifyOnly = verifyOnly
        self.snapshotPath = snapshotPath
        self.demo = demo
        self.recordTo = recordTo
        self.recordNotch = recordNotch
        self.snapshotMulti = snapshotMulti
        self.snapshotFailure = snapshotFailure
        self.snapshotNotch = snapshotNotch
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = NotchPanelController(
            model: model,
            onOpen: { [weak self] pipeline in self?.open(pipeline) },
            onQuit: { NSApplication.shared.terminate(nil) }
        )
        panelController = controller
        controller.screenPreference = Preferences.shared.screenPreference

        if verifyOnly {
            runVerification(controller)
            return
        }

        if let snapshotPath {
            runSnapshot(to: snapshotPath)
            return
        }

        if !demo {
            settingsWindow = SettingsWindowController(model: model, account: account)
            account.onChange = { [weak self] client in self?.replaceMonitor(client) }
        }
        Haptics.isEnabled = !demo && Preferences.shared.haptics
        statusItem = StatusItemController(
            model: model,
            demo: demo,
            onOpenSettings: { [weak self] in self?.settingsWindow?.show() },
            onRefresh: { [weak self] in self?.refreshNow() },
            onQuit: { NSApplication.shared.terminate(nil) }
        )
        if recordTo == nil { model.onChange = { [weak self] in self?.syncPanel() } }
        observePreferences()

        if demo {
            // Scripted local data only — no monitor, no network, no keychain.
            print("demo mode: scripted pipelines, no GitLab calls")
            if let recordTo {
                demoTask = recordNotch
                    ? DemoData.runForNotchRecording(model: model)
                    : DemoData.runForRecording(model: model)
                recorder = DemoRecorder(
                    model: model,
                    outputDirectory: URL(fileURLWithPath: recordTo),
                    hasNotch: recordNotch
                )
                recorder?.start()
                return
            }
            demoTask = DemoData.run(model: model)
            return
        }

        observeAppLifecycle()
        observeScope()
        Task {
            await account.restore()
            if account.client == nil {
                statusItem?.sync()
                if !UserDefaults.standard.bool(forKey: "account.didShowSetup") {
                    UserDefaults.standard.set(true, forKey: "account.didShowSetup")
                    settingsWindow?.show()
                }
            }
        }
    }

    private func refreshNow() {
        guard let monitor else { settingsWindow?.show(); return }
        Task { await monitor.refreshNow() }
    }

    /// Re-arm only when an observed setting changes. No idle polling.
    private func observePreferences() {
        let prefs = Preferences.shared
        withObservationTracking {
            let screen = prefs.screenPreference
            if panelController?.screenPreference != screen { panelController?.screenPreference = screen }
            _ = prefs.appearance
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.panelController?.applyAppearancePreference()
                self?.observePreferences()
            }
        }
    }

    private func observeScope() {
        let prefs = Preferences.shared
        withObservationTracking {
            _ = (prefs.scope, prefs.selectedGroups, prefs.authorScope, prefs.selectedProjects)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observeScope()
                guard let monitor = self.monitor else { return }
                self.scopeTask?.cancel()
                Haptics.resetBaseline()
                self.scopeTask = Task { [weak self] in
                    guard !Task.isCancelled else { return }
                    await self?.applyScope(to: monitor)
                }
            }
        }
    }

    private func applyScope(to monitor: PipelineMonitor) async {
        let prefs = Preferences.shared
        await monitor.setScope(prefs.scope, groups: prefs.selectedGroups, author: prefs.authorScope,
                               username: prefs.username, projects: prefs.selectedProjects)
    }

    func applicationWillTerminate(_ notification: Notification) {
        streamTask?.cancel()
        scopeTask?.cancel()
        demoTask?.cancel()
        statusItem?.invalidate()
        panelController?.invalidate()
    }

    /// A late response from an old session must never enter a new account's UI.
    private func replaceMonitor(_ client: GitLabClient?) {
        streamTask?.cancel()
        scopeTask?.cancel()
        if let old = monitor { Task { await old.stop() } }
        monitor = nil
        Haptics.resetBaseline()
        model.isExpanded = false
        model.hasAccount = client != nil
        model.apply(MonitorState())
        guard let client else { return }
        let current = PipelineMonitor(client: client)
        monitor = current
        streamTask = Task { [weak self] in
            await self?.applyScope(to: current)
            await current.setSuspended(self?.sleeping ?? false)
            let stream = await current.stateStream()
            guard !Task.isCancelled else { return }
            await current.start()
            for await state in stream {
                guard !Task.isCancelled, let self, self.monitor === current else { break }
                if state.error == nil, state.lastUpdate != nil {
                    if let username = state.username, Preferences.shared.username != username {
                        Preferences.shared.username = username
                    }
                    if !self.sleeping { Haptics.pipelinesChanged(state.pipelines) }
                }
                self.model.apply(state)
            }
            await current.stop()
        }
    }

    private func syncPanel() {
        panelController?.refreshInteractiveRegion()
        panelController?.setVisible(model.isVisible)
        statusItem?.sync()
    }

    private func observeAppLifecycle() {
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true),
                               (NSWorkspace.screensDidWakeNotification, false)] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.sleeping = asleep
                    Haptics.resetBaseline()
                    guard let monitor = self.monitor else { return }
                    await monitor.setSuspended(asleep)
                    if !asleep { await monitor.refreshNow(explicit: false) }
                }
            }
        }
    }

    // MARK: - Actions

    private func open(_ pipeline: Pipeline) {
        guard !demo, model.relevantPipelines.contains(where: { $0.id == pipeline.id }),
              let url = pipeline.webURL(host: Preferences.shared.webHost) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Render both island states offscreen to a PNG for review.
    private func runSnapshot(to path: String) {
        let mode = CommandLine.arguments.dropFirst().first
        if mode == "--snapshot-settings" {
            let prefs = Preferences(defaults: UserDefaults(suiteName: UUID().uuidString)!)
            let settings = SettingsView(model: model, account: AccountSession(preferences: prefs),
                                        preferences: prefs, onClose: {})
            let view = NSHostingView(rootView: settings
                .background(Color(nsColor: .windowBackgroundColor)))
            view.frame = CGRect(x: 0, y: 0, width: 500, height: 640)
            view.appearance = NSAppearance(named: .aqua)
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else { exit(1) }
            do { try data.write(to: URL(fileURLWithPath: path)) } catch { print(error); exit(1) }
            exit(0)
        }
        if mode == "--snapshot-busy" {
            let projects = (1...9).flatMap { index in
                DemoData.state(frame: DemoData.script[1], project: "acme/service-" + String(index),
                               iid: String(index), ref: "main", startedAt: Date()).projects
            }
            model.apply(MonitorState(projects: projects, lastUpdate: Date()))
            writeSnapshot(to: path)
            return
        }
        if snapshotMulti {
            Task { @MainActor in
                model.apply(DemoData.concurrentState(tick: 1, withFailure: snapshotFailure))
                self.writeSnapshot(to: path)
            }
            return
        }

        account.onChange = { [weak self] client in self?.replaceMonitor(client) }
        Task { @MainActor in
            await account.restore()
            for _ in 0..<25 {
                if account.client == nil || model.state.error != nil { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if !model.state.pipelines.isEmpty { break }
            }
            if model.state.pipelines.isEmpty {
                model.apply(Self.sampleState())
            }
            self.writeSnapshot(to: path)
        }
    }

    /// Rasterise the collapsed + expanded pair and write it out.
    @MainActor
    private func writeSnapshot(to path: String) {
        let scheme = Preferences.shared.appearance.preferredColorScheme
        let restWidth: CGFloat = snapshotNotch ? 190 : 520
        let collapsed = Self.render(
            model: model, expanded: false, width: restWidth,
            hasNotch: snapshotNotch, colorScheme: scheme
        )
        model.isExpanded = true
        let expanded = Self.render(
            model: model, expanded: true, width: 620,
            hasNotch: snapshotNotch, colorScheme: scheme
        )

        let stacked = Self.stack([collapsed, expanded].compactMap { $0 })
        guard let image = stacked,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            print("snapshot: render failed")
            exit(1)
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            let schemeLabel: String = {
                switch scheme {
                case .some(.dark): return "dark"
                case .some(.light): return "light"
                case .none: return "auto"
                @unknown default: return "auto"
                }
            }()
            print("snapshot written: \(path) (\(Int(image.size.width))x\(Int(image.size.height))) theme=\(schemeLabel)")
            print("pipelines=\(model.state.pipelines.count) live=\(model.relevantPipelines.count) mood=\(model.mood)")
            exit(0)
        } catch {
            print("snapshot: write failed \(error)")
            exit(1)
        }
    }

    /// Rasterise the island view at a fixed width.
    private static func render(
        model: IslandModel,
        expanded: Bool,
        width: CGFloat,
        hasNotch: Bool = false,
        colorScheme: ColorScheme? = Preferences.shared.appearance.preferredColorScheme
    ) -> NSImage? {
        model.isOnScreen = true

        // preferredColorScheme must wrap IslandView from outside so its body
        // sees the overridden @Environment(\.colorScheme) on first paint.
        let view = IslandView(
            model: model,
            hasNotch: hasNotch,
            notchHeight: hasNotch ? 32 : 0,
            notchWidth: hasNotch ? 190 : 0,
            onOpen: { _ in },
            onQuit: {}
        )
        .preferredColorScheme(colorScheme)

        let host = NSHostingView(rootView: AnyView(view))
        // Offscreen renders have no window appearance — pin the hosting view
        // so Light/Dark snapshots actually diverge.
        switch colorScheme {
        case .some(.light):
            host.appearance = NSAppearance(named: .aqua)
        case .some(.dark):
            host.appearance = NSAppearance(named: .darkAqua)
        case .none:
            host.appearance = NSApp.effectiveAppearance
        @unknown default:
            host.appearance = NSApp.effectiveAppearance
        }
        let height = host.fittingSize.height > 0 ? host.fittingSize.height : (expanded ? 300 : 32)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(rep)
        return image
    }

    /// Stack renders vertically on a neutral ground so both states are visible.
    private static func stack(_ images: [NSImage]) -> NSImage? {
        guard !images.isEmpty else { return nil }
        let pad: CGFloat = 16
        let width = images.map(\.size.width).max() ?? 0
        let height = images.reduce(0) { $0 + $1.size.height } + pad * CGFloat(images.count + 1)
        let canvas = NSImage(size: CGSize(width: width + pad * 2, height: height))
        canvas.lockFocus()
        NSColor(calibratedWhite: 0.16, alpha: 1).setFill()
        CGRect(origin: .zero, size: canvas.size).fill()
        var y = height - pad
        for image in images {
            y -= image.size.height
            image.draw(at: CGPoint(x: pad, y: y), from: .zero, operation: .sourceOver, fraction: 1)
            y -= pad
        }
        canvas.unlockFocus()
        return canvas
    }

    // MARK: - Verification

    /// Prove a real window exists with non-zero bounds, then exit.
    private func runVerification(_ controller: NotchPanelController) {
        model.apply(Self.sampleState())
        controller.reposition()
        controller.setVisible(true)

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)

            let frame = controller.frame
            let placement = controller.placement

            print("── panel verification ──")
            print("screen:        \(placement?.screenName ?? "?")  \(Int(placement?.screenFrame.width ?? 0))x\(Int(placement?.screenFrame.height ?? 0))")
            print("hasNotch:      \(placement?.hasNotch ?? false)  notchWidth: \(Int(placement?.notchWidth ?? 0))")
            print("panel frame:   x=\(Int(frame.origin.x)) y=\(Int(frame.origin.y)) w=\(Int(frame.width)) h=\(Int(frame.height))")
            print("panel visible: \(controller.isVisible)")

            let onScreen = frame.width > 0 && frame.height > 0 && controller.isVisible
            print(onScreen ? "RESULT: PASS — window on screen with non-zero bounds"
                           : "RESULT: FAIL — no window with non-zero bounds")
            exit(onScreen ? 0 : 1)
        }
    }

    /// Synthetic state, so the panel renders without a live pipeline.
    private static func sampleState() -> MonitorState {
        let pipeline = Pipeline(
            iid: "433",
            path: "/acme/web-app/-/pipelines/2783269154",
            status: .running,
            ref: "staging",
            source: "push",
            duration: nil,
            startedAt: Date().addingTimeInterval(-84),
            finishedAt: nil,
            detailedStatus: .init(text: "running"),
            stages: Connection(nodes: [
                Stage(name: "test", status: .success),
                Stage(name: "deploy", status: .running),
            ]),
            jobs: Connection(nodes: [
                Job(name: "test:api", status: .success, stage: .init(name: "test")),
                Job(name: "deploy:staging", status: .running, stage: .init(name: "deploy")),
            ]),
            projectPath: "acme/web-app"
        )
        return MonitorState(
            projects: [Project(fullPath: "acme/web-app", pipelines: Connection(nodes: [pipeline]))],
            lastUpdate: Date(),
            error: nil,
            isPolling: true
        )
    }
}

// MARK: - CLI harness

/// Read credentials from stdin so a token never has to appear in process arguments.
@MainActor
enum CommandLineHarness {
    static func run(command: String, arguments: [String]) {
        guard let host = GitLabHost(Preferences.shared.host) else {
            print("Invalid API Host. Correct it in Settings.")
            exit(1)
        }
        Task {
            do {
                switch command {
                case "delete":
                    try Keychain.delete(for: host)
                    print("Removed the token for \(host.origin).")
                case "verify":
                    guard let token = try Keychain.load(for: host) else { throw GitLabError.noToken }
                    let client = GitLabClient(endpoint: host.endpoint, tokenProvider: { token })
                    let user = try await client.verifyToken()
                    let projects = try await client.fetchPipelines()
                    print("Connected to \(host.origin) as \(user). \(projects.count) projects with pipelines.")
                default:
                    let source: AccountSession.Source
                    if command == "migrate" {
                        guard arguments.count == 3, GitLabHost(arguments[2]) == host else {
                            print("Confirm the old token belongs to this server with PipelineIsland migrate \(host.origin)")
                            exit(1)
                        }
                        source = .legacy
                    } else {
                        guard arguments.count == 2, isatty(STDIN_FILENO) == 0, let token = readLine() else {
                            print("Pipe a token to PipelineIsland store for \(host.origin), or use Settings.")
                            exit(1)
                        }
                        source = .pasted(token)
                    }
                    let account = AccountSession()
                    let connected = await account.connect(host: host,
                        webHost: GitLabHost(Preferences.shared.webHostOverride), source: source)
                    if let message = account.message { print(message) }
                    guard connected else { exit(1) }
                    print("Stored the verified token for \(host.origin).")
                }
                exit(0)
            } catch {
                print(error.localizedDescription)
                exit(1)
            }
        }
        RunLoop.main.run()
    }
}
