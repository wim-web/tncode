import AppKit
import SwiftUI

// The Git actions' dialogs: "Commit changes" (the files to include and an optional message) and the confirmation
// before an action pushes to the default branch.

/// GitActionsControl's commit dialog.
struct GitCommitDialog: View {
    @ObservedObject var store: GitActionsStore
    let model: WorkspaceModel
    let request: GitCommitDialogRequest
    /// The status with the open pull request filled in, kept current while the dialog is open.
    let status: GitActionsStatus?
    @State private var message: String
    @State private var excluded: Set<String> = []
    @State private var editing = false
    @AppStorage(ExternalEditor.storageKey) private var preferredEditor = ""
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(store: GitActionsStore, model: WorkspaceModel, request: GitCommitDialogRequest, status: GitActionsStatus?) {
        self.store = store
        self.model = model
        self.request = request
        self.status = status
        _message = State(initialValue: request.draft)
    }

    private var files: [GitActionsStatus.File] { status?.files ?? [] }
    private var included: [GitActionsStatus.File] { files.filter { !excluded.contains($0.path) } }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitCommitDialog.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let allIncluded = included.count == files.count
        let noneIncluded = included.isEmpty
        VStack(alignment: .leading, spacing: 0) {
            T3DialogHeader(title: String(localized: "Commit changes"),
                           description: String(localized: "Review and confirm your commit. Leave the message blank to auto-generate one."),
                           bottomPadding: 12)
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                        GridRow {
                            Text("Folder").foregroundStyle(palette.mutedForeground)
                            Text(verbatim: request.context.name)
                                .fontWeight(.medium)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        GridRow {
                            Text("Branch").foregroundStyle(palette.mutedForeground)
                            HStack(spacing: 8) {
                                Text(verbatim: status?.refName ?? String(localized: "(detached HEAD)"))
                                    .fontWeight(.medium)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 0)
                                if status?.isDefaultRef == true {
                                    Text("Default branch").foregroundStyle(palette.warning)
                                }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            if editing && !files.isEmpty {
                                // Checked, unchecked or mixed, as the Diff panel's Include all files.
                                Toggle(sources: files.map { inclusion($0.path) }, isOn: \.self) { Text("Include all files") }
                                    .labelsHidden()
                                    .toggleStyle(.checkbox)
                                    .accessibilityLabel(Text("Include all files"))
                                    .accessibilityIdentifier("git-commit-dialog-include-all")
                            }
                            Text("Files").foregroundStyle(palette.mutedForeground)
                            if !allIncluded && !editing {
                                Text("(\(included.count) of \(files.count))").foregroundStyle(palette.mutedForeground)
                            }
                            Spacer(minLength: 8)
                            if !files.isEmpty {
                                Button { editing.toggle() } label: {
                                    Text(editing ? "Done" : "Edit").t3Font(size: 12, weight: .medium)
                                }
                                .buttonStyle(T3DialogButtonStyle(kind: .ghostMuted))
                                .controlSize(.small)
                                .accessibilityIdentifier("git-commit-dialog-edit")
                            }
                        }
                        if files.isEmpty {
                            Text("none").fontWeight(.medium)
                        } else {
                            fileList(palette)
                            HStack(spacing: 0) {
                                Spacer()
                                Text(verbatim: "+\(included.reduce(0) { $0 + $1.insertions })")
                                    .foregroundStyle(palette.success)
                                Text(verbatim: " / ").foregroundStyle(palette.mutedForeground)
                                Text(verbatim: "-\(included.reduce(0) { $0 + $1.deletions })")
                                    .foregroundStyle(palette.destructiveForeground)
                            }
                            .t3Font(size: 14, design: .monospaced)
                            .monospacedDigit()
                        }
                    }
                }
                .t3Font(size: 14)
                .padding(12)
                .background(palette.isDark ? Color.white.opacity(0.035) : Color(hex: 0xFCFCFC),
                            in: RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(palette.isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.05))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Commit message (optional)").t3Font(size: 14, weight: .medium)
                    TextField("", text: $message,
                              prompt: Text("Leave empty to auto-generate").foregroundStyle(palette.mutedForeground),
                              axis: .vertical)
                        .textFieldStyle(.plain)
                        .labelsHidden()
                        .t3Font(size: 14)
                        .lineLimit(3...8)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.input) }
                        .accessibilityLabel(Text("Commit message (optional)"))
                        .accessibilityIdentifier("git-commit-dialog-message")
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 8)
            HStack(spacing: 8) {
                Button { store.commitDialog = nil } label: { Text("Cancel") }
                    .buttonStyle(T3DialogButtonStyle(kind: .outline))
                    .accessibilityIdentifier("git-commit-dialog-cancel")
                Button { commit(featureBranch: true) } label: { Text("Commit on new branch") }
                    .buttonStyle(T3DialogButtonStyle(kind: .outline))
                    .disabled(noneIncluded)
                    .accessibilityIdentifier("git-commit-dialog-new-branch")
                Button { commit(featureBranch: false) } label: { Text("Commit") }
                    .buttonStyle(T3DialogButtonStyle(kind: .primary))
                    .disabled(noneIncluded)
                    .accessibilityIdentifier("git-commit-dialog-commit")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 24)
        }
        .onChange(of: status?.refName) { _, _ in excluded = [] }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Commit changes"))
        .accessibilityIdentifier("git-commit-dialog")
    }

    private func inclusion(_ path: String) -> Binding<Bool> {
        Binding { !excluded.contains(path) } set: { included in
            if included { excluded.remove(path) } else { excluded.insert(path) }
        }
    }

    private func fileList(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("GitCommitDialog.fileList")
        return ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(files, id: \.path) { file in
                    GitCommitDialogFileRow(file: file, excluded: excluded.contains(file.path), editing: editing,
                                           toggle: {
                                               if excluded.contains(file.path) { excluded.remove(file.path) }
                                               else { excluded.insert(file.path) }
                                           }, open: { open(file.path) })
                }
            }
            .padding(4)
        }
        .frame(height: 176)
        .background(palette.isDark ? Color.white.opacity(0.025) : palette.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(palette.isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.05))
        }
    }

    /// "Open {path} in editor": the file in the editor the Open in row uses, with T3 Code's toasts when no editor
    /// is available or it does not open.
    private func open(_ path: String) {
        guard let root = status?.rootPath else { return }
        let thread = request.context.threadID
        guard let editor = ExternalEditor.preferred(preferredEditor) else {
            model.toasts.add(.error, title: String(localized: "Editor opening is unavailable."), threadID: thread)
            return
        }
        let url = URL(fileURLWithPath: root).appendingPathComponent(path)
        if editor.editor == .fileManager {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let toasts = model.toasts
            NSWorkspace.shared.open([url], withApplicationAt: editor.app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                guard let error else { return }
                Task { @MainActor in toasts.error(String(localized: "Unable to open file"), error, threadID: thread) }
            }
        }
    }

    private func commit(featureBranch: Bool) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let paths = included.count == files.count ? nil : included.map(\.path)
        let context = request.context
        store.commitDialog = nil
        store.run(.commit, context: context, model: model, commitMessage: text.isEmpty ? nil : text, filePaths: paths,
                  featureBranch: featureBranch, skipDefaultBranchPrompt: featureBranch)
    }
}

