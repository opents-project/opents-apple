import Foundation

@main
struct ChannelDownloadStoreCheck {
    static func main() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChannelDownloadStore(server: "server-key", identity: "account", channel: 4, root: root)
        let name = "录音.opus"
        let path = "/样例/\(name)"
        let version = ChannelDownloadStore.Version(size: 4, modifiedAt: 11)

        for invalid in ["", ".", "..", "nested/file", "nested\\file", "null\0byte"] {
            precondition(store.state(for: path, name: invalid, version: version) == .none)
            do {
                _ = try store.acquire(for: path, name: invalid)
                preconditionFailure("Storage accepted a path in place of a file name")
            } catch let error as CocoaError {
                precondition(error.code == .fileWriteInvalidFileName)
            }
        }
        precondition(!FileManager.default.fileExists(atPath: root.path))

        try savePartial(in: store, name: name, path: path, version: version)

        let reopened = ChannelDownloadStore(server: "server-key", identity: "account", channel: 4, root: root)
        precondition(reopened.state(for: path, name: name, version: version) == .partial)
        let updated = ChannelDownloadStore.Version(size: 4, modifiedAt: 12)
        precondition(reopened.state(for: path, name: name, version: updated) == .changed)
        let other = ChannelDownloadStore(server: "server-key", identity: "other", channel: 4, root: root)
        precondition(other.state(for: path, name: name, version: version) == .none)
        let otherChannel = ChannelDownloadStore(server: "server-key", identity: "account", channel: 5, root: root)
        precondition(otherChannel.state(for: path, name: name, version: version) == .none)
        let otherServer = ChannelDownloadStore(server: "new-server-key", identity: "account", channel: 4, root: root)
        precondition(otherServer.state(for: path, name: name, version: version) == .none)
        precondition(reopened.state(for: "/Other/\(name)", name: name, version: version) == .none)

        let lease = try reopened.acquire(for: path, name: name)
        precondition(lease.file.lastPathComponent == name)
        try Data([0, 1, 2, 3]).write(to: lease.file)
        try lease.writeReceipt(for: version, complete: true)
        precondition(reopened.state(for: path, name: name, version: version) == .complete)

        let export = root.appending(path: name)
        try FileManager.default.moveItem(at: lease.file, to: export)
        try lease.discard()
        precondition(reopened.state(for: path, name: name, version: version) == .none)
        let saved = try Data(contentsOf: export)
        precondition(saved == Data([0, 1, 2, 3]))

        try lease.writeReceipt(for: version, complete: false)
        try Data([0, 1]).write(to: lease.file)
        try FileManager.default.removeItem(at: lease.file)
        precondition(reopened.state(for: path, name: name, version: version) == .none)
        try lease.writeReceipt(for: updated, complete: false)
        try Data([2]).write(to: lease.file)
        precondition(reopened.state(for: path, name: name, version: updated) == .partial)
        print("PASS: saved downloads reopen, detect changes, scope by server/account/channel/path, and clean up after export")
    }

    private static func savePartial(
        in store: ChannelDownloadStore, name: String, path: String, version: ChannelDownloadStore.Version
    ) throws {
        let lease = try store.acquire(for: path, name: name)
        try lease.writeReceipt(for: version, complete: false)
        try Data([0, 1]).write(to: lease.file)
        do {
            _ = try store.acquire(for: path, name: name)
            preconditionFailure("File already has a writer")
        } catch let error as POSIXError {
            precondition(error.code == .EWOULDBLOCK)
        }
        withExtendedLifetime(lease) {}
    }
}
