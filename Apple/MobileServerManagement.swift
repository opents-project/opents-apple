import SwiftUI

// Mac presents each tool in a sheet. Mobile already has a navigation stack in the detail column.
struct ServerManagementContent<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(macOS)
        NavigationStack { content() }
        #else
        content().navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

#if os(iOS)

struct MobileServerManagement: View {
    @ObservedObject var model: ServerModel
    let session: Session
    let generation: UInt64
    let isCurrent: () -> Bool

    private enum Page: Hashable {
        case bans, complaints, groups, members, log, keys, properties
    }

    @Environment(\.dismiss) private var dismiss
    @State private var editingGroup = false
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
                    NavigationLink(value: Page.properties) {
                        Label("Server Properties", systemImage: "slider.horizontal.3")
                    }
                    NavigationLink(value: Page.keys) {
                        Label("Manage Privilege Keys", systemImage: "key")
                    }
                    NavigationLink(value: Page.log) {
                        Label("Server log", systemImage: "doc.text")
                    }
                    NavigationLink(value: Page.members) {
                        Label("Server Members", systemImage: "person.2")
                    }
                    NavigationLink(value: Page.groups) {
                        Label("Group permissions", systemImage: "person.2.badge.gearshape")
                    }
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
            .disabled(editingGroup)
            .navigationTitle("Server Management")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(editingGroup)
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
        let current = { isCurrent() && selection == page }
        switch page {
        case .groups:
            LiveGroupPermissionsView(session: session, generation: generation, serverName: model.server,
                                     model: model, isCurrent: current, editingGroup: $editingGroup)
        case .members:
            ServerMembersView(model: model, target: .init(session: session, generation: generation), isCurrent: current)
        case .properties:
            ServerPropertiesView(target: .init(session: session, generation: generation), isCurrent: current)
        case .keys:
            PrivilegeKeyManagementView(target: .init(session: session, generation: generation, server: model.server),
                                       rooms: model.rooms, isCurrent: current)
        case .log:
            LiveServerLogView(session: session, generation: generation, server: model.server)
        case .bans:
            ServerBanListView(target: .init(session: session, generation: generation), isCurrent: current)
        case .complaints:
            ServerComplaintsView(target: .init(session: session, generation: generation, server: model.server),
                                 isCurrent: current)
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
