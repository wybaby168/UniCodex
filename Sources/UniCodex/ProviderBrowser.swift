import SwiftUI

struct ProviderChoice<Value: Hashable>: Identifiable {
    let id: Value
    let title: String
    var kind: ProviderKind?
    var hosted: HostedAPI?
}

extension ProviderKind {
    var searchAliases: String {
        switch self {
        case .baidu: "百度 千帆 文心 ERNIE Qianfan"
        case .hunyuan: "腾讯 混元 TokenHub Tencent"
        case .stepfun: "阶跃星辰 StepFun"
        case .qwen: "阿里云 通义千问 百炼 DashScope"
        case .moonshot, .kimiCode: "月之暗面 Kimi Moonshot"
        case .zai: "智谱 清言 BigModel ChatGLM"
        case .siliconFlow: "硅基流动"
        case .volcengine: "字节跳动 火山引擎 火山方舟 豆包 Ark"
        case .gemini: "谷歌 Google AI Studio"
        case .deepSeek: "深度求索"
        case .minimax: "海螺 稀宇科技"
        case .openRouter: "免费网关 免费模型 free router gateway"
        case .anthropic: "Claude"
        case .xai: "Grok"
        case .nvidia: "英伟达"
        default: ""
        }
    }
}

struct ProviderChoiceGroup<Value: Hashable>: Identifiable {
    let title: String
    let entries: [ProviderChoice<Value>]
    let id: String
}

/// Searchable catalog for adding a provider in Preferences.
struct ProviderBrowser<Value: Hashable>: View {
    let groups: [ProviderChoiceGroup<Value>]
    let prompt: String
    let choose: (Value) -> Void
    @Environment(\.uiStrings) private var strings
    @State private var query = ""
    @State private var highlighted: Value?
    @FocusState private var searching: Bool

    private var matches: [ProviderChoiceGroup<Value>] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return groups.compactMap { group in
            let entries = group.entries.filter { entry in
                let label = "\(group.title) \(entry.title) \(entry.kind?.searchAliases ?? "")"
                return terms.allSatisfy { label.localizedCaseInsensitiveContains(String($0)) }
            }
            return entries.isEmpty ? nil : ProviderChoiceGroup(title: group.title, entries: entries, id: group.id)
        }
    }

    var body: some View {
        let sections = matches
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(prompt, text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .accessibilityIdentifier("provider-browser-search")
                    .onSubmit {
                        if let next = highlighted ?? sections.first?.entries.first?.id { choose(next) }
                    }
            }
            .onKeyPress(.downArrow) { moveHighlight(in: sections, by: 1) }
            .onKeyPress(.upArrow) { moveHighlight(in: sections, by: -1) }
            .padding(12)
            Divider()
            if sections.isEmpty {
                ContentUnavailableView(strings.text("provider.no_matches"), systemImage: "magnifyingglass")
            } else {
                List(selection: $highlighted) {
                    ForEach(sections) { group in
                        Section(group.title) {
                            ForEach(group.entries) { entry in
                                Button {
                                    choose(entry.id)
                                } label: {
                                    HStack(spacing: 8) {
                                        if let kind = entry.kind {
                                            ProviderMark(kind: kind, hosted: entry.hosted, size: 17)
                                        }
                                        Text(verbatim: entry.title).lineLimit(1)
                                        Spacer()
                                    }
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .tag(entry.id)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(width: 332, height: 370)
        .onAppear { searching = true }
        .onChange(of: query) { highlighted = nil }
    }

    private func moveHighlight(in sections: [ProviderChoiceGroup<Value>], by offset: Int) -> KeyPress.Result {
        let ids = sections.flatMap { $0.entries.map(\.id) }
        guard !ids.isEmpty else { return .ignored }
        if let highlighted, let index = ids.firstIndex(of: highlighted) {
            self.highlighted = ids[min(max(index + offset, 0), ids.count - 1)]
        } else {
            highlighted = offset > 0 ? ids.first : ids.last
        }
        return .handled
    }
}

enum PreferencesSelection {
    static let key = "preferencesSelectedTab"
    static let providers = "settings.providers"
}

struct ProviderPreferencesButton: View {
    let title: String
    let symbol: String
    @Environment(\.openSettings) private var openSettings
    @AppStorage(PreferencesSelection.key) private var tab = PreferencesSelection.providers

    var body: some View {
        Button {
            tab = PreferencesSelection.providers
            openSettings()
        } label: {
            Label(title, systemImage: symbol)
        }
    }
}

struct ChatModelPicker: View {
    let workbench: Workbench
    let session: WorkbenchSession
    @Environment(\.uiStrings) private var strings

    @Binding var search: ModelSearchPresentation?

    var body: some View {
        let current = workbench.profile(for: session)
        Menu {
            Button {
                search = ModelSearchPresentation(workbench: workbench)
            } label: {
                Label(strings.text("models.search_command"), systemImage: "magnifyingglass")
            }
            .accessibilityIdentifier("search-models")
            Divider()
            ForEach(workbench.providers.profiles) { profile in
                let models = workbench.models(for: profile)
                Menu {
                    ForEach(models) { model in
                        let route = ModelRoute(profileID: profile.id, modelID: model.id)
                        Toggle(
                            isOn: Binding(
                                get: { session.route == route },
                                set: { selected in
                                    if selected { workbench.selectRoute(route, in: session) }
                                })
                        ) {
                            Text(verbatim: model.name)
                        }
                    }
                } label: {
                    Label {
                        Text(verbatim: profile.name)
                    } icon: {
                        ProviderMark.menuImage(for: profile)
                    }
                    .labelStyle(.titleAndIcon)
                }
                .disabled(models.isEmpty || !workbench.providers.configured(profile))
            }
            Divider()
            ProviderPreferencesButton(title: strings.text("provider.settings"), symbol: "gear")
        } label: {
            Label {
                Text(verbatim: session.modelID).lineLimit(1).truncationMode(.middle)
            } icon: {
                ProviderMark(kind: current.kind, hosted: current.hostedService)
            }
            .labelStyle(.titleAndIcon)
        }
        .disabled(session.isArchived || session.isManaging)
        .accessibilityLabel(strings.text("models.details", session.modelID, current.name))
        .help(strings.text("models.choose"))
        .accessibilityIdentifier("chat-model-picker")
        .popover(item: $search, arrowEdge: .bottom) { presentation in
            ModelSearchPanel(index: presentation.index, current: session.route) { route in
                if !session.isArchived, !session.isManaging {
                    workbench.selectRoute(route, in: session)
                }
                search = nil
            } cancel: {
                search = nil
            }
        }
    }
}
