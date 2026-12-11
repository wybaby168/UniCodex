import AppKit
import Darwin
import SwiftUI

@MainActor
final class WorkbenchDelegate: NSObject, NSApplicationDelegate {
    weak var workbench: Workbench?
    private var agentServer: AgentSocketServer?
    private weak var preferencesMenuItem: NSMenuItem?
    private var preferencesMenuTitle = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        localizePreferencesMenu(using: .current)
        if !CommandLine.arguments.contains("--agent-launch") { NSApp.activate() }
    }

    func applicationDidUpdate(_ notification: Notification) {
        applyPreferencesMenuTitle()
    }

    func localizePreferencesMenu(using strings: UIStrings) {
        preferencesMenuTitle = strings.text("settings.title") + "…"
        applyPreferencesMenuTitle()
    }

    private func applyPreferencesMenuTitle() {
        guard !preferencesMenuTitle.isEmpty, let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        // Keep the Settings scene's own menu action and shortcut.
        if preferencesMenuItem?.menu !== appMenu {
            preferencesMenuItem = appMenu.items.first {
                $0.keyEquivalent == ","
                    && $0.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == .command
            }
        }
        if let item = preferencesMenuItem, item.title != preferencesMenuTitle {
            item.title = preferencesMenuTitle
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        agentServer?.stop()
        workbench?.close()
    }

    func startAgentServer(workbench: Workbench) {
        guard agentServer == nil else { return }
        do {
            agentServer = try AgentSocketServer { [weak workbench] name, arguments in
                guard let workbench else { throw AgentSocketError.unavailable }
                return try await workbench.callAgentTool(name, arguments: arguments)
            }
            workbench.agentServiceError = nil
        } catch {
            workbench.agentServiceError = UIStrings.current.text("mcp.start_failed", error.localizedDescription)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workbench else { return .terminateNow }
        let running = workbench.hasRunningWork
        let queued = workbench.hasQueuedMessages
        guard running || queued else { return .terminateNow }
        let strings = UIStrings.current
        let alert = NSAlert()
        alert.messageText = strings.text(running ? "window.busy" : "queue.quit_title")
        var details: [String] = []
        if running { details.append(strings.text("window.quit_detail")) }
        if queued { details.append(strings.text("queue.quit_detail")) }
        alert.informativeText = details.joined(separator: "\n")
        alert.addButton(withTitle: strings.text("window.keep_running"))
        alert.addButton(withTitle: strings.text(running ? "window.quit" : "queue.quit"))
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

#if !WORKBENCH_UI_FIXTURE
    @main
    @MainActor
    enum WorkbenchEntry {
        static func main() {
            switch Array(CommandLine.arguments.dropFirst()) {
            case ["--import-provider-keys"]:
                Task { exit(await ProviderKeyImport.run()) }
                RunLoop.main.run()
            case ["--restore-provider-keys"]: exit(ProviderKeyImport.restore())
            case ["--mcp"]: AgentMCPStdio().run()
            case ["--mcp-config"]: print(WorkbenchMCPConfiguration.json)
            default: WorkbenchApp.main()
            }
        }
    }

    @MainActor
    struct WorkbenchApp: App {
        @NSApplicationDelegateAdaptor(WorkbenchDelegate.self) private var delegate
        @State private var workbench: Workbench
        @State private var engineUpdate: CodexEngineUpdate
        @State private var appUpdate = UniCodexAppUpdate()
        @AppStorage(UIStrings.preference) private var language = UIStrings.system
        @AppStorage(PreferencesSelection.key) private var preferencesSelection = PreferencesSelection.providers
        private var strings: UIStrings { UIStrings(selection: language) }

        init() {
            signal(SIGPIPE, SIG_IGN)
            let paths = EnginePaths.local
            _workbench = State(initialValue: Workbench(paths: paths))
            _engineUpdate = State(initialValue: CodexEngineUpdate(paths: paths))
        }

        var body: some Scene {
            Window("UniCodex", id: "workbench") {
                WorkbenchWindow(workbench: workbench)
                    .environment(\.uiStrings, strings)
                    .environment(\.locale, strings.locale)
                    .onAppear {
                        delegate.workbench = workbench
                        workbench.connect()
                        delegate.startAgentServer(workbench: workbench)
                    }
                    .task { await engineUpdate.monitor() }
                    .task { await workbench.monitorModelCatalogs() }
                    .task { await appUpdate.check() }
            }
            .defaultSize(width: 1140, height: 760)
            .windowResizability(.contentMinSize)
            .windowToolbarStyle(.unified)
            .commands {
                ModelSearchCommands(title: strings.text("models.search_command"))
                CommandGroup(replacing: .newItem) {
                    Button(strings.text("common.new_chat")) { withoutSessionAnimation { workbench.newConversation() } }
                        .keyboardShortcut("n", modifiers: [.command])
                }
            }
            Settings {
                TabView(selection: $preferencesSelection) {
                    preferencesTab("settings.providers", systemImage: "point.3.connected.trianglepath.dotted") {
                        ProviderSettings(workbench: workbench)
                    }
                    preferencesTab("settings.appearance", systemImage: "paintpalette") {
                        AppearanceSettings()
                    }
                    preferencesTab("settings.updates", systemImage: "arrow.trianglehead.clockwise.rotate.90") {
                        UpdateSettings(appUpdate: appUpdate, engineUpdate: engineUpdate)
                    }
                    preferencesTab("settings.agent", systemImage: "terminal") {
                        AgentSettings(workbench: workbench)
                    }
                }
                .environment(\.uiStrings, strings)
                .environment(\.locale, strings.locale)
                .onChange(of: strings) { _, value in delegate.localizePreferencesMenu(using: value) }
            }
        }

        private func preferencesTab<Content: View>(
            _ key: String, systemImage: String,
            @ViewBuilder content: () -> Content
        ) -> some View {
            content()
                .frame(width: 734, height: 530, alignment: .topLeading)
                .navigationTitle(strings.text("settings.title"))
                .tabItem { Label(strings.text(key), systemImage: systemImage) }
                .tag(key)
        }
    }
#endif

struct AgentSettings: View {
    @Environment(\.uiStrings) private var strings
    let workbench: Workbench
    @State private var copied: String?

    var body: some View {
        Form {
            Section(strings.text("mcp.local")) {
                LabeledContent(strings.text("mcp.transport"), value: "stdio")
                LabeledContent(strings.text("mcp.name"), value: WorkbenchMCPConfiguration.name)
                if let error = workbench.agentServiceError {
                    Text(error).foregroundStyle(.orange)
                }
            }
            Section(strings.text("mcp.connect")) {
                Text(strings.text("mcp.instructions"))
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button(strings.text("mcp.copy_config")) {
                        copy(WorkbenchMCPConfiguration.json, notice: strings.text("mcp.config_copied"))
                    }
                    .buttonStyle(.borderedProminent)
                    Button(strings.text("mcp.copy_command")) {
                        copy(WorkbenchMCPConfiguration.codexCommand, notice: strings.text("mcp.command_copied"))
                    }
                }
                if let copied { Label(copied, systemImage: "checkmark").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }

    private func copy(_ value: String, notice: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) { copied = notice }
    }
}

struct UpdateSettings: View {
    @Environment(\.uiStrings) private var strings
    let appUpdate: UniCodexAppUpdate
    let engineUpdate: CodexEngineUpdate

    var body: some View {
        Form {
            Section("UniCodex") {
                LabeledContent(
                    strings.text("app_update.installed"),
                    value: appUpdate.version?.description ?? "—")
                HStack {
                    if appUpdate.working { ProgressView().controlSize(.small) }
                    Text(appUpdate.message(using: strings))
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(strings.text("engine.check")) { Task { await appUpdate.check() } }
                        .disabled(appUpdate.working)
                }
                HStack {
                    Link(
                        appUpdate.release == nil ? "GitHub Releases" : strings.text("app_update.notes"),
                        destination: appUpdate.release?.pageURL ?? UniCodexRelease.releasesPage)
                    if let download = appUpdate.release?.downloadURL {
                        Spacer()
                        Link(strings.text("app_update.download"), destination: download)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            Section(strings.text("engine.title")) {
                LabeledContent(
                    strings.text("engine.running_version"),
                    value: engineUpdate.activeVersion?.description ?? strings.text("engine.reading"))
                if let latest = engineUpdate.latestVersion {
                    LabeledContent(strings.text("engine.latest"), value: latest.description)
                }
                if let pending = engineUpdate.pendingVersion {
                    LabeledContent(strings.text("engine.on_restart"), value: pending.description)
                }
                if let checked = engineUpdate.lastChecked {
                    LabeledContent(strings.text("engine.last_checked")) {
                        Text(checked, format: .dateTime.month().day().hour().minute())
                    }
                }
                HStack {
                    if engineUpdate.working { ProgressView().controlSize(.small) }
                    Text(engineUpdate.status(using: strings))
                        .font(.callout)
                        .foregroundStyle(engineUpdate.failed ? .orange : .secondary)
                    Spacer()
                    Button(strings.text("engine.check")) { Task { await engineUpdate.check() } }
                        .disabled(engineUpdate.working)
                }
                Text(strings.text("engine.schedule"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

func withoutSessionAnimation(_ action: () -> Void) {
    var transaction = Transaction(animation: nil)
    transaction.disablesAnimations = true
    withTransaction(transaction, action)
}

struct WorkbenchWindow: View {
    let workbench: Workbench
    @State private var modelSearch: ModelSearchPresentation?
    @AppStorage(WorkbenchTheme.preference) private var theme = WorkbenchTheme.ocean

    var body: some View {
        NavigationSplitView {
            SessionSidebar(workbench: workbench)
                .navigationSplitViewColumnWidth(min: 205, ideal: 236, max: 320)
        } detail: {
            SessionPane(workbench: workbench, session: workbench.selected, modelSearch: $modelSearch)
        }
        .focusedSceneValue(
            \.openModelSearch,
            workbench.selected.isArchived || workbench.selected.isManaging
                ? nil
                : {
                    modelSearch = ModelSearchPresentation()
                }
        )
        .onChange(of: workbench.selected.id) { modelSearch = nil }
        .navigationSplitViewStyle(.balanced)
        .environment(\.workbenchTheme, theme)
        .tint(theme.accent)
        .frame(minWidth: 840, minHeight: 560)
    }
}

private struct SessionPane: View {
    @Environment(\.uiStrings) private var strings
    let workbench: Workbench
    @Bindable var session: WorkbenchSession
    @Binding var modelSearch: ModelSearchPresentation?
    @State private var composerFocusRequest = 0
    @State private var showingSessionInfo = false
    @State private var showingQueue = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.workbenchTheme) private var theme
    @Namespace private var bottomGlass

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerDock
                    .frame(maxWidth: 800)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
                    .padding(.bottom, 18)
                    .frame(maxWidth: .infinity)
            }
            .navigationTitle(workbench.folderName(for: session))
            .toolbar {
                ToolbarItemGroup {
                    modelPicker
                    reasoningPicker
                }
                if #available(macOS 26, *) {
                    ToolbarSpacer(.fixed)
                }
                ToolbarItem {
                    permissionPicker
                }
                ToolbarItem {
                    sessionInfo
                }
                ToolbarItem {
                    Button(
                        strings.text("session.choose_folder"), systemImage: "folder.badge.plus", action: selectFolder
                    )
                    .help(strings.text("session.choose_hint"))
                }
            }
            .onAppear { composerFocusRequest &+= 1 }
            .onChange(of: session.id) {
                showingSessionInfo = false
                showingQueue = false
            }
            .onChange(of: session.queuedMessages.isEmpty) {
                if session.queuedMessages.isEmpty { showingQueue = false }
            }
    }

    private var sessionInfo: some View {
        Button(strings.text("session.info"), systemImage: "info.circle") { showingSessionInfo.toggle() }
            .labelStyle(.iconOnly)
            .help(session.folder.path)
            .popover(isPresented: $showingSessionInfo, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(session.displayTitle(using: strings)).font(.headline).lineLimit(2)
                    Label(strings.text("session.directory"), systemImage: "folder").font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(verbatim: session.folder.path)
                        .font(.callout.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(strings.text("session.copy_path"), systemImage: "document.on.document") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(session.folder.path, forType: .string)
                    }
                    .controlSize(.small)
                }
                .frame(width: 330, alignment: .leading)
                .padding(16)
            }
    }

    private var canSelectRoute: Bool { !session.isArchived && !session.isManaging }

    private var modelPicker: some View {
        ChatModelPicker(workbench: workbench, session: session, search: $modelSearch)
    }

    private var reasoningPicker: some View {
        let level = workbench.reasoning(for: session)
        let choices = workbench.reasoningChoices(for: session)
        return Menu {
            Picker(
                strings.text("models.reasoning"),
                selection: Binding(
                    get: { level?.id ?? "" },
                    set: {
                        workbench.selectReasoning($0, in: session)
                    })
            ) {
                ForEach(choices) { Text($0.menuTitle).tag($0.id) }
            }.pickerStyle(.inline)
        } label: {
            Label(
                level?.id == "ultra" ? "Ultra" : level?.name ?? strings.text("common.default"),
                systemImage: "gauge.with.dots.needle.50percent"
            )
            .labelStyle(.titleAndIcon)
        }
        .disabled(!canSelectRoute || choices.isEmpty)
        .accessibilityLabel(strings.text("models.reasoning_detail", level?.name ?? strings.text("common.default")))
        .help(strings.text("models.reasoning_help"))
    }

    private var permissionPicker: some View {
        Menu {
            Picker(
                strings.text("permission.label"),
                selection: Binding(
                    get: { session.permissionMode },
                    set: {
                        workbench.selectPermissionMode($0, in: session)
                    })
            ) {
                ForEach(workbench.permissionModes) { mode in
                    if mode == .alwaysApprove {
                        Label(strings.text("permission.full"), systemImage: mode.symbol).tag(mode)
                    } else {
                        Label(mode.title, systemImage: mode.symbol).tag(mode)
                    }
                }
            }.pickerStyle(.inline)
            Divider()
            Text(session.permissionMode.description)
        } label: {
            Label(session.permissionMode.title, systemImage: session.permissionMode.symbol)
                .labelStyle(.titleAndIcon)
        }
        .disabled(
            !canSelectRoute || session.isLoading || workbench.connection != .ready || workbench.permissionModes.isEmpty
        )
        .accessibilityIdentifier("session-permission-mode")
        .accessibilityLabel(strings.text("permission.description", session.permissionMode.title))
        .help(session.permissionMode.description)
    }

    @ViewBuilder private var content: some View {
        if session.hasVisibleEntries {
            SessionTranscript(session: session).id(session.id)
        } else if session.isLoading || session.loadState == .unloaded {
            ProgressView(strings.text("session.loading")).controlSize(.small)
        } else if session.loadState == .failed {
            Button(strings.text("session.reload")) { workbench.openHistory(in: session) }
        } else {
            ContentUnavailableView {
                Label(strings.text("session.start"), systemImage: "terminal")
            } description: {
                Text(strings.text("session.empty_text"))
            } actions: {
                Button(strings.text("session.example_action")) {
                    session.draft = strings.text("session.example_prompt")
                    composerFocusRequest &+= 1
                }
            }
        }
    }

    // Follow the Landmarks sample: a shared container and identified system glass surfaces.
    @ViewBuilder private var composerDock: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 12) {
                VStack(spacing: 14) {
                    if session.awaitsInteraction {
                        interactionPrompt
                            .glassEffect(.regular, in: .rect(cornerRadius: 20))
                            .glassEffectID("interaction", in: bottomGlass)
                            .glassEffectTransition(.materialize)
                    }
                    composer
                        .glassEffect(.regular.tint(theme.glassTint), in: .rect(cornerRadius: 23))
                        .glassEffectID("composer", in: bottomGlass)
                }
            }
            .animation(reduceMotion ? nil : .default, value: session.awaitsInteraction)
        } else {
            VStack(spacing: 10) {
                if session.awaitsInteraction {
                    interactionPrompt
                    Divider()
                }
                composer
            }
            .background(.background)
        }
    }

    @ViewBuilder private var interactionPrompt: some View {
        if let input = session.inputRequests.first {
            UserInputPrompt(request: input, submitting: session.answeringInputIDs.contains(input.id)) {
                workbench.resolve(input, in: session, answers: $0)
            }
            .id("\(session.id)/\(input.id)")
        } else if let approval = session.approvals.first {
            approvalPrompt(approval)
        }
    }

    private func approvalPrompt(_ approval: Approval) -> some View {
        ApprovalPrompt(
            approval: approval, count: session.approvals.count,
            submitting: session.answeringApprovalIDs.contains(approval.id)
        ) { scope in
            workbench.resolve(approval, in: session, choosing: scope)
        }
        .id(approval.id)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let failure = session.error ?? workbench.connectionError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    Text(failure).font(.callout).textSelection(.enabled)
                    Spacer(minLength: 6)
                    Button(strings.text("session.dismiss"), systemImage: "xmark") {
                        if session.error != nil { session.error = nil } else { workbench.dismissConnectionError() }
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                .padding(.horizontal, 5)
            }
            if session.permissionUpdateID != nil {
                Label(strings.text("permission.applying"), systemImage: "shield")
                    .font(.caption).foregroundStyle(.secondary)
            } else if session.permissionSyncFailed {
                Label(strings.text("permission.live_failed", session.permissionMode.title), systemImage: "shield")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let running = session.runningPermissionMode, running != session.permissionMode {
                Label(
                    session.permissionMode == .alwaysApprove
                        ? strings.text("permission.live_auto")
                        : strings.text("permission.live_next", running.title, session.permissionMode.title),
                    systemImage: "shield"
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            if !workbench.providers.configured(workbench.profile(for: session)) {
                ProviderPreferencesButton(title: strings.text("provider.configure"), symbol: "key")
                    .buttonStyle(.link).font(.caption)
            } else if workbench.connection == .ready, !session.isActive, workbench.model(for: session) == nil {
                Label(strings.text("models.unavailable"), systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            } else if session.runningRoute.map({ $0 != session.route }) == true
                || workbench.routeWillContinueHistory(in: session)
            {
                Label(
                    strings.text("session.next_provider", workbench.profile(for: session).name),
                    systemImage: "arrow.triangle.branch"
                )
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if session.contextLimited {
                Label(strings.text("session.limited_context"), systemImage: "text.alignleft")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let goal = session.goal, session.isRunningGoal || workbench.collaborationMode(for: session) == .goal {
                goalSummary(goal)
            }
            if let next = session.queuedMessages.first {
                messageQueue(next)
            }
            if !session.attachments.isEmpty {
                ComposerAttachmentsView(items: session.attachments) { item in
                    session.attachments.removeAll { $0.id == item.id }
                }
                if session.attachments.contains(where: { $0.kind == .image }),
                    workbench.model(for: session)?.supportsImages == false
                {
                    Label(strings.text("context.image_requires_vision"), systemImage: "photo.badge.exclamationmark")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ComposerEditor(
                session: session, focusRequest: composerFocusRequest, label: strings.text("session.task"),
                attach: addContext, submit: { workbench.submitComposer(in: session) }
            )
            .id(session.id)
            .frame(height: 62)
            .overlay(alignment: .topLeading) {
                if session.draft.isEmpty {
                    Text(composerPlaceholder)
                        .font(TranscriptTypography.font()).foregroundStyle(.secondary)
                        .padding(.leading, 5).padding(.top, 1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            HStack(spacing: 8) {
                Button(action: chooseContext) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 22, height: 22)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .help(strings.text("context.add"))
                .accessibilityLabel(strings.text("context.add"))
                .accessibilityIdentifier("add-context-attachment")
                .disabled(session.isArchived || session.isManaging)
                if session.attachmentImportsPending > 0 {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(strings.text("context.importing"))
                }
                if workbench.collaborationModes.count > 1 {
                    collaborationPicker
                }
                if workbench.collaborationMode(for: session) == .goal && !session.isActive {
                    GoalBudgetControl(workbench: workbench, session: session)
                        .id(session.id)
                }
                if !reduceMotion && (session.showsWorkProgress || session.isLoading) {
                    ProgressView().controlSize(.small)
                }
                let status = session.status(using: strings)
                Text(status.isEmpty ? strings.text(workbench.connectionStatus) : status)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if session.isActive {
                    Button(
                        strings.text(session.isRunningGoal ? "goal.pause" : "common.stop"),
                        systemImage: session.isRunningGoal ? "pause.fill" : "stop.fill"
                    ) { workbench.interrupt(in: session) }
                    .buttonStyle(.bordered)
                    .disabled(!workbench.canStop(in: session) || session.changingGoal)
                    .accessibilityIdentifier(session.isRunningGoal ? "goal-pause" : "turn-stop")
                    .help(strings.text("session.stop_help"))
                    sendButton
                } else {
                    if session.interruptedModeID != nil {
                        Button(strings.text("session.continue"), systemImage: "play.fill") {
                            workbench.continueTurn(in: session)
                        }
                        .buttonStyle(.bordered)
                        .fixedSize()
                        .disabled(!workbench.canContinueTurn(in: session))
                        .accessibilityIdentifier("turn-continue")
                        .help(strings.text("session.continue_help"))
                    }
                    if session.draft.isEmpty && session.attachments.isEmpty && workbench.canImplementPlan(in: session) {
                        Button(strings.text("mode.implement"), systemImage: "arrow.right") {
                            workbench.implementPlan(in: session)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.actionTint)
                    } else {
                        sendButton
                    }
                }
            }
            .controlSize(.regular)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 15)
    }

    private func messageQueue(_ next: QueuedMessage) -> some View {
        HStack(spacing: 8) {
            Button(
                strings.text(session.queuePaused ? "queue.paused" : "queue.waiting", session.queuedMessages.count),
                systemImage: session.queuePaused ? "pause.circle" : "clock"
            ) { showingQueue.toggle() }
            .font(.caption.weight(.medium))
            .buttonStyle(.borderless)
            .fixedSize()
            .accessibilityIdentifier("queue-show")
            .popover(isPresented: $showingQueue, arrowEdge: .top) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(session.queuedMessages) { message in
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    if !message.text.isEmpty {
                                        Text(verbatim: message.text)
                                            .font(.callout).lineLimit(3)
                                    }
                                    if !message.attachments.isEmpty {
                                        Label {
                                            Text(verbatim: message.attachments.map(\.name).joined(separator: " · "))
                                        } icon: {
                                            Image(systemName: "paperclip")
                                        }
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 0)
                                Button(strings.text("queue.remove"), systemImage: "xmark.circle") {
                                    workbench.removeQueuedMessage(message.id, in: session)
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .help(strings.text("queue.remove"))
                                .disabled(session.submittingQueuedMessageID == message.id)
                            }
                        }
                    }
                    .padding(12)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: 300)
                .frame(maxHeight: 240)
            }
            Text(verbatim: next.preview)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if session.queuePaused && !session.isActive {
                Button(strings.text("queue.resume"), systemImage: "play.fill") {
                    workbench.sendQueuedMessage(in: session)
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.borderless)
                .fixedSize()
                .disabled(!workbench.canSendQueuedMessage(in: session))
                .accessibilityIdentifier("queue-resume")
            }
        }
    }

    private var sendButton: some View {
        let queueing = session.isActive
        let startsGoal = workbench.collaborationMode(for: session) == .goal
        let title = strings.text(queueing ? "queue.add" : (startsGoal ? "goal.start" : "common.send"))
        let symbol = queueing ? "clock" : (startsGoal ? "scope" : "arrow.up")
        return Button {
            workbench.submitComposer(in: session)
        } label: {
            HStack(spacing: 8) {
                Label(title, systemImage: symbol)
                Text(verbatim: "⌘↩︎")
                    .font(.caption.weight(.medium))
                    .opacity(0.8)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(theme.actionTint)
        .fixedSize()
        .keyboardShortcut(.return, modifiers: [.command])
        .disabled(queueing ? !workbench.canQueueMessage(in: session) : !workbench.canSend(in: session))
        .accessibilityLabel(title)
        .accessibilityIdentifier(queueing ? "turn-queue" : (startsGoal ? "goal-start" : "turn-send"))
    }

    private var composerPlaceholder: String {
        if session.isActive { return strings.text("session.next_task") }
        if workbench.collaborationMode(for: session) == .goal {
            return strings.text(
                session.goal.map { $0.status != .complete } == true ? "goal.continue_hint" : "goal.prompt")
        }
        return strings.text(workbench.collaborationMode(for: session).isPlan ? "mode.plan_prompt" : "session.prompt")
    }

    private func goalSummary(_ goal: ThreadGoal) -> some View {
        HStack(spacing: 8) {
            Image(systemName: goal.status == .complete ? "checkmark.circle" : "scope")
                .foregroundStyle(theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(strings.text("goal." + goal.status.rawValue)).font(.caption.weight(.semibold))
                    if let budget = goal.tokenBudget {
                        Text(strings.text("goal.budget_usage", goal.tokensUsed.formatted(), budget.formatted()))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Text(goal.objective).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                    .help(goal.objective).textSelection(.enabled)
            }
            Spacer(minLength: 4)
            if !session.isActive && goal.status != .complete {
                Button(strings.text("goal.resume"), systemImage: "play.fill") { workbench.resumeGoal(in: session) }
                    .disabled(!workbench.canResumeGoal(in: session))
                    .accessibilityIdentifier("goal-resume")
            }
            if !session.isActive {
                Button(strings.text("goal.clear"), systemImage: "xmark.circle") { workbench.clearGoal(in: session) }
                    .labelStyle(.iconOnly).help(strings.text("goal.clear"))
                    .accessibilityIdentifier("goal-clear")
            }
        }
        .controlSize(.small).buttonStyle(.borderless)
        .disabled(session.changingGoal)
        .accessibilityIdentifier("thread-goal")
    }

    private var collaborationPicker: some View {
        let mode = workbench.collaborationMode(for: session)
        let title = mode.title(using: strings)
        let changesNextTurn = session.runningCollaborationModeID.map { $0 != mode.id } == true
        return Menu {
            Picker(
                strings.text("mode.label"),
                selection: Binding(
                    get: { mode.id },
                    set: { workbench.selectCollaborationMode($0, in: session) }
                )
            ) {
                ForEach(workbench.collaborationModes) { candidate in
                    Label(candidate.title(using: strings), systemImage: candidate.symbol).tag(candidate.id)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(title, systemImage: mode.symbol)
                .font(.callout.weight(.medium))
                .foregroundStyle(mode == .standard ? .primary : theme.accent)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!canSelectRoute)
        .accessibilityIdentifier("collaboration-mode")
        .accessibilityLabel(strings.text("mode.label"))
        .accessibilityValue(title)
        .help(changesNextTurn ? strings.text("mode.next", title) : strings.text("mode.help"))
    }

    private func chooseContext() {
        let panel = NSOpenPanel()
        panel.title = strings.text("context.add")
        panel.prompt = strings.text("common.select")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = session.folder
        let finished: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK else { return }
            addContext(panel.urls.map(ComposerSource.file))
            if workbench.selected === session { composerFocusRequest &+= 1 }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finished)
        } else {
            panel.begin(completionHandler: finished)
        }
    }

    private func addContext(_ sources: [ComposerSource]) {
        let target = session
        guard !target.isArchived, !target.isManaging, !sources.isEmpty else { return }
        let limit = ContextAttachment.maximumCount
        let limitMessage = strings.text("context.limit", limit)
        let clipboardName = strings.text("context.clipboard_image")
        let existing = Set(target.attachments.map(\.id))
        guard existing.count < limit else {
            target.error = limitMessage
            return
        }
        target.attachmentImportsPending += 1
        Task { @MainActor in
            defer { target.attachmentImportsPending -= 1 }
            let (items, problem) = await Task.detached(priority: .userInitiated) {
                var seen = existing
                var items: [ContextAttachment] = []
                var problem: String?
                for source in sources {
                    guard seen.count < limit else {
                        problem = limitMessage
                        break
                    }
                    do {
                        let item: ContextAttachment
                        switch source {
                        case .file(let url): item = try .file(url)
                        case .image(let data): item = try .clipboardImage(data, name: clipboardName)
                        }
                        if seen.insert(item.id).inserted { items.append(item) }
                    } catch {
                        if problem == nil { problem = error.localizedDescription }
                    }
                }
                return (items, problem)
            }.value
            guard !target.isArchived, workbench.sessions.contains(where: { $0 === target }) else { return }
            var seen = Set(target.attachments.map(\.id))
            let new = items.filter { seen.insert($0.id).inserted }
            let capacity = max(0, limit - target.attachments.count)
            target.attachments.append(contentsOf: new.prefix(capacity))
            if let problem { target.error = problem }
            if new.count > capacity { target.error = limitMessage }
        }
    }

    private func selectFolder() {
        let panel = NSOpenPanel()
        panel.title = strings.text("session.select_folder")
        panel.prompt = strings.text("common.select")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = session.folder
        let finished: (NSApplication.ModalResponse) -> Void = { result in
            if result == .OK, let location = panel.url {
                withoutSessionAnimation { workbench.changeFolder(location, in: session) }
                composerFocusRequest &+= 1
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finished)
        } else {
            panel.begin(completionHandler: finished)
        }
    }
}

private struct ApprovalPrompt: View {
    @Environment(\.uiStrings) private var strings
    let approval: Approval
    let count: Int
    let submitting: Bool
    let choose: (ApprovalOption.Scope) -> Void
    @State private var ruleToConfirm: ApprovalOption?
    @Environment(\.workbenchTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(strings.text(approval.title), systemImage: "lock.shield")
                    .font(.callout.weight(.semibold))
                Spacer()
                if count > 1 {
                    Text(strings.text("approval.pending", count)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if !approval.reason.isEmpty {
                Text(approval.reason).font(.callout).lineLimit(3).textSelection(.enabled)
            }
            if !approval.detail.isEmpty {
                DisclosureGroup {
                    LogExcerpt(text: approval.detail, lines: LogLayout.visibleLines(in: approval.detail, limit: 7))
                } label: {
                    Text(
                        approval.detail.split(whereSeparator: \.isNewline).first.map(String.init)
                            ?? strings.text("approval.details")
                    )
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityIdentifier("approval-details")
            }
            HStack(spacing: 8) {
                if submitting {
                    ProgressView().controlSize(.small)
                    Text(strings.text("approval.submitting")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let decline = option(.decline) {
                    Button(strings.text(decline.title), role: .cancel) { choose(.decline) }
                }
                if let rule = option(.rule) {
                    Button(strings.text("approval.always")) { ruleToConfirm = rule }
                        .help(strings.text(rule.title))
                }
                if let session = option(.session) {
                    Button(strings.text(session.title)) { choose(.session) }
                }
                if let once = option(.once) {
                    Button(strings.text(once.title)) { choose(.once) }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.actionTint)
                }
            }
            .controlSize(.regular)
            .disabled(submitting)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 12)
        .alert(
            strings.text(ruleToConfirm?.title ?? "approval.rule_title"),
            isPresented: Binding(
                get: { ruleToConfirm != nil }, set: { if !$0 { ruleToConfirm = nil } }
            ), presenting: ruleToConfirm
        ) { option in
            Button(strings.text("common.cancel"), role: .cancel) {}
            Button(strings.text("approval.save")) { choose(option.scope) }
        } message: { option in
            Text(strings.text("approval.rule_text", option.ruleDescription.map { "\n\n" + $0 } ?? ""))
        }
    }

    private func option(_ scope: ApprovalOption.Scope) -> ApprovalOption? {
        approval.options.first { $0.scope == scope }
    }
}
