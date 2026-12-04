import SwiftUI

struct GlobalAwayButton: View {
    @ObservedObject var tabs: ServerTabs
    @AppStorage(AwayPreferences.asksForReasonKey) private var asksForReason = true
    @State private var showingReason = false
    @State private var reasonError: String?

    private var away: Bool { tabs.manualAwayReason != nil }
    private var title: LocalizedStringKey { away ? "Return from Away" : "Set Away" }
    private var pendingError: String? { tabs.entries.compactMap { $0.model.presenceError }.first }

    var body: some View {
        Button(action: toggle) {
            Label(title, systemImage: away ? "moon.fill" : "moon")
                .labelStyle(.iconOnly)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                #endif
                .contentShape(Rectangle())
        }
        .help(Text(title))
        .accessibilityLabel(Text(title))
        .accessibilityHint("Applies to all OpenTS connections on this device")
        .accessibilityAddTraits(away ? .isSelected : [])
        .sheet(isPresented: $showingReason) {
            AwayReasonForm(reason: savedReason) { reason, skip in
                showingReason = false
                tabs.setManualAwayReason(reason, skipsPrompt: skip)
            }
        }
        .onChange(of: pendingError) { _, error in reasonError = error }
        .alert("Away Status", isPresented: Binding(get: { reasonError != nil }, set: { visible in
            if !visible { reasonError = nil }
        })) {
            Button("OK") { reasonError = nil }
        } message: {
            Text(reasonError ?? "")
        }
    }

    private var savedReason: String { UserDefaults.standard.string(forKey: AwayPreferences.reasonKey) ?? "" }

    private func toggle() {
        if away {
            tabs.setManualAwayReason(nil)
        } else if asksForReason {
            showingReason = true
        } else {
            tabs.setManualAwayReason(savedReason)
        }
    }
}