private struct GitCommitDialogFileRow: View {
    let file: GitActionsStatus.File
    let excluded: Bool
    let editing: Bool
    let toggle: () -> Void
    let open: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitCommitDialogFileRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 8) {
            if editing {
                Toggle(isOn: Binding(get: { !excluded }, set: { _ in toggle() })) { Text("Include \(file.path)") }
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .accessibilityLabel(Text("Include \(file.path)"))
            }
            Button(action: open) {
                HStack(spacing: 12) {
                    Text(verbatim: file.path)
                        .foregroundStyle(excluded ? palette.mutedForeground : palette.foreground)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Group {
                        if excluded {
                            Text("Excluded").foregroundStyle(palette.mutedForeground)
                        } else {
                            HStack(spacing: 0) {
                                Text(verbatim: "+\(file.insertions)").foregroundStyle(palette.success)
                                Text(verbatim: " / ").foregroundStyle(palette.mutedForeground)
                                Text(verbatim: "-\(file.deletions)").foregroundStyle(palette.destructiveForeground)
                            }
                            .monospacedDigit()
                        }
                    }
                    .fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("Open \(file.path) in editor"))
            .accessibilityLabel(Text("Open \(file.path) in editor"))
        }
        .t3Font(size: 14, design: .monospaced)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(hovering ? palette.accentFill.opacity(0.5) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .onHover { hovering = $0 }
    }
}

