import Carbon.HIToolbox
import SwiftUI

/// The context strip's branch trigger (ComposerControl size xs): 24pt, 7pt padding, 12pt, accent fill on hover.
struct ThreadBranchButton: View {
    let branch: String?
    var label: String?
    var fallback = String(localized: "Detached HEAD")
    var identifier = "git-branch"
    let open: () -> Void
    let copy: (String) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadBranchButton.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let title = label ?? branch ?? fallback
        Button(action: open) {
            HStack(spacing: 6) {
                LucideIcon(.gitBranch, size: 12)
                Text(verbatim: title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 240, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .t3Font(size: 12)
        }
        .buttonStyle(T3ChipButtonStyle(height: 24, horizontalPadding: 7,
                                       foreground: palette.isDark ? palette.mutedForeground : palette.foreground.opacity(0.7)))
        .accessibilityLabel(Text("Branch: \(title)"))
        .accessibilityIdentifier(identifier)
        .contextMenu {
            if let branch {
                Button("Copy branch name") { copy(branch) }
                    .accessibilityIdentifier("git-copy-branch")
            }
        }
    }
}

/// T3 Code's BranchPicker as popover content: a search field, up to 224pt of 28pt ref rows with one badge each,
/// a `Create new ref "…"` row for a typed name that is not listed, and the Start from remote switch when the
/// picker chooses a new worktree's base.
struct BranchPickerView: View {
    let scope: WorkspaceModel.BranchPickerScope
    @ObservedObject var model: WorkspaceModel
    let pasteboard: NSPasteboard
    /// Told while a branch change runs, so the presenter keeps the picker open until it ends.
    var applyingChanged: (Bool) -> Void = { _ in }
    let finish: () -> Void

    @State private var choices: GitBranchChoices?
    @State private var query = ""
    @State private var highlighted: Item?
    @State private var applying = false
    @State private var loading = true
    @State private var failure: String?
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private enum Item: Hashable {
        case ref(String)
        case create
    }

    private static let rowHeight: CGFloat = 28
    private static let listMaxHeight: CGFloat = 224
    private static let listVerticalPadding: CGFloat = 12
    /// Git rejects these; T3 Code's sanitizeNewRefName turns each run into a dash (no-break spaces stay).
    private static let refWhitespace = CharacterSet(charactersIn: " \t\n\r\u{0B}\u{0C}")

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    private var pendingBase: String? {
        if case let .newWorktree(_, base) = scope.location { return base }
        return nil
    }

    private var shownBranch: String? {
        pendingBase.map(GitBranchRef.displayName) ?? choices?.current
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var newRefName: String {
        trimmedQuery.components(separatedBy: Self.refWhitespace).filter { !$0.isEmpty }.joined(separator: "-")
    }

    private var refs: [GitBranchRef] {
        let term = trimmedQuery
        let sanitized = newRefName
        return (choices?.refs ?? []).filter {
            term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) || $0.name.localizedCaseInsensitiveContains(sanitized)
        }
    }

    /// A worktree's base must already exist, so only a checkout offers to create a ref.
    private var offersCreate: Bool {
        pendingBase == nil && !newRefName.isEmpty && choices?.refs.contains { $0.name == newRefName } == false
    }

    private var items: [Item] {
        refs.map { .ref($0.id) } + (offersCreate ? [.create] : [])
    }

    private var selectedItem: Item? {
        let items = items
        return highlighted.flatMap { items.contains($0) ? $0 : nil } ?? items.first
    }

    private var canChange: Bool {
        !loading && !applying && choices != nil && model.branchChangeBlocked == nil
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BranchPickerView.body")
        VStack(alignment: .leading, spacing: 0) {
            searchField
            list
            if pendingBase != nil { startFromRemote }
            if let reason = model.branchChangeBlocked, !applying {
                status(reason, color: palette.mutedForeground)
                    .accessibilityIdentifier("git-branch-blocked")
            }
            if let failure {
                status(failure, color: palette.destructiveForeground)
                    .accessibilityIdentifier("git-branch-error")
            }
        }
        .frame(width: 320)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Branch picker")
        .accessibilityIdentifier("git-branch-picker")
        .interactiveDismissDisabled(applying)
        .onChange(of: applying) { _, applying in applyingChanged(applying) }
        .onDisappear { applyingChanged(false) }
        .defaultFocus($searchFocused, true)
        .task { await loadBranches() }
        .background {
            WindowKeyMonitor(includesPopoverFieldEditor: true) { event, window in handleKey(event, in: window) }
        }
    }

