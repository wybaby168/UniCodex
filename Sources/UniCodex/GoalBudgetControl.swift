import SwiftUI

struct GoalBudgetControl: View {
    @Environment(\.uiStrings) private var strings
    let workbench: Workbench
    let session: WorkbenchSession
    @State private var isPresented = false
    @State private var entry = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    private var amount: Int? { Int(entry.trimmingCharacters(in: .whitespaces)) }
    private var unlimited: Bool { entry.trimmingCharacters(in: .whitespaces).isEmpty }
    private var valid: Bool {
        unlimited || (amount ?? 0) > (session.goal.flatMap { $0.status == .complete ? nil : $0.tokensUsed } ?? 0)
    }

    var body: some View {
        let budget = session.goal.flatMap { $0.status == .complete ? nil : $0.tokenBudget } ?? session.goalTokenBudget
        Button {
            entry = budget.map(String.init) ?? ""
            error = nil
            isPresented = true
        } label: {
            Image(systemName: "gauge.with.dots.needle.50percent")
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("goal-budget")
        .accessibilityLabel(strings.text("goal.budget"))
        .accessibilityValue(budget.map { String($0) } ?? strings.text("goal.unlimited"))
        .help(strings.text("goal.budget"))
        .disabled(session.isArchived || session.isManaging || session.isLoading)
        .popover(isPresented: $isPresented) {
            VStack(alignment: .leading, spacing: 9) {
                Text(strings.text("goal.budget")).font(.headline)
                TextField(strings.text("goal.unlimited"), text: $entry)
                    .focused($focused).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("goal-budget-value")
                    .accessibilityLabel(strings.text("goal.budget"))
                    .onSubmit { if valid { save() } }
                if !valid || error != nil {
                    Text(error ?? strings.text("goal.budget_range")).font(.caption).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button(strings.text("common.cancel")) { isPresented = false }
                        .keyboardShortcut(.cancelAction)
                    Button(strings.text("common.save")) { save() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!valid || session.changingGoal)
                }
            }
            .padding(14).frame(width: 260)
            .onAppear { focused = true }
        }
    }

    private func save() {
        guard valid, !session.changingGoal else { return }
        let budget = amount
        Task {
            do {
                try await workbench.setGoalBudget(budget, in: session)
                isPresented = false
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