/// The confirmation before an action pushes to the default branch: Abort, continue on this branch, or check out a
/// feature branch and run the action there.
struct GitDefaultBranchDialog: View {
    @ObservedObject var store: GitActionsStore
    let model: WorkspaceModel
    let request: GitConfirmationRequest
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitDefaultBranchDialog.body")
        let confirmation = request.confirmation
        let blocker = confirmation.featureBranchBlocker
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                T3DialogHeader(title: confirmation.title, description: confirmation.message, bottomPadding: 0)
                if let blocker {
                    Text(verbatim: blocker)
                        .t3Font(size: 12)
                        .foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 24)
                }
            }
            .padding(.bottom, 8)
            HStack(spacing: 8) {
                Button { store.confirmation = nil } label: { Text("Abort") }
                    .buttonStyle(T3DialogButtonStyle(kind: .outline))
                    .accessibilityIdentifier("git-default-branch-abort")
                Spacer(minLength: 0)
                Button { proceed(featureBranch: false) } label: { Text(verbatim: confirmation.continueLabel) }
                    .buttonStyle(T3DialogButtonStyle(kind: .outline))
                    .accessibilityIdentifier("git-default-branch-continue")
                Button { proceed(featureBranch: true) } label: { Text("Check out feature branch & continue") }
                    .buttonStyle(T3DialogButtonStyle(kind: .primary))
                    .disabled(blocker != nil)
                    .accessibilityIdentifier("git-default-branch-feature")
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 24)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: confirmation.title))
        .accessibilityIdentifier("git-default-branch-dialog")
    }

    private func proceed(featureBranch: Bool) {
        let confirmation = request.confirmation
        store.confirmation = nil
        store.run(confirmation.action, context: request.context, model: model, commitMessage: confirmation.commitMessage,
                  filePaths: confirmation.filePaths, featureBranch: featureBranch, skipDefaultBranchPrompt: true)
    }
}

/// "Publish repository": where to host it (GitHub), the repository and its visibility, then the result.
struct GitPublishDialog: View {
    @ObservedObject var store: GitActionsStore
    let model: WorkspaceModel
    let request: GitPublishRequest
    @State private var step = 0
    @State private var viewer: String?
    @State private var viewerError: String?
    @State private var repository: String?
    @State private var isPrivate = true
    @State private var remoteName = "origin"
    @State private var transport = GitPublishProtocol.ssh
    @State private var advanced = false
    @State private var pending = false
    @State private var failure: String?
    @State private var result: GitPublishResult?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private static let provider = "GitHub"

