import SwiftUI
import UniformTypeIdentifiers

struct IdentityBackupDocument: FileDocument {
    static let contentType = UTType(filenameExtension: "ini") ?? .data
    static let readableContentTypes = [contentType]
    private let contents: Data

    init(contents: Data) {
        self.contents = contents
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw IdentityImportError.invalidFile
        }
        self.contents = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        privateFileWrapper()
    }

    #if os(macOS)
    func write(to url: URL) throws {
        try privateFileWrapper().write(to: url, options: .atomic, originalContentsURL: nil)
    }
    #endif

    private func privateFileWrapper() -> FileWrapper {
        let file = FileWrapper(regularFileWithContents: contents)
        file.fileAttributes = [
            FileAttributeKey.type.rawValue: FileAttributeType.typeRegular.rawValue,
            FileAttributeKey.posixPermissions.rawValue: 0o600
        ]
        return file
    }
}
