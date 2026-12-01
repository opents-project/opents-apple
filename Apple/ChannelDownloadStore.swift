import CryptoKit
import Darwin
import Foundation

struct ChannelDownloadStore {
    let server: String
    let identity: String
    let channel: UInt64
    var root = URL.applicationSupportDirectory.appending(path: "OpenTS/ChannelDownloads-v1")

    struct Version: Codable, Equatable {
        let size: UInt64
        let modifiedAt: Int64
    }

    enum State: Equatable {
        case none, partial, complete, changed
    }

    private struct Receipt: Codable {
        let version: Version
        let complete: Bool
    }

    private static func isFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private func folder(for remotePath: String) -> URL {
        let key = [server, identity, String(channel), remotePath]
            .map { "\($0.utf8.count).\($0)" }.joined()
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: digest, directoryHint: .isDirectory)
    }

    func state(for remotePath: String, name: String, version: Version) -> State {
        guard Self.isFileName(name) else { return .none }
        return Self.state(in: folder(for: remotePath), name: name, version: version)
    }

    private static func state(in folder: URL, name: String, version: Version) -> State {
        let receiptURL = folder.appending(path: "receipt.json")
        let file = folder.appending(path: "data", directoryHint: .isDirectory).appending(path: name)
        guard let bytes = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return .none }
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receiptURL)),
              receipt.version == version, let count = UInt64(exactly: bytes), count <= version.size else { return .changed }
        if receipt.complete && count == version.size { return .complete }
        return bytes > 0 ? .partial : .none
    }

    func acquire(for remotePath: String, name: String) throws -> Lease {
        guard Self.isFileName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
        let manager = FileManager.default
        var root = self.root
        if !manager.fileExists(atPath: root.path) {
            try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var resource = URLResourceValues()
            resource.isExcludedFromBackup = true
            try root.setResourceValues(resource)
        }
        let folder = folder(for: remotePath)
        let data = folder.appending(path: "data", directoryHint: .isDirectory)
        try manager.createDirectory(at: data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try Lease(folder: folder, name: name)
    }

    final class Lease {
        private let descriptor: Int32
        private let folder: URL
        private let name: String
        let file: URL

        private var receiptURL: URL { folder.appending(path: "receipt.json") }

        fileprivate init(folder: URL, name: String) throws {
            self.folder = folder
            self.name = name
            file = folder.appending(path: "data", directoryHint: .isDirectory).appending(path: name)
            let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                let failure = POSIXError(.init(rawValue: errno) ?? .EIO)
                close(descriptor)
                throw failure
            }
            self.descriptor = descriptor
        }

        deinit { close(descriptor) }

        func state(for version: Version) -> State {
            ChannelDownloadStore.state(in: folder, name: name, version: version)
        }

        func writeReceipt(for version: Version, complete: Bool) throws {
            let data = try JSONEncoder().encode(Receipt(version: version, complete: complete))
            try data.write(to: receiptURL, options: .atomic)
        }

        func discard() throws {
            for item in [file, receiptURL] {
                do {
                    try FileManager.default.removeItem(at: item)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    continue
                }
            }
        }
    }
}