    private var path: String { repository ?? viewer.map { $0 + "/" } ?? "" }
    private var parts: (owner: String, name: String) {
        let pieces = path.trimmingCharacters(in: .whitespaces).split(separator: "/", omittingEmptySubsequences: false)
        let owner = pieces.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let name = pieces.dropFirst().joined(separator: "/").trimmingCharacters(in: .whitespaces)
        return (owner, name)
    }
    private var canPublish: Bool { viewer != nil && !pending && !parts.owner.isEmpty && !parts.name.isEmpty }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitPublishDialog.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                T3DialogHeader(title: String(localized: "Publish repository"),
                               description: String(localized: "Pick where to host it, then point us at a repo to push to."),
                               bottomPadding: 0)
                GitPublishSteps(current: step,
                                steps: [String(localized: "Provider"), String(localized: "Repository"), String(localized: "Summary")],
                                summaries: [Self.provider, result?.repository.nameWithOwner, nil]) { index in
                    if result == nil, index < step { step = index }
                }
                .padding(.horizontal, 24)
            }
            Group {
                switch step {
                case 0: providerStep(palette)
                case 1: repositoryStep(palette)
                default: summaryStep(palette)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                if step == 2 {
                    Button { store.publishDialog = nil } label: { Text("Done") }
                        .buttonStyle(T3DialogButtonStyle(kind: .primary))
                        .accessibilityIdentifier("git-publish-done")
                } else {
                    Button { if step == 0 { store.publishDialog = nil } else { step -= 1 } } label: {
                        Text(step == 0 ? "Cancel" : "Back")
                    }
                    .buttonStyle(T3DialogButtonStyle(kind: .outline))
                    .disabled(pending)
                    if step == 0 {
                        Button { step = 1 } label: { Text("Next") }
                            .buttonStyle(T3DialogButtonStyle(kind: .primary))
                            .disabled(viewer == nil)
                            .accessibilityIdentifier("git-publish-next")
                    } else {
                        Button(action: publish) {
                            HStack(spacing: 6) {
                                if pending { GitActionsDialogSpinner() }
                                Text(pending ? "Publishing..." : "Publish")
                            }
                        }
                        .buttonStyle(T3DialogButtonStyle(kind: .primary))
                        .disabled(!canPublish)
                        .accessibilityIdentifier("git-publish-submit")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(palette.dialogFooterFill)
            .overlay(alignment: .top) { Rectangle().fill(palette.border).frame(height: 1) }
            .padding(.top, 24)
        }
        .task {
            do {
                viewer = try await model.gitHubReader(directory: request.context.directory).viewerLogin()
            } catch {
                viewerError = error.localizedDescription
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Publish repository"))
        .accessibilityIdentifier("git-publish-dialog")
    }

    private func providerStep(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("GitPublishDialog.providerStep")
        return VStack(alignment: .leading, spacing: 8) {
            Text("Provider").t3Font(size: 12, weight: .medium).foregroundStyle(palette.foreground)
            HStack(spacing: 8) {
                HStack(spacing: 12) {
                    ProviderLogoShape(logo: .gitHub)
                        .fill(viewer == nil ? palette.mutedForeground : palette.foreground, style: FillStyle(eoFill: true))
                        .frame(width: 20, height: 20)
                    Text(verbatim: Self.provider)
                        .t3Font(size: 14, weight: .medium)
                        .foregroundStyle(palette.foreground)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if viewer == nil, viewerError != nil {
                        Button {
                            store.publishDialog = nil
                            model.openSettings(.sourceControl)
                        } label: {
                            Text("Setup Required").t3Font(size: 11, weight: .medium).foregroundStyle(palette.warning)
                                .padding(.horizontal, 6).frame(height: 20)
                                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.warning.opacity(0.4)) }
                        }
                        .buttonStyle(.plain)
                        .help(Text(verbatim: viewerError ?? ""))
                    } else if viewer == nil {
                        GitActionsDialogSpinner()
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity)
                .modifier(GitPublishCard(selected: viewer != nil))
                .opacity(viewer == nil && viewerError != nil ? 0.64 : 1)
                Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
            }
        }
    }

    private func repositoryStep(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("GitPublishDialog.repositoryStep")
        return VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Repository").t3Font(size: 12, weight: .medium).foregroundStyle(palette.foreground)
                HStack(spacing: 0) {
                    HStack(spacing: 6) {
                        ProviderLogoShape(logo: .gitHub).fill(.foreground, style: FillStyle(eoFill: true))
                            .frame(width: 14, height: 14)
                        Text(verbatim: "github.com/")
                    }
                    .t3Font(size: 12, design: .monospaced)
                    .foregroundStyle(palette.mutedForeground)
                    .padding(.horizontal, 10)
                    .frame(maxHeight: .infinity)
                    .background(palette.muted.opacity(0.5))
                    .overlay(alignment: .trailing) { Rectangle().fill(palette.input).frame(width: 1) }
                    TextField("", text: Binding(get: { path }, set: { repository = $0 }),
                              prompt: Text(verbatim: "owner/repository").foregroundStyle(palette.mutedForeground.opacity(0.6)))
                        .textFieldStyle(.plain)
                        .labelsHidden()
                        .t3Font(size: 14, design: .monospaced)
                        .padding(.horizontal, 12)
                        .disabled(pending)
                        .onSubmit(publish)
                        .accessibilityLabel(Text("Repository"))
                        .accessibilityIdentifier("git-publish-repository")
                }
                .frame(height: 36)
                .background(palette.canvas)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.input) }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Visibility").t3Font(size: 12, weight: .medium).foregroundStyle(palette.foreground)
                HStack(spacing: 8) {
                    visibility(true, glyph: .lock, title: String(localized: "Private"),
                               description: String(localized: "Only invited people"), palette: palette)
                    visibility(false, glyph: .globe, title: String(localized: "Public"),
                               description: String(localized: "Anyone on the web"), palette: palette)
                }
                .disabled(pending)
            }
            VStack(alignment: .leading, spacing: 12) {
                Button { advanced.toggle() } label: {
                    HStack(spacing: 4) {
                        LucideIcon(.chevronDown, size: 14).rotationEffect(.degrees(advanced ? 0 : -90))
                        Text("Advanced").t3Font(size: 12, weight: .medium)
                    }
                    .foregroundStyle(palette.mutedForeground)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(advanced ? .isSelected : [])
                if advanced {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Remote").t3Font(size: 12, weight: .medium)
                            TextField("", text: $remoteName, prompt: Text(verbatim: "origin"))
                                .textFieldStyle(T3TextFieldStyle(height: 32))
                                .disabled(pending)
                                .accessibilityLabel(Text("Remote"))
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Protocol").t3Font(size: 12, weight: .medium)
                            HStack(spacing: 0) {
                                ForEach(GitPublishProtocol.allCases, id: \.self) { option in
                                    Button { transport = option } label: {
                                        Text(verbatim: option == .ssh ? "SSH" : "HTTPS")
                                            .t3Font(size: 13, weight: .medium)
                                            .foregroundStyle(transport == option ? palette.foreground : palette.mutedForeground)
                                            .frame(maxWidth: .infinity, minHeight: 30)
                                            .background(transport == option ? palette.segmentedSelected : .clear,
                                                        in: RoundedRectangle(cornerRadius: 6))
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(transport == option ? .isSelected : [])
                                }
                            }
                            .padding(1)
                            .background(palette.muted, in: RoundedRectangle(cornerRadius: 7))
                            .disabled(pending)
                        }
                    }
                }
            }
            if pending {
                HStack(spacing: 8) {
                    GitActionsDialogSpinner()
                    Text("Publishing repository to \(Self.provider)...")
                }
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.isDark ? Color.white.opacity(0.035) : palette.muted.opacity(0.4),
                            in: RoundedRectangle(cornerRadius: 6))
            } else if let failure {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Publish failed").fontWeight(.medium)
                    Text(verbatim: failure).opacity(0.9).fixedSize(horizontal: false, vertical: true)
                }
                .t3Font(size: 12)
                .foregroundStyle(palette.destructiveForeground)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.destructive.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.destructive.opacity(0.4)) }
            }
        }
    }

    private func visibility(_ value: Bool, glyph: LucideGlyph, title: String, description: String,
                            palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("GitPublishDialog.visibility")
        return Button { isPrivate = value } label: {
            HStack(spacing: 12) {
                LucideIcon(glyph).foregroundStyle(palette.mutedForeground)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: title).t3Font(size: 14, weight: .medium).foregroundStyle(palette.foreground)
                    Text(verbatim: description).t3Font(size: 12).foregroundStyle(palette.mutedForeground)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .modifier(GitPublishCard(selected: isPrivate == value))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isPrivate == value ? .isSelected : [])
    }

    @ViewBuilder
    private func summaryStep(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("GitPublishDialog.summaryStep")
        if let result {
            VStack(spacing: 16) {
                VStack(spacing: 8) {
                    LucideIcon(.check, size: 16)
                        .foregroundStyle(palette.success)
                        .frame(width: 32, height: 32)
                        .background(palette.success.opacity(0.15), in: Circle())
                    Text(result.pushed ? "Repository published" : "Repository created")
                        .t3Font(size: 14, weight: .semibold)
                        .foregroundStyle(palette.foreground)
                    Group {
                        if result.pushed {
                            Text("\(result.branch) is now live on \(Self.provider).")
                        } else {
                            Text("Remote \"\(result.remoteName)\" is set up. Make a commit and push it to share your code.")
                        }
                    }
                    .t3Font(size: 12)
                    .foregroundStyle(palette.mutedForeground)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                }
                .frame(maxWidth: .infinity)
                HStack(spacing: 8) {
                    ProviderLogoShape(logo: .gitHub).fill(palette.mutedForeground, style: FillStyle(eoFill: true))
                        .frame(width: 14, height: 14)
                    Text(verbatim: result.repository.nameWithOwner)
                        .t3Font(size: 12, design: .monospaced)
                        .foregroundStyle(palette.foreground)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(palette.isDark ? Color.white.opacity(0.035) : palette.muted.opacity(0.4),
                            in: RoundedRectangle(cornerRadius: 8))
                Button { NSWorkspace.shared.open(result.repository.url) } label: {
                    Text("Open on \(Self.provider)").frame(maxWidth: .infinity)
                }
                .buttonStyle(T3DialogButtonStyle(kind: .outline))
            }
        } else {
            Text("Publish result unavailable.")
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
        }
    }

    private func publish() {
        guard canPublish else { return }
        let (owner, name) = parts
        let remote = remoteName.trimmingCharacters(in: .whitespaces).isEmpty
            ? "origin" : remoteName.trimmingCharacters(in: .whitespaces)
        failure = nil
        pending = true
        Task {
            defer { pending = false }
            do {
                result = try await store.publish(request.context, owner: owner, name: name, isPrivate: isPrivate,
                                                 remoteName: remote, using: transport, model: model)
                step = 2
            } catch is CancellationError {
            } catch {
                failure = error.localizedDescription.isEmpty ? String(localized: "An error occurred.")
                    : error.localizedDescription
            }
        }
    }
}

