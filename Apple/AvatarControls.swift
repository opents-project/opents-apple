import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct AvatarControls: View {
    let session: Session
    let generation: UInt64
    let hasAvatar: Bool

    @State private var choosing = false
    @State private var confirmingRemoval = false
    @State private var updating = false
    @State private var failure: String?

    var body: some View {
        actions
        .disabled(updating)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url): update(source: url)
            case .failure(let error): failure = error.localizedDescription
            }
        }
        .confirmationDialog("Remove avatar?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Remove avatar", role: .destructive) { update(source: nil) }
        }
        .alert("Couldn’t update avatar", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK", role: .cancel) { failure = nil }
        } message: {
            Text(verbatim: failure ?? "")
        }
    }

    @ViewBuilder private var actions: some View {
        #if os(macOS)
        Menu("Avatar", systemImage: "person.crop.circle") {
            Button("Choose avatar…") { choosing = true }
            if hasAvatar {
                Button("Remove avatar", role: .destructive) { confirmingRemoval = true }
            }
        }
        #else
        VStack(alignment: .leading, spacing: 12) {
            Button("Choose avatar…", systemImage: "person.crop.circle") { choosing = true }
            if hasAvatar {
                Button("Remove avatar", systemImage: "trash", role: .destructive) { confirmingRemoval = true }
            }
        }
        .buttonStyle(.borderless)
        #endif
    }

    private func update(source: URL?) {
        guard !updating, session.snapshot().audioGeneration == generation else { return }
        updating = true
        Task {
            defer { updating = false }
            do {
                let job = session.roomFileJobForGeneration(room: 0, password: "", generation: generation)
                let result: RoomFileResult
                let revision: String
                if let source {
                    let access = source.startAccessingSecurityScopedResource()
                    defer { if access { source.stopAccessingSecurityScopedResource() } }
                    let directory = FileManager.default.temporaryDirectory.appending(path: "OpenTS-Avatar-\(UUID())")
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                           attributes: [.posixPermissions: 0o700])
                    defer { try? FileManager.default.removeItem(at: directory) }
                    let prepared = directory.appending(path: "avatar.png")
                    revision = try await Task.detached(priority: .userInitiated) {
                        try ServerImageFile.prepare(source, at: prepared, maximumPixels: 192)
                        return try Insecure.MD5.hash(data: Data(contentsOf: prepared))
                            .map { String(format: "%02x", $0) }.joined()
                    }.value
                    result = await job.uploadAvatar(source: prepared.path)
                } else {
                    revision = ""
                    result = await job.removeAvatar()
                }
                if let error = result.error {
                    failure = NSLocalizedString(error, comment: "Avatar transfer error")
                } else if let error = await session.setAvatarRevision(revision: revision, generation: generation) {
                    if case .permissionDenied = error { SoundPackLibrary.shared.play(.permissionDenied, outputDeviceUID: nil) }
                    failure = error.avatarMessage
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

enum ServerImageFile {
    static func prepare(_ source: URL, at target: URL, maximumPixels: Int) throws {
        let resource = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard resource.isRegularFile == true, let size = resource.fileSize, (1...32 * 1024 * 1024).contains(size),
              let input = CGImageSourceCreateWithURL(source as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...12000).contains(width), (1...12000).contains(height),
              let image = CGImageSourceCreateThumbnailAtIndex(input, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maximumPixels,
              ] as CFDictionary),
              let output = CGImageDestinationCreateWithURL(target as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileReadCorruptFile) }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
    }

    static func iconID(_ data: Data) -> UInt32 {
        var checksum = UInt32.max
        for byte in data {
            checksum ^= UInt32(byte)
            for _ in 0..<8 {
                let polynomial: UInt32 = checksum & 1 == 0 ? 0 : 0xEDB88320
                checksum = (checksum >> 1) ^ polynomial
            }
        }
        return ~checksum
    }
}

private extension TalkPowerFailure {
    var avatarMessage: String {
        switch self {
        case .permissionDenied(let permission):
            if let permission {
                return String(localized: "The server denied the avatar update (permission ID: \(String(permission))).")
            }
            return String(localized: "The server denied the avatar update.")
        case .serverRejected(_, let reason):
            return reason
        case .notConfirmed:
            return String(localized: "The server did not confirm the avatar update.")
        case .busy:
            return String(localized: "The server is processing another request. Try again.")
        default:
            return userMessage
        }
    }
}
