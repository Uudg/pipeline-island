import AppKit
import SwiftUI

/// Settings window.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: IslandModel
    private let account: AccountSession

    init(model: IslandModel, account: AccountSession) {
        self.model = model
        self.account = account
    }

    func show() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let view = SettingsView(
            model: model,
            account: account,
            onClose: { [weak self] in self?.close() }
        )

        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Pipeline Island Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 500, height: 640))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }

    func close() {
        window?.close()
    }
}

/// The settings pane itself.
struct SettingsView: View {
    @Bindable var model: IslandModel
    let account: AccountSession
    let onClose: () -> Void

    @State private var preferences: Preferences
    @State private var apiDraft: String
    @State private var webDraft: String

    init(model: IslandModel, account: AccountSession, preferences: Preferences = .shared,
         onClose: @escaping () -> Void) {
        self.model = model
        self.account = account
        self.onClose = onClose
        _preferences = State(initialValue: preferences)
        _apiDraft = State(initialValue: preferences.host)
        _webDraft = State(initialValue: preferences.webHostOverride)
    }

    @State private var tokenField = ""
    @State private var confirmImport = false
    @State private var confirmRemoval = false
    @State private var confirmLegacyRemoval = false
    @State private var launchAtLogin = LaunchAtLogin.isEnabled
    @State private var launchError: String?

