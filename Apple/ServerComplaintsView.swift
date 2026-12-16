import SwiftUI

struct ServerComplaintsTarget: Identifiable {
    let session: Session
    let generation: UInt64
    let server: String
    let id = UUID()
}

struct ServerComplaintsView: View {
    let target: ServerComplaintsTarget
    let isCurrent: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var complaints: [ServerComplaint] = []
    @State private var selectedID: ComplaintID?
    @State private var pendingRemoval: ServerComplaint?
    @State private var busy = false
    @State private var loaded = false
    @State private var error: String?

    private var selection: ServerComplaint? {
        complaints.first { $0.complaintID == selectedID }
    }

    @ViewBuilder private var content: some View {
        #if os(iOS)
        MobileModerationList(title: "Server Complaints", emptyTitle: "No Server Complaints", symbol: "flag",
                             empty: complaints.isEmpty, busy: busy, error: error, refresh: load) {
            ForEach(complaints, id: \.complaintID) { complaint in
                Section {
                    complaintRow(complaint)
                    Button("Remove Complaint", systemImage: "trash", role: .destructive) {
                        pendingRemoval = complaint
                    }
                }
            }
        }
        #else
        VStack(alignment: .leading, spacing: 12) {
            Text("Server Complaints").font(.headline)
            Text(verbatim: target.server).foregroundStyle(.secondary)
            Divider()
            if let error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
            }
            if complaints.isEmpty {
                Group {
                    if busy {
                        ProgressView()
                    } else if loaded && error == nil {
                        ContentUnavailableView("No Server Complaints", systemImage: "flag")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedID) {
                    ForEach(complaints, id: \.complaintID) { complaint in
                        complaintRow(complaint).tag(complaint.complaintID)
                    }
                }
                .listStyle(.inset)
                .disabled(busy)
            }
            HStack {
                Button("Refresh") { Task { await load() } }
                    .disabled(busy)
                Spacer()
                Button("Remove Complaint…") { pendingRemoval = selection }
                    .disabled(busy || selection == nil)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(minWidth: 530, minHeight: 350)
        #endif
    }

    var body: some View {
        content
        .task { await load() }
        .alert("Remove This Complaint?", isPresented: Binding(get: { pendingRemoval != nil }, set: { visible in
            if !visible { pendingRemoval = nil }
        }), presenting: pendingRemoval) { complaint in
            Button("Cancel", role: .cancel) {}
            Button("Remove Complaint", role: .destructive) {
                Task { await remove(complaint) }
            }
        } message: { complaint in
            Text("Remove the complaint from \(complaint.reporterName) about \(complaint.targetName)?")
        }
    }

    private func complaintRow(_ complaint: ServerComplaint) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Complaint about \(complaint.targetName)").font(.headline)
            HStack {
                Text("Submitted by \(complaint.reporterName)")
                Spacer()
                Text(Date(timeIntervalSince1970: Double(complaint.submittedAt)), format: .dateTime)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            if !complaint.reason.isEmpty {
                Text(verbatim: complaint.reason)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 4)
    }

    private func load() async {
        guard !busy, isCurrent() else { return }
        busy = true
        defer { busy = false }
        error = nil
        let result = await target.session.listServerComplaints(generation: target.generation)
        guard isCurrent() else { return }
        complaints = result.complaints
        loaded = result.error == nil
        if let failure = result.error {
            error = NSLocalizedString(failure, comment: "Server complaint list error")
        }
        if selection == nil { selectedID = nil }
    }

    private func remove(_ complaint: ServerComplaint) async {
        guard !busy, isCurrent() else { return }
        busy = true
        error = nil
        let failure = await target.session.removeServerComplaint(
            targetDatabaseId: complaint.targetDatabaseId,
            reporterDatabaseId: complaint.reporterDatabaseId,
            generation: target.generation)
        busy = false
        guard isCurrent() else { return }
        if let failure {
            error = NSLocalizedString(failure, comment: "Remove server complaint error")
        } else {
            complaints.removeAll { $0.complaintID == complaint.complaintID }
            selectedID = nil
            await load()
        }
    }
}

private struct ComplaintID: Hashable {
    let target: UInt64
    let reporter: UInt64
}

private extension ServerComplaint {
    var complaintID: ComplaintID {
        .init(target: targetDatabaseId, reporter: reporterDatabaseId)
    }
}
