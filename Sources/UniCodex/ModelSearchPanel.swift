import AppKit
import SwiftUI

private struct OpenModelSearchKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var openModelSearch: (() -> Void)? {
        get { self[OpenModelSearchKey.self] }
        set { self[OpenModelSearchKey.self] = newValue }
    }
}

struct ModelSearchCommands: Commands {
    let title: String
    @FocusedValue(\.openModelSearch) private var openSearch

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button(title) { openSearch?() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(openSearch == nil)
        }
    }
}

struct ModelSearchPresentation: Identifiable {
    let id = UUID()
}

struct ModelSearchPanel: View {
    let workbench: Workbench
    let current: ModelRoute
    let choose: (ModelRoute) -> Void
    let cancel: () -> Void
    @Environment(\.uiStrings) private var strings
    @State private var index: ModelSearchIndex
    @State private var query = ""
    @State private var results: [ModelSearchIndex.Item]
    @State private var highlighted: ModelRoute?

    @MainActor init(
        workbench: Workbench, current: ModelRoute, choose: @escaping (ModelRoute) -> Void,
        cancel: @escaping () -> Void
    ) {
        self.workbench = workbench
        let index = Self.makeIndex(workbench)
        _index = State(initialValue: index)
        self.current = current
        self.choose = choose
        self.cancel = cancel
        let results = index.matches("")
        _results = State(initialValue: results)
        _highlighted = State(initialValue: results.contains { $0.id == current } ? current : results.first?.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            ModelSearchField(prompt: strings.text("models.search_prompt"), filter: filter, move: move) {
                if let highlighted { choose(highlighted) }
            } cancel: {
                cancel()
            }
            .frame(height: 25)
            .padding(10)
            Divider()
            if results.isEmpty {
                ContentUnavailableView(strings.text("provider.no_matches"), systemImage: "magnifyingglass")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    List(selection: $highlighted) {
                        ForEach(results) { item in
                            Button {
                                choose(item.id)
                            } label: {
                                HStack(spacing: 9) {
                                    ProviderMark(kind: item.kind, hosted: item.hosted, size: 18)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: item.name).lineLimit(1)
                                        Text(
                                            verbatim: item.id.modelID == item.name
                                                ? item.profileName : "\(item.profileName) · \(item.id.modelID)"
                                        )
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 4)
                                    if item.id == current { Image(systemName: "checkmark").foregroundStyle(.tint) }
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .tag(item.id)
                            .accessibilityIdentifier("model-search-result:\(item.id.profileID)/\(item.id.modelID)")
                            .accessibilityAddTraits(item.id == current ? .isSelected : [])
                        }
                    }
                    .listStyle(.inset)
                    .onChange(of: highlighted, initial: true) { _, id in
                        if let id { scroll.scrollTo(id) }
                    }
                }
            }
        }
        .frame(width: 380, height: 340)
        .onExitCommand(perform: cancel)
        .task { await workbench.refreshModelCatalogs() }
        .onChange(of: workbench.modelCatalogRevision) {
            index = Self.makeIndex(workbench)
            results = index.matches(query)
            if !results.contains(where: { $0.id == highlighted }) { chooseHighlight(for: query) }
        }
    }

    @MainActor private static func makeIndex(_ workbench: Workbench) -> ModelSearchIndex {
        let profiles = workbench.providers.profiles.filter(workbench.providers.configured)
        return ModelSearchIndex(profiles: profiles.map { ($0, workbench.models(for: $0)) })
    }

    private func filter(_ query: String) {
        self.query = query
        results = index.matches(query)
        chooseHighlight(for: query)
    }

    private func chooseHighlight(for query: String) {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, results.contains(where: { $0.id == current })
        {
            highlighted = current
        } else {
            highlighted = results.first?.id
        }
    }

    private func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        if let index = results.firstIndex(where: { $0.id == highlighted }) {
            highlighted = results[min(max(index + delta, 0), results.count - 1)].id
        } else {
            highlighted = delta > 0 ? results.first?.id : results.last?.id
        }
    }
}

private struct ModelSearchField: NSViewRepresentable {
    let prompt: String
    let filter: (String) -> Void
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(field: self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = AutofocusingSearchField()
        field.setAccessibilityIdentifier("model-search-field")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.field = self
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
    }

    private final class AutofocusingSearchField: NSSearchField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var field: ModelSearchField
        init(field: ModelSearchField) { self.field = field }

        func controlTextDidChange(_ notification: Notification) {
            if let control = notification.object as? NSSearchField { field.filter(control.stringValue) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveDown(_:)): field.move(1)
            case #selector(NSResponder.moveUp(_:)): field.move(-1)
            case #selector(NSResponder.insertNewline(_:)): field.submit()
            case #selector(NSResponder.cancelOperation(_:)): field.cancel()
            default: return false
            }
            return true
        }
    }
}
