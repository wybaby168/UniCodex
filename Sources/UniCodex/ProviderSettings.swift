import SwiftUI

private enum ProviderSetupChoice: Hashable {
    case provider(ProviderKind)
    case cloud(HostedAPI)
}

struct ProviderSettings: View {
    @Environment(\.uiStrings) private var strings
    let workbench: Workbench
    @AppStorage(WorkbenchTheme.preference) private var theme = WorkbenchTheme.ocean
    @State private var editing: ProviderProfile
    @State private var modelIDsText: String
    @State private var key = ""
    @State private var catalogChecked = false
    @State private var result: String?
    @State private var failed = false
    @State private var saving = false
    @State private var browsingProviders = false
    @State private var confirmingClear = false

    init(workbench: Workbench) {
        self.workbench = workbench
        let profile = workbench.providers.profile(workbench.providers.defaultProfileID) ?? .original
        _editing = State(initialValue: profile)
        _modelIDsText = State(initialValue: profile.customModels.joined(separator: ", "))
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Text(strings.text("provider.heading")).font(.headline)
                    Spacer()
                    Button {
                        browsingProviders.toggle()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(strings.text("provider.add"))
                    .accessibilityIdentifier("provider-add")
                    .popover(isPresented: $browsingProviders, arrowEdge: .trailing) {
                        ProviderBrowser(groups: providerGroups, prompt: strings.text("provider.search")) { kind in
                            add(kind)
                            browsingProviders = false
                        }
                    }
                    .help(strings.text("provider.add_help"))
                }
                .padding(.horizontal, 16).padding(.vertical, 14)

                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(workbench.providers.profiles) { profile in
                            profileButton(profile)
                        }
                        if workbench.providers.profile(editing.id) == nil { profileButton(editing) }
                    }
                    .padding(.horizontal, 10)
                }
            }
            .frame(width: 212)
            Divider()
            Form {
                Section {
                    Label {
                        Text(editing.hostedService?.title ?? editing.kind.title)
                    } icon: {
                        ProviderMark(kind: editing.kind, hosted: editing.hostedService, size: 20)
                    }
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(theme.accent)
                    TextField(strings.text("provider.profile_name"), text: $editing.name)
                    if editing.kind == .openRouter {
                        Text(strings.text("provider.free_route")).font(.caption).foregroundStyle(.secondary)
                    }
                    if editing.kind.hasRegions {
                        Picker(
                            strings.text("provider.region"),
                            selection: Binding(
                                get: { editing.region },
                                set: {
                                    editing.region = $0
                                    editing.updateCatalog(nil)
                                    catalogChecked = false
                                })
                        ) {
                            ForEach(ProviderProfile.Region.allCases) { region in
                                Text(region.title).tag(region)
                            }
                        }
                    }
                    if editing.kind == .compatible {
                        Picker(
                            strings.text("provider.protocol"),
                            selection: Binding(
                                get: { editing.customWireAPI ?? .responses }, set: { editing.customWireAPI = $0 }
                            )
                        ) {
                            Text("Responses").tag(ProviderWireAPI.responses)
                            Text("Chat Completions").tag(ProviderWireAPI.chatCompletions)
                        }
                        TextField(
                            "HTTPS Base URL", text: $editing.customURL,
                            prompt: Text(verbatim: editing.hostedService?.example ?? "https://api.example.com/v1"))
                        if let hosted = editing.hostedService {
                            Text(strings.text("provider.hosted_" + hosted.rawValue)).font(.caption).foregroundStyle(
                                .secondary)
                        } else {
                            Text(
                                strings.text(
                                    editing.customWireAPI == .chatCompletions
                                        ? "provider.chat_hint" : "provider.responses_hint")
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        LabeledContent(strings.text("provider.endpoint")) {
                            Text(editing.endpoint).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    if editing.kind.allowsCustomModels {
                        TextField(
                            strings.text("provider.model_ids"), text: customModels,
                            prompt: Text(strings.text("provider.model_separator")))
                    }
                }

                Section("API Key") {
                    if editing.isOriginal {
                        LabeledContent(
                            strings.text("provider.original_key"),
                            value: configured ? strings.text("provider.loaded") : strings.text("provider.not_loaded"))
                    } else {
                        SecureField(
                            configured ? strings.text("provider.keep_key") : strings.text("provider.enter_key"),
                            text: $key
                        )
                        .accessibilityLabel("API Key")
                        Text(strings.text("provider.keychain")).font(.caption).foregroundStyle(.secondary)
                        if configured {
                            Button(strings.text("keychain.restore")) { Task { await restoreKey() } }
                                .controlSize(.small)
                        }
                    }
                }

                Section(strings.text("provider.models")) {
                    let live = previewProfile
                    let available = workbench.models(for: live)
                    Button(strings.text("provider.refresh_models"), systemImage: "arrow.clockwise") {
                        Task { await refreshModels() }
                    }
                    .disabled(key.isEmpty && !configured)
                    if let date = live.catalogUpdatedAt {
                        LabeledContent(strings.text("provider.catalog_updated")) {
                            Text(date, format: .dateTime.month().day().hour().minute())
                        }
                    }
                    if !editing.isOriginal && !available.isEmpty {
                        Picker(strings.text("provider.default_model"), selection: modelSelection(available: available))
                        {
                            ForEach(available) { model in Text(model.name).tag(model.id) }
                        }
                    }
                    HStack(spacing: 8) {
                        Button(strings.text("provider.new_default")) { workbench.providers.setDefault(editing.id) }
                            .disabled(!savedAndConfigured || workbench.providers.defaultProfileID == editing.id)
                        Button(strings.text("provider.use_today")) {
                            workbench.useProfile(editing.id, in: workbench.selected)
                        }
                        .disabled(!savedAndConfigured || available.isEmpty)
                    }
                    Text(strings.text("provider.applies_next")).font(.caption).foregroundStyle(.secondary)
                }

                Section {
                    if let result {
                        Label(result, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                            .font(.callout).foregroundStyle(failed ? .orange : .secondary)
                    }
                    HStack {
                        if !editing.isOriginal && configured {
                            Button(strings.text("provider.remove_key"), role: .destructive) { confirmingClear = true }
                        }
                        Spacer()
                        if saving {
                            ProgressView().controlSize(.small).accessibilityLabel(strings.text("provider.verify"))
                        }
                        Button(strings.text("provider.save")) { Task { await save() } }
                            .buttonStyle(.borderedProminent)
                            .tint(theme.actionTint)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .task { await workbench.refreshModelCatalogs() }
        .onChange(of: key) { catalogChecked = false }
        .onChange(of: editing.endpoint) { catalogChecked = false }
        .onChange(of: editing.id) {
            catalogChecked = false
            modelIDsText = editing.customModels.joined(separator: ", ")
        }
        .disabled(saving)
        .confirmationDialog(
            strings.text("provider.remove_question"), isPresented: $confirmingClear, titleVisibility: .visible
        ) {
            Button(strings.text("provider.remove_key"), role: .destructive) { clearKey() }
        } message: {
            Text(strings.text("provider.remove_details"))
        }
    }

    private var providerGroups: [ProviderChoiceGroup<ProviderSetupChoice>] {
        let sections = Dictionary(grouping: ProviderKind.allCases) { kind in
            switch kind {
            case .openRouter: "provider.group_gateway"
            case .compatible: "provider.group_custom"
            default: "provider.group_direct"
            }
        }
        return ["provider.group_gateway", "provider.group_direct", "provider.group_cloud", "provider.group_custom"]
            .compactMap { section in
                if section == "provider.group_cloud" {
                    let entries = HostedAPI.allCases.map {
                        ProviderChoice(
                            id: ProviderSetupChoice.cloud($0), title: $0.title, kind: .compatible, hosted: $0)
                    }
                    return ProviderChoiceGroup(title: strings.text(section), entries: entries, id: section)
                }
                guard let kinds = sections[section] else { return nil }
                let entries = kinds.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }.map {
                    ProviderChoice(id: ProviderSetupChoice.provider($0), title: $0.title, kind: $0)
                }
                return ProviderChoiceGroup(title: strings.text(section), entries: entries, id: section)
            }
    }

    private var configured: Bool {
        workbench.providers.profile(editing.id).map(workbench.providers.configured) ?? false
    }
    private var savedAndConfigured: Bool {
        configured && workbench.providers.profile(editing.id) == editing && key.isEmpty
    }

    private var customModels: Binding<String> {
        Binding(
            get: { modelIDsText },
            set: {
                modelIDsText = $0
                editing.customModels = $0.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            })
    }

    private func modelSelection(available: [ModelChoice]) -> Binding<String> {
        Binding(
            get: {
                available.contains { $0.id == editing.defaultModel }
                    ? editing.defaultModel : (available.first?.id ?? "")
            }, set: { editing.defaultModel = $0 })
    }

    private func profileButton(_ profile: ProviderProfile) -> some View {
        Button {
            editing = profile
            modelIDsText = profile.customModels.joined(separator: ", ")
            key = ""
            result = nil
        } label: {
            HStack(spacing: 9) {
                ProviderMark(kind: profile.kind, hosted: profile.hostedService, size: 17)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.name).font(.callout.weight(profile.id == editing.id ? .semibold : .medium)).lineLimit(
                        1)
                    Text(
                        workbench.providers.configured(profile)
                            ? strings.text("provider.configured") : strings.text("provider.not_configured")
                    )
                    .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 3)
                if profile.id == workbench.providers.defaultProfileID {
                    Text(strings.text("common.default")).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .contentShape(.rect)
            .background {
                if editing.id == profile.id { RoundedRectangle(cornerRadius: 8).fill(theme.accent.opacity(0.10)) }
            }
        }
        .buttonStyle(.plain)
    }

    private func add(_ choice: ProviderSetupChoice) {
        let kind: ProviderKind
        switch choice {
        case .provider(let provider): kind = provider
        case .cloud: kind = .compatible
        }
        if let id = kind.builtInProfileID, let existing = workbench.providers.profile(id),
            !workbench.providers.configured(existing)
        {
            editing = existing
            key = ""
            result = nil
            return
        }
        editing = ProviderProfile(
            name: kind.title, kind: kind,
            defaultModel: kind.builtInModels.first?.id
                ?? (kind == .openAI ? workbench.openAICatalog.first(where: \.isDefault)?.id ?? "" : ""))
        if case .cloud(let hosted) = choice {
            editing.hostedService = hosted
            editing.name = hosted.title
            editing.customWireAPI = .chatCompletions
        }
        key = ""
        result = nil
    }

    private var previewProfile: ProviderProfile {
        guard key.isEmpty, let stored = workbench.providers.profile(editing.id), stored.endpoint == editing.endpoint
        else { return editing }
        var preview = editing
        preview.discoveredModels = stored.discoveredModels
        preview.catalogUpdatedAt = stored.catalogUpdatedAt
        preview.verifiedModelIDs = stored.verifiedModelIDs
        return preview
    }

    private func refreshModels() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            try await discoverModels()
            result = strings.text(
                key.isEmpty ? "provider.refreshed_live" : "provider.refreshed",
                workbench.models(for: previewProfile).count)
            failed = false
        } catch {
            result = error.localizedDescription
            failed = true
        }
    }

    private func discoverModels() async throws {
        let models = try await workbench.refreshCatalog(for: editing, key: key)
        editing.updateCatalog(models, at: .now)
        catalogChecked = true
        if !editing.definitions.contains(where: { $0.id == editing.defaultModel }) {
            editing.defaultModel = editing.definitions.first?.id ?? ""
        }
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            if editing.kind.requiresCatalogDuringSetup && !key.isEmpty && !catalogChecked
                && editing.customModels.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            {
                try await discoverModels()
            }
            let available = workbench.models(for: previewProfile)
            if editing.defaultModel.isEmpty, let first = available.first { editing.defaultModel = first.id }
            try workbench.providers.save(
                editing, key: key.isEmpty ? nil : key, verifiedCatalog: !key.isEmpty && catalogChecked)
            editing = workbench.providers.profile(editing.id) ?? editing
            key = ""
            workbench.providerConfigurationChanged()
            failed = false
            result = strings.text("provider.saved")
            Task { await workbench.refreshModelCatalogs() }
        } catch {
            failed = true
            result = error.localizedDescription
        }
    }

    private func clearKey() {
        do {
            try workbench.providers.clearKey(for: editing.id)
            editing = workbench.providers.profile(editing.id) ?? editing
            key = ""
            workbench.providerConfigurationChanged()
            failed = false
            result = strings.text("provider.removed")
        } catch {
            failed = true
            result = error.localizedDescription
        }
    }

    private func restoreKey() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        let id = editing.id
        do {
            try await Task.detached(priority: .userInitiated) {
                let keys = KeychainProfileKeys()
                do { _ = try keys.read(id) } catch { try keys.restore(id) }
            }.value
            result = strings.text("keychain.restored")
            failed = false
        } catch {
            result = error.localizedDescription
            failed = true
        }
    }
}