/// The publish dialog's provider and visibility cards: a hairline card that rings in the primary colour when chosen.
private struct GitPublishCard: ViewModifier {
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("GitPublishCard.body")
        let palette = T3Palette(colorScheme, t3Themes)
        content
            .background(selected && palette.isDark ? palette.primary.opacity(0.1)
                            : palette.isDark ? Color.white.opacity(0.035) : palette.canvas,
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? palette.primary.opacity(palette.isDark ? 0.3 : 1)
                                    : palette.isDark ? Color.clear : palette.border,
                                  lineWidth: selected ? 2 : 1)
            }
    }
}

/// The stepper under the publish dialog's title: numbered steps, each with what was chosen there.
private struct GitPublishSteps: View {
    let current: Int
    let steps: [String]
    let summaries: [String?]
    let select: (Int) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitPublishSteps.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                if index > 0 {
                    Rectangle().fill(palette.border).frame(height: 1).frame(maxWidth: 24)
                }
                Button { select(index) } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: "\(index + 1)")
                            .t3Font(size: 11, weight: .semibold)
                            .monospacedDigit()
                            .foregroundStyle(index <= current ? palette.primaryForeground : palette.mutedForeground)
                            .frame(width: 18, height: 18)
                            .background(index <= current ? palette.primary : palette.muted, in: Circle())
                        VStack(alignment: .leading, spacing: 0) {
                            Text(verbatim: title)
                                .t3Font(size: 12, weight: .medium)
                                .foregroundStyle(index == current ? palette.foreground : palette.mutedForeground)
                            if index < current, let summary = summaries[index] {
                                Text(verbatim: summary)
                                    .t3Font(size: 11)
                                    .foregroundStyle(palette.mutedForeground)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .allowsHitTesting(index < current && current < steps.count - 1)
                .accessibilityAddTraits(index == current ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }
}

private struct GitActionsDialogSpinner: View {
    @State private var turned = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitActionsDialogSpinner.body")
        LucideIcon(.loaderCircle, size: 14)
            .rotationEffect(.degrees(turned ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: turned)
            .onAppear { turned = true }
            .accessibilityHidden(true)
    }
}