    private var searchField: some View {
        let _ = DiagnosticActivity.shared.count("BranchPickerView.searchField")
        return HStack(spacing: 4) {
            LucideIcon(.search, size: 16)
                .foregroundStyle(palette.mutedForeground.opacity(0.55))
            TextField("Search refs...", text: $query)
                .textFieldStyle(.plain)
                .t3Font(size: 14)
                .focused($searchFocused)
                .onAppear { searchFocused = true }
                .onChange(of: query) { highlighted = nil }
                .accessibilityIdentifier("git-branch-search")
            if applying { ProgressView().controlSize(.mini) }
        }
        .frame(height: 26)
        .padding(.bottom, 6)
        .overlay(alignment: .bottom) {
            Rectangle().fill(searchFocused ? palette.ring : palette.border.opacity(0.7)).frame(height: 1)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    @ViewBuilder
    private var list: some View {
        let _ = DiagnosticActivity.shared.count("BranchPickerView.list")
        let items = items
        if loading {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 64)
        } else if items.isEmpty {
            Text("No refs found.")
                .t3Font(size: 14)
                .foregroundStyle(palette.mutedForeground)
                .frame(maxWidth: .infinity)
                .padding(8)
                .accessibilityIdentifier("git-branch-empty")
        } else {
            let contentHeight = CGFloat(items.count) * Self.rowHeight + Self.listVerticalPadding * 2
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items, id: \.self) { item in
                            row(item).id(item)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, Self.listVerticalPadding)
                }
                .scrollIndicators(contentHeight > Self.listMaxHeight ? .automatic : .never)
                .frame(height: min(Self.listMaxHeight, contentHeight))
                .onChange(of: selectedItem) { _, item in
                    if contentHeight > Self.listMaxHeight, let item { reader.scrollTo(item) }
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ item: Item) -> some View {
        let _ = DiagnosticActivity.shared.count("BranchPickerView.row")
        switch item {
        case .create:
            rowButton(item, isCurrent: false) {
                Text("Create new ref \"\(newRefName)\"")
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("git-branch-create")
        case .ref(let id):
            if let ref = choices?.refs.first(where: { $0.id == id }) {
                let badge = badge(for: ref)
                rowButton(item, isCurrent: isCurrent(ref)) {
                    HStack(spacing: 8) {
                        Text(verbatim: ref.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let badge {
                            Text(badge)
                                .t3Font(size: 10)
                                .foregroundStyle(palette.mutedForeground.opacity(0.45))
                        }
                    }
                }
                .accessibilityLabel(Text(verbatim: ([ref.name] + (badge.map { [$0] } ?? [])).joined(separator: ", ")))
                .accessibilityIdentifier("git-branch-ref-\(ref.id)")
                .contextMenu {
                    Button("Copy branch name") { copy(ref.name) }
                        .accessibilityIdentifier("git-copy-ref-\(ref.id)")
                }
            }
        }
    }

    private func rowButton<Label: View>(_ item: Item, isCurrent: Bool, @ViewBuilder label: () -> Label) -> some View {
        let _ = DiagnosticActivity.shared.count("BranchPickerView.rowButton")
        let highlighted = item == selectedItem
        return Button {
            select(item)
        } label: {
            label()
                .t3Font(size: 14)
                .foregroundStyle(palette.foreground)
                .padding(.horizontal, 8)
                .frame(minHeight: Self.rowHeight)
                .background(highlighted ? palette.itemHighlight : isCurrent ? palette.itemSelected : .clear,
                            in: RoundedRectangle(cornerRadius: 4))
                .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .disabled(!canChange)
        .opacity(canChange ? 1 : 0.64)
        .onHover { if $0 && canChange { self.highlighted = item } }
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }

    /// The ref the thread is on: the pending base for a new worktree, otherwise the checked-out branch.
    private func isCurrent(_ ref: GitBranchRef) -> Bool {
        if let pendingBase { return ref.id == pendingBase || ref.name == pendingBase }
        return !ref.isRemote && ref.name == choices?.current
    }

    /// At most one lowercase badge, in T3 Code's order: current, worktree, remote, default.
    private func badge(for ref: GitBranchRef) -> String? {
        if !ref.isRemote && ref.name == choices?.current { return String(localized: "current") }
        if !ref.isRemote && choices?.linkedBranches.contains(ref.name) == true { return String(localized: "worktree") }
        if ref.isRemote { return String(localized: "remote") }
        if ref.isDefault { return String(localized: "default") }
        return nil
    }

    private var startFromRemote: some View {
        let _ = DiagnosticActivity.shared.count("BranchPickerView.startFromRemote")
        let isOn = Binding(
            get: { model.conversation?.worktreeStartsFromRemote == true },
            set: updateStartFromRemote
        )
        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                LucideIcon(.refreshCw, size: 12)
                Text("Start from remote").lineLimit(1)
            }
            .t3Font(size: 12, weight: .medium)
            .foregroundStyle(palette.mutedForeground)
            Spacer(minLength: 0)
            Toggle("", isOn: isOn)
                .toggleStyle(T3SwitchStyle(small: true))
                .labelsHidden()
                .accessibilityLabel("Start worktree from remote")
                .accessibilityIdentifier("git-start-from-remote")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { if canChange { isOn.wrappedValue.toggle() } }
        .overlay(alignment: .top) { Rectangle().fill(palette.border.opacity(0.6)).frame(height: 1) }
        .help("Uses the latest commit of the base branch’s tracked remote branch, even if its name differs. Otherwise uses the same-named branch on origin. Uses your local branch if that remote branch is missing.")
        .disabled(!canChange)
    }

    private func status(_ text: String, color: Color) -> some View {
        let _ = DiagnosticActivity.shared.count("BranchPickerView.status")
        return Text(verbatim: text)
            .t3Font(size: 12, weight: .medium)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }

    static func copyBranch(_ branch: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(branch, forType: .string)
    }

    private func copy(_ branch: String) {
        if !Self.copyBranch(branch, to: pasteboard) {
            model.toasts.add(.error, title: String(localized: "Failed to copy branch name"),
                             description: String(localized: "Failed to copy branch name to the clipboard."))
        }
    }

    private func select(_ item: Item) {
        switch item {
        case .ref(let id): apply(.existing(id))
        case .create: apply(.create(name: newRefName, base: "HEAD"))
        }
    }

    private func apply(_ choice: WorkspaceModel.BranchChoice) {
        guard canChange else { return }
        applying = true
        failure = nil
        Task {
            defer { applying = false }
            do {
                try await model.changeThreadBranch(choice, in: scope)
                finish()
            } catch {
                let title = switch choice {
                case .existing: String(localized: "Failed to switch ref.")
                case .create: String(localized: "Failed to create and switch ref.")
                }
                model.toasts.error(title, error)
                await loadBranches()
            }
        }
    }

    private func updateStartFromRemote(_ enabled: Bool) {
        do {
            try model.updateWorktreeStartsFromRemote(enabled, in: scope)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func loadBranches() async {
        defer { loading = false }
        do {
            let refreshed = try await GitWorkspace(path: scope.directory).branchChoices()
            guard !Task.isCancelled else { return }
            choices = refreshed
        } catch {
            guard !Task.isCancelled else { return }
            if failure == nil { failure = error.localizedDescription }
        }
    }

    private func handleKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let editor = window.firstResponder as? NSTextView
        if modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "c",
           !applying, let shownBranch, editor?.hasMarkedText() != true {
            if !event.isARepeat { copy(shownBranch) }
            return true
        }
        guard modifiers.isEmpty, editor?.hasMarkedText() != true else { return false }
        let code = Int(event.keyCode)
        switch code {
        case kVK_Escape:
            guard !applying, !event.isARepeat else { return true }
            finish()
        case kVK_UpArrow, kVK_DownArrow:
            guard editor?.isFieldEditor == true else { return false }
            let items = items
            if let selectedItem, let index = items.firstIndex(of: selectedItem) {
                let delta = code == kVK_DownArrow ? 1 : -1
                highlighted = items[(index + delta + items.count) % items.count]
            }
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard editor?.isFieldEditor == true else { return false }
            guard !event.isARepeat else { return true }
            if let selectedItem { select(selectedItem) }
        default:
            return false
        }
        return true
    }
}
