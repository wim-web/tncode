import AppKit
import CryptoKit
import Darwin
import SwiftUI

@main
@MainActor
struct TncodeApp: App {
    @NSApplicationDelegateAdaptor(WorkspaceApplicationDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var model: WorkspaceModel
    @StateObject private var appearance: AppearanceSettings
    @State private var environmentReady = false
    @State private var launched = false
    @State private var openingURL: UUID?
    @State private var showWelcomeAfterSettings = false
    private let browserDefaults: UserDefaults
    private let workspacePasteboard: NSPasteboard
    private let launchProject: URL?

    init() {
        signal(SIGPIPE, SIG_IGN)
        let args = CommandLine.arguments
        let override = args.firstIndex(of: "--workspace").flatMap { index in
            args.indices.contains(index + 1) ? args[index + 1] : nil
        }
        // Like T3 Code's ~/.t3, the data folder sits in the home folder. A Dev build has its own.
        let home = FileManager.default.homeDirectoryForCurrentUser
        let edition = AppEdition.current
        let root = override.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            ?? home.appendingPathComponent(edition.dataFolder, isDirectory: true)
        if let index = args.firstIndex(of: "--pair-environment-from-stdin") {
            LinkedEnvironmentPairing.run(root: root, environmentId: args.dropFirst(index + 1).first)
        }
        if override == nil, let seed = edition.seed {
            do {
                try AppEditionSeed.refresh(root: root, from: home.appendingPathComponent(seed.dataFolder, isDirectory: true),
                                           seed: seed, bundleIdentifier: Bundle.main.bundleIdentifier)
            } catch {
                FileHandle.standardError.write(Data("Could not copy the release app's data: \(error)\n".utf8))
            }
        }
        launchProject = args.firstIndex(of: "--project").flatMap { index in
            args.indices.contains(index + 1) ? URL(fileURLWithPath: args[index + 1], isDirectory: true) : nil
        }
        let service = "dev.tncode.model-key"
        let scope = SHA256.hash(data: Data(root.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let keychainService = override == nil ? service : "\(service).\(scope)"
        browserDefaults = override.flatMap { _ in UserDefaults(suiteName: "dev.tncode.browser.\(scope)") } ?? .standard
        if override != nil, let name = ProcessInfo.processInfo.environment["TNCODE_TEST_PASTEBOARD"],
           name.hasPrefix("dev.tncode.verification.") {
            workspacePasteboard = NSPasteboard(name: .init(name))
        } else {
            workspacePasteboard = .general
        }
        if args.contains("--set-api-key-from-stdin") || args.contains("--remove-api-key") {
            do {
                let store = try WorkspaceStore(root: root)
                let settings = try store.load().effectiveModel().validated()
                guard settings.provider.piProviderID == nil else {
                    throw WorkspaceError("Pi manages this login.")
                }
                let vault = KeyVault(service: keychainService)
                if args.contains("--remove-api-key") {
                    try vault.remove(settings.account)
                } else {
                    let input = FileHandle.standardInput.readDataToEndOfFile()
                    let key = String(decoding: input, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    try vault.save(KeyVault.validatedKey(key), account: settings.account)
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Could not update the API key.\n".utf8))
                exit(1)
            }
        }
        LoginShellEnvironment.preload()
        // A verification run with its own workspace never updates the app it runs from.
        let model = WorkspaceModel(root: root, keychainService: keychainService,
                                   appBuild: override == nil ? AppBuild.current() : nil)
        model.remoteDelegationClient = LinkedDelegationClient(root: root)
        let diagnostics = AppDiagnostics(root: root, app: AppDiagnostics.describe())
        model.diagnostics = diagnostics
        // A verification run keeps the record but shows no toast its scenario does not expect.
        if override != nil { diagnostics.onEvent = nil }
        _model = StateObject(wrappedValue: model)
        let appearanceDefaults = override == nil ? .standard : UserDefaults(suiteName: "dev.tncode.appearance.\(scope)")
        _appearance = StateObject(wrappedValue: AppearanceSettings(defaults: appearanceDefaults))
        appDelegate.model = model
    }

    var body: some Scene {
        Window("tncode", id: "workspace") {
            Group {
                if !environmentReady {
                    ProgressView().task {
                        await LoginShellEnvironment.load()
                        guard !Task.isCancelled else { return }
                        model.checkAgents()
                        environmentReady = true
                    }
                } else if let failure = model.startupFailure {
                    WorkspaceStartupRecoveryView(model: model, failure: failure, pasteboard: workspacePasteboard)
                } else {
                    WorkspaceView(model: model, chatWidthMode: appearance.chatWidth, browserDefaults: browserDefaults, workspacePasteboard: workspacePasteboard)
                        .onReceive(appDelegate.$finishedLaunching.first(where: { $0 })) { _ in
                            launchWorkspace()
                        }
                }
            }
                .background(WindowChrome().frame(width: 0, height: 0).accessibilityHidden(true))
                // Keeps SwiftUI from giving the title bar a backing; WindowChrome restores it if it does anyway.
                .toolbarBackground(.hidden, for: .windowToolbar)
                .handlesExternalEvents(preferring: [ThreadLink.scheme], allowing: [])
                .onOpenURL { url in
                    let request = UUID()
                    openingURL = request
                    Task {
                        await LoginShellEnvironment.load()
                        guard request == openingURL else { return }
                        if model.openSettingsLink(url) || model.openPromptLink(url) {
                            openingURL = nil
                            launchWorkspace()
                            return
                        }
                        let opened = await model.openThreadLink(url.absoluteString)
                        guard request == openingURL else { return }
                        openingURL = nil
                        if opened { launched = true } else { launchWorkspace() }
                    }
                }
                .safeAreaInset(edge: .top) {
                    if let error = model.threadLinkError {
                        HStack {
                            Text(error)
                                .accessibilityIdentifier("thread-link-error")
                            Spacer()
                            Button("Dismiss") { model.threadLinkError = nil }
                        }
                        .padding(8)
                        .background(.bar)
                    }
                }
                .modifier(SettingsPresentation(model: model, appearance: appearance, browserDefaults: browserDefaults,
                                               pasteboard: workspacePasteboard) {
                    showWelcomeAfterSettings = true
                    model.settingsRequest = nil
                })
                // Over Settings too: the About page asks from there.
                .modifier(AppUpdateInstallDialog(updater: model.appUpdater, origin: .workspace))
                // Over the workspace, Settings and popups, as T3 Code's toast viewport is.
                .overlay {
                    ToastViewport(center: model.toasts, threadID: model.conversation?.id, pasteboard: workspacePasteboard)
                }
                .onChange(of: model.settingsRequest == nil) { _, closed in
                    guard closed, showWelcomeAfterSettings else { return }
                    showWelcomeAfterSettings = false
                    model.openWelcome()
                }
                .defaultAppStorage(browserDefaults)
                .alert(model.quitFileSaveError == nil ? "Your draft couldn’t be saved" : "A file couldn’t be saved",
                       isPresented: $model.showingQuitSaveFailure) {
                    Button("Keep Editing", role: .cancel) {}
                        .accessibilityIdentifier("keep-editing-draft")
                    Button("Retry and Quit") { NSApp.terminate(nil) }
                        .accessibilityIdentifier("retry-save-and-quit")
                } message: {
                    Text(model.quitFileSaveError ?? model.composerSaveError
                         ?? String(localized: "Restore write access to the workspace and try again."))
                }
                .onChange(of: appearance.colorScheme, initial: true) { _, scheme in
                    scheme.apply(to: NSApplication.shared)
                }
                .frame(minWidth: 800, minHeight: 540)
                // Outermost so Settings and other overlays use the chosen themes too.
                .environment(\.t3Themes, appearance.themes)
                .environment(\.toasts, model.toasts)
                .t3Typography(appearance.typography)
                .environment(\.environmentIdentification, appearance.identification)
        }
        .handlesExternalEvents(matching: [ThreadLink.scheme])
        .defaultSize(width: 1080, height: 720)
        .commands {
            if environmentReady { workspaceCommands }
            CommandGroup(replacing: .appInfo) {
                Button("About \(AboutInfo().name)") { openWindow(id: AboutView.windowID) }
                    .accessibilityIdentifier("about-menu")
            }
        }

        Window("About \(AboutInfo().name)", id: AboutView.windowID) {
            AboutWindow(updater: model.appUpdater)
                .environment(\.t3Themes, appearance.themes)
                .t3Typography(appearance.typography)
        }
        .defaultSize(width: 760, height: 520)
        .windowResizability(.contentMinSize)
        .commandsRemoved()
    }

    @CommandsBuilder private var workspaceCommands: some Commands {
        WorkspaceSidebarCommands(model: model, workspacePasteboard: workspacePasteboard)
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { model.openSettings() }
                .keyboardShortcut(",")
                .accessibilityIdentifier("settings-menu")
                .disabled(model.showingSettings || model.showingCommandPalette)
            Button("Provider Settings…") { model.openSettings(.model) }
                .accessibilityIdentifier("model-settings-menu")
                .disabled(!model.canOpenModelSettings || model.showingSettings || model.showingCommandPalette)
            Button("Appearance Settings…") { model.openSettings(.appearance) }
                .accessibilityIdentifier("appearance-settings-menu")
                .disabled(model.showingSettings || model.showingCommandPalette)
            Button("Usage…") { model.openSettings(.usage) }
                .accessibilityIdentifier("usage-menu")
                .disabled(model.startupFailure != nil || model.showingSettings || model.showingCommandPalette)
            Button("Browser Settings…") { model.openSettings(.browser) }
                .accessibilityIdentifier("browser-settings-menu")
                .disabled(model.showingSettings || model.showingCommandPalette)
        }
        CommandGroup(after: .help) {
            Button("Show Welcome", action: model.openWelcome)
                .accessibilityIdentifier("show-welcome-menu")
                .disabled(!model.canOpenWelcome || model.showingSettings || model.showingWelcome)
            Button("Save Diagnostic Report", action: model.saveDiagnosticReport)
                .accessibilityIdentifier("save-diagnostic-report-menu")
        }
    }

    private func launchWorkspace() {
        guard !launched, openingURL == nil else { return }
        launched = true
        if let launchProject {
            do { try model.openProject(launchProject) }
            catch { model.error = error.localizedDescription }
        } else { model.start() }
    }
}

@MainActor
final class WorkspaceApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var model: WorkspaceModel?
    @Published private(set) var finishedLaunching = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftUI can present the window before routing the URL that launched it.
        finishedLaunching = true
        model?.diagnostics?.start()
        DiagnosticActivity.shared.watchMainThread()
        model?.appUpdater.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        guard model.savePendingEditsForQuit() else {
            model.showingQuitSaveFailure = true
            // A restart to update stops here; the next plain quit must not install.
            model.appUpdater.cancelPendingInstall()
            return .terminateCancel
        }
        guard let clone = model.cancelProjectCloneForQuit() else { return .terminateNow }
        Task {
            _ = await clone.result
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.terminate()
        model?.diagnostics?.stop()
        // Last, once the workers are stopped: the helper waits for this process to exit before it swaps the app.
        model?.appUpdater.launchPendingInstall()
    }
}

private struct WorkspaceSidebarCommands: Commands {
    @ObservedObject var model: WorkspaceModel
    let workspacePasteboard: NSPasteboard
    @FocusedValue(\.editingComposer) private var editingComposer

    private var workspaceOpen: Bool {
        model.startupFailure == nil && !model.showingWelcome && !model.showingCommandPalette && !model.showingSettings
            && model.projectPicker == nil && !model.showingQuitSaveFailure
    }

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Add Project…") { model.openFolder() }
                .keyboardShortcut("o")
                .accessibilityIdentifier("add-project-menu")
                .disabled(model.startupFailure != nil || model.blocksLeavingThread || model.showingCommandPalette
                          || model.showingSettings || model.projectPicker != nil)
            Button("New Thread") { model.sidebarCommand.send(.newThread) }
                .accessibilityIdentifier("new-thread-menu")
                .disabled(!workspaceOpen || model.blocksLeavingThread)
            if model.canStartScratchThread {
                Button("New Thread Without a Project") { model.sidebarCommand.send(.newScratchThread) }
                    .accessibilityIdentifier("new-thread-without-project-menu")
                    .disabled(!workspaceOpen || model.blocksLeavingThread)
            }
        }
        CommandGroup(after: .pasteboard) {
            Button("Paste and Match Style") {
                NSApp.sendAction(#selector(NSTextView.pasteAsPlainText(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(editingComposer != true)
            Button("Open Thread Link from Clipboard") {
                Task { await model.openThreadLink(from: workspacePasteboard) }
            }
                .help("Open a thread or draft link from the clipboard")
                .accessibilityIdentifier("open-thread-link-from-clipboard")
                .disabled(!workspaceOpen || model.projectPicker != nil)
            Button("Command Palette…", action: model.requestCommandPalette)
                .keyboardShortcut(model.keybindings.config.shortcut(for: .commandPaletteToggle)?.keyboardShortcut)
                .accessibilityIdentifier("open-command-palette")
                .disabled(!model.canOpenCommandPalette || model.showingCommandPalette)
        }
    }
}
