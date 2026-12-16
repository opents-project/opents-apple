#if os(iOS)
import SwiftUI

struct MobileServerManagement: View {
    @ObservedObject var model: ServerModel
    let session: Session
    let generation: UInt64
    let isCurrent: () -> Bool

    private enum Page: Hashable {
        case bans, complaints
    }

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Page?

    var body: some View {
        if #available(iOS 18, *) {
            navigation.presentationSizing(.page)
        } else {
            navigation
        }
    }

    private var navigation: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    NavigationLink(value: Page.bans) {
                        Label("Server Bans", systemImage: "hand.raised")
                    }
                    NavigationLink(value: Page.complaints) {
                        Label("Server Complaints", systemImage: "flag")
                    }
                } header: {
                    Text(verbatim: model.server)
                }
            }
            .navigationTitle("Server Management")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        } detail: {
            NavigationStack {
                if let selection {
                    destination(selection).id(selection)
                } else {
                    ContentUnavailableView("Server Management", systemImage: "server.rack",
                                           description: Text(verbatim: model.server))
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    @ViewBuilder private func destination(_ page: Page) -> some View {
        switch page {
        case .bans:
            ServerBanListView(target: .init(session: session, generation: generation), isCurrent: isCurrent)
        case .complaints:
            ServerComplaintsView(target: .init(session: session, generation: generation, server: model.server),
                                 isCurrent: isCurrent)
        }
    }
}

struct MobileModerationList<Rows: View>: View {
    let title: LocalizedStringKey
    let emptyTitle: LocalizedStringKey
    let symbol: String
    let empty: Bool
    let busy: Bool
    let error: String?
    let refresh: @MainActor () async -> Void
    @ViewBuilder let rows: () -> Rows

    var body: some View {
        List {
            if let error {
                Label { memberActionFailure(error) } icon: {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                }
            }
            rows().disabled(busy)
        }
        .overlay {
            if empty && error == nil {
                if busy { ProgressView() }
                else { ContentUnavailableView(emptyTitle, systemImage: symbol) }
            }
        }
        .refreshable { await refresh() }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .disabled(busy)
            }
        }
    }
}
#endif