    private var host: GitLabHost? { GitLabHost(apiDraft) }
    private var web: GitLabHost? { GitLabHost(webDraft) }
    private var valid: Bool {
        host != nil && (webDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || web != nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    accountSection
                    Divider()
                    pipelineScope
                    Divider()
                    display
                }
                .padding(20)
            }
            Divider()
            HStack {
                Text("Pipeline Island \(Bundle.main.shortVersion)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: onClose).keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 480, minHeight: 540)
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("GitLab account").font(.headline)
                Spacer()
                if account.busy {
                    ProgressView().controlSize(.small)
                } else if account.client != nil {
                    Text("\(preferences.username ?? "Account") · \(preferences.host)")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }
            Text("Enter your GitLab server and a personal access token with read_api access. Tokens are saved in Keychain for this server only.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("API Host")
                    TextField("https://gitlab.com", text: $apiDraft)
                        .onChange(of: apiDraft) { old, new in
                            if GitLabHost(old) != GitLabHost(new) {
                                tokenField = ""
                                webDraft = ""
                            }
                        }
                }
                GridRow {
                    Text("Web Host")
                    TextField("Same as API Host", text: $webDraft)
                }
                GridRow {
                    Text("Token")
                    SecureField(account.client == nil ? "Paste a token or use a saved one" : "Leave blank to use the saved token",
                                text: $tokenField)
                }
            }
            .textFieldStyle(.roundedBorder)
            if !valid {
                Text("Use an HTTPS host, optionally with a port. Leave out paths and query strings.")
                    .foregroundStyle(.red).font(.callout)
            } else if let problem = account.message ?? model.state.error {
                Text(problem).foregroundStyle(.orange).font(.callout)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            HStack {
                Button("Create token…") {
                    if let origin = (web ?? host)?.origin,
                       let url = URL(string: origin + "/-/user_settings/personal_access_tokens") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .disabled(!valid)
                if account.client == nil {
                    Menu("Old token") {
                        Button("Import old token…") { confirmImport = true }.disabled(!valid)
                        Button("Delete old token…", role: .destructive) { confirmLegacyRemoval = true }
                    }
                    .fixedSize()
                        .alert("Delete tokens from older versions?", isPresented: $confirmLegacyRemoval) {
                            Button("Cancel", role: .cancel) {}
                            Button("Delete", role: .destructive) { Task { await account.removeLegacy() } }
                        } message: {
                            Text("This removes any old Pipeline Island tokens that were saved without a server address.")
                        }
                        .alert("Import a token from an older version?", isPresented: $confirmImport) {
                            Button("Cancel", role: .cancel) {}
                            Button("Import") { connect(.legacy) }
                        } message: {
                            Text("Only continue if the old token belongs to \(host?.origin ?? ""). It will be sent there for verification and moved to this server’s Keychain entry.")
                        }
                } else {
                    Button("Remove token…", role: .destructive) { confirmRemoval = true }
                        .alert("Remove the token for \(preferences.host)?", isPresented: $confirmRemoval) {
                            Button("Cancel", role: .cancel) {}
                            Button("Remove", role: .destructive) {
                                Task {
                                    await account.disconnect()
                                    if account.client == nil { resetDrafts() }
                                }
                            }
                        }
                }
                Spacer()
                Button(connectTitle) { connect(tokenField.isEmpty ? .saved : .pasted(tokenField)) }
                    .keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .disabled(account.busy)
    }

    private var connectTitle: String {
        if !tokenField.isEmpty { return "Verify and Save" }
        if account.client == nil || host != GitLabHost(preferences.host) { return "Use Saved Token" }
        return webDraft == preferences.webHostOverride ? "Verify" : "Verify and Save"
    }

    private func resetDrafts() {
        apiDraft = preferences.host
        webDraft = preferences.webHostOverride
        tokenField = ""
    }

    private func connect(_ source: AccountSession.Source) {
        guard let host, valid else { return }
        let override = web
        Task {
            if await account.connect(host: host, webHost: override, source: source) { resetDrafts() }
        }
    }

    private var pipelineScope: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Which projects").font(.headline)
            Picker("Projects", selection: $preferences.scope) {
                ForEach([PipelineScope.all, .mine, .groups, .projects], id: \.self) { scope in
                    Text(scope.label + countLabel(for: scope)).tag(scope)
                }
            }
            .pickerStyle(.radioGroup).labelsHidden()

            if preferences.scope == .groups || preferences.scope == .projects {
                if let client = account.client {
                    let isGroup = preferences.scope == .groups
                    ProjectPicker(client: client, groups: isGroup,
                                  selection: isGroup ? $preferences.selectedGroups : $preferences.selectedProjects)
                        .id(PickerIdentity(client: ObjectIdentifier(client), scope: preferences.scope))
                } else {
                    Text("Connect to GitLab to choose what to watch.").foregroundStyle(.secondary)
                }
            }
            Text("Whose runs").font(.headline).padding(.top, 6)
            Picker("Runs", selection: $preferences.authorScope) {
                ForEach(PipelineAuthorScope.allCases, id: \.self) { scope in
                    Text(scope.label + authorCountLabel(for: scope)).tag(scope)
                }
            }
            .pickerStyle(.radioGroup).labelsHidden()
        }
    }

    private struct PickerIdentity: Hashable {
        let client: ObjectIdentifier
        let scope: PipelineScope
    }

    private func projects(for scope: PipelineScope) -> [Project] {
        model.state.unfilteredProjects.filter {
            scope.includes($0, groups: preferences.selectedGroups, projects: preferences.selectedProjects,
                           username: model.state.username)
        }
    }

    private func countLabel(for scope: PipelineScope) -> String {
        guard model.state.lastUpdate != nil else { return "" }
        return " (\(projects(for: scope).count))"
    }

    private func authorCountLabel(for scope: PipelineAuthorScope) -> String {
        guard model.state.lastUpdate != nil, let username = model.state.username else { return "" }
        let runs = projects(for: preferences.scope).flatMap(\.pipelineList)
        return " (\(scope == .me ? runs.filter { $0.wasTriggered(by: username) }.count : runs.count))"
    }

    // MARK: - Display

    private var display: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Where to show the island")
                .font(.headline)

            ForEach(displayOptions, id: \.preference) { option in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: preferences.screenPreference == option.preference
                          ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(preferences.screenPreference == option.preference
                                         ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(option.title)
                            .font(.system(size: 12, weight: .medium))
                        Text(option.detail)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture { preferences.screenPreference = option.preference }
            }

            Divider().padding(.vertical, 4)

            Text("Theme")
                .font(.system(size: 12, weight: .medium))
            Picker("Theme", selection: Binding(
                get: { preferences.appearance },
                set: { next in
                    preferences.appearance = next
                    NotificationCenter.default.post(
                        name: .pipelineIslandAppearanceDidChange,
                        object: nil
                    )
                }
            )) {
                ForEach(AppearancePreference.allCases) { preference in
                    Text(preference.title).tag(preference)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text("Auto follows macOS. Light uses darkened status colours (≥3:1 on white).")
                .font(.caption)
                .foregroundStyle(.tertiary)

            Toggle(isOn: Binding(
                get: { launchAtLogin },
                set: { wanted in
                    switch LaunchAtLogin.set(wanted) {
                    case .success(let actual):
                        launchAtLogin = actual
                        launchError = nil
                    case .failure(let error):
                        launchAtLogin = LaunchAtLogin.isEnabled
                        launchError = error.localizedDescription
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Launch at login")
                        .font(.system(size: 12, weight: .medium))
                    Text(launchError ?? LaunchAtLogin.statusDescription)
                        .font(.caption)
                        .foregroundStyle(launchError == nil ? Color.secondary.opacity(0.7) : Color.red)
                }
            }
            .toggleStyle(.switch)

            if LaunchAtLogin.wasDeniedBySystem {
                Button("Open Login Items…") { LaunchAtLogin.openSystemSettings() }
                    .controlSize(.small)
                    .padding(.leading, 2)
            }

            Toggle(isOn: $preferences.haptics) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Haptic feedback")
                        .font(.system(size: 12, weight: .medium))
                    Text(hapticsDetail)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .toggleStyle(.switch)

            if preferences.haptics {
                HStack(spacing: 8) {
                    Text("Try:")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Button("Start") { Haptics.demoStart() }
                    Button("Success") { Haptics.demoSuccess() }
                    Button("Failure") { Haptics.demoFailure() }
                }
                .controlSize(.small)
                .padding(.leading, 2)
            }
        }
    }

    /// Say plainly whether haptics can actually be felt on this hardware.
    private var hapticsDetail: String {
        Haptics.isSupported
            ? "A tap when a pipeline starts, finishes, or fails. Requires a Force Touch trackpad."
            : "No Force Touch trackpad detected — haptics will not be felt on a mouse."
    }

    private struct DisplayOption {
        let preference: NotchGeometry.ScreenPreference
        let title: String
        let detail: String
    }

    /// Display choices, labelled with the actual attached screens.
    private var displayOptions: [DisplayOption] {
        let screens = NSScreen.screens
        func describe(_ screen: NSScreen?) -> String {
            guard let screen else { return "not attached" }
            let size = "\(Int(screen.frame.width))×\(Int(screen.frame.height))"
            let notch = screen.safeAreaInsets.top > 0 ? ", has a notch" : ""
            return "\(screen.localizedName) — \(size)\(notch)"
        }

        let notched = screens.first { $0.safeAreaInsets.top > 0 }
        let builtIn = screens.first {
            $0.safeAreaInsets.top > 0
                || $0.localizedName.lowercased().contains("built-in")
                || $0.localizedName.lowercased().contains("liquid retina")
        }
        let external = screens.first { screen in
            !(screen.safeAreaInsets.top > 0
                || screen.localizedName.lowercased().contains("built-in")
                || screen.localizedName.lowercased().contains("liquid retina"))
        }

        return [
            DisplayOption(
                preference: .notched,
                title: "Notch display",
                detail: notched.map(describe) ?? "No notched display attached — falls back to the menu bar display."
            ),
            DisplayOption(
                preference: .primary,
                title: "Main display",
                detail: describe(screens.first { $0.frame.origin == .zero } ?? screens.first)
            ),
            DisplayOption(
                preference: .main,
                title: "Active display",
                detail: "Wherever the keyboard focus is — the island follows you between screens."
            ),
            DisplayOption(
                preference: .builtIn,
                title: "Built-in display",
                detail: builtIn.map(describe) ?? "Lid closed or no built-in display detected."
            ),
            DisplayOption(
                preference: .external,
                title: "External display",
                detail: external.map(describe) ?? "No external display attached — falls back to the menu bar display."
            ),
        ]
    }

}

private struct ProjectPicker: View {
    let client: GitLabClient
    let groups: Bool
    @Binding var selection: Set<String>
    @State private var paths: [String] = []
    @State private var search = ""
    @State private var loading = true
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if loading {
                ProgressView(groups ? "Loading organizations…" : "Loading projects…").controlSize(.small)
            } else if let error {
                Text(error).font(.callout).foregroundStyle(.secondary)
                Button("Try again") { attempt += 1 }
            } else if paths.isEmpty {
                Text(groups ? "No organizations found." : "No projects found.")
            } else {
                HStack {
                    TextField(groups ? "Find an organization" : "Find a project", text: $search)
                    Text("\(selection.count) selected").font(.caption).foregroundStyle(.secondary)
                    Button("Clear") { selection.removeAll() }.disabled(selection.isEmpty)
                }
                let results = paths.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
                if results.isEmpty {
                    Text("No matches").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(results, id: \.self) { path in
                                Toggle(path, isOn: Binding(
                                    get: { selection.contains(path) },
                                    set: { if $0 { selection.insert(path) } else { selection.remove(path) } }
                                )).toggleStyle(.checkbox).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                    .frame(height: min(154, CGFloat(results.count) * 24 + 6))
                }
                if selection.isEmpty {
                    Text("Select at least one to see pipelines.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.leading, 20)
        .task(id: attempt) {
            loading = true
            error = nil
            defer { loading = false }
            do {
                if groups {
                    paths = try await client.fetchGroups().groups.map(\.fullPath).sorted()
                } else {
                    paths = try await client.fetchProjects().map(\.fullPath).sorted()
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

extension Bundle {
    var shortVersion: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
}
