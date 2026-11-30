import CryptoKit
import ImageIO
import SwiftUI

enum ServerImage: Hashable {
    case avatar(uid: String, revision: String)
    case icon(UInt32)

    static func customIcon(_ id: UInt32) -> Self? { id == 0 ? nil : .icon(id) }
}

extension ListedGroup {
    var builtInBadge: String? {
        switch iconId {
        case 100: "person.badge.key"
        case 200: "person.badge.shield.checkmark"
        case 300: "person.fill"
        default: nil
        }
    }

    var badgeSource: ServerImage? {
        builtInBadge == nil ? .customIcon(iconId) : nil
    }
}

@MainActor
final class ServerArtwork: ObservableObject {
    private struct Request: Hashable {
        let session: ObjectIdentifier
        let generation: UInt64
        let image: ServerImage
    }

    private let cache = NSCache<WrappedKey, CGImage>()
    private var sessionID: ObjectIdentifier?
    private var pending: [Request: Task<CGImage?, Never>] = [:]
    private var tail: Task<CGImage?, Never>?

    private final class WrappedKey: NSObject {
        let key: Request
        init(_ key: Request) { self.key = key }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? WrappedKey)?.key == key }
    }

    init() { cache.countLimit = 96 }

    func image(_ source: ServerImage, session: Session, generation: UInt64) async -> CGImage? {
        let id = ObjectIdentifier(session)
        if sessionID != id {
            sessionID = id
            cache.removeAllObjects()
            for task in pending.values { task.cancel() }
            pending.removeAll()
            tail = nil
        }
        let request = Request(session: id, generation: generation, image: source)
        let key = WrappedKey(request)
        if let cached = cache.object(forKey: key) { return cached }
        if let lookup = pending[request] { return await lookup.value }
        let previous = tail
        let task = Task { @MainActor in
            _ = await previous?.value
            var snapshot = session.snapshot()
            guard !Task.isCancelled, snapshot.audioGeneration == generation, !snapshot.reconnecting,
                  !snapshot.server.isEmpty else { return nil as CGImage? }
            let directory = FileManager.default.temporaryDirectory.appending(path: "OpenTS-Art-\(UUID())")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                       attributes: [.posixPermissions: 0o700])
            } catch { return nil }
            defer { try? FileManager.default.removeItem(at: directory) }
            let destination = directory.appending(path: "image")
            let job = session.channelFileJobForGeneration(channel: 0, password: "", generation: generation)
            let result = await withTaskCancellationHandler {
                switch source {
                case .avatar(let uid, _):
                    await job.downloadAvatar(uid: uid, destination: destination.path)
                case .icon(let id):
                    await job.downloadServerIcon(iconId: id, destination: destination.path)
                }
            } onCancel: { job.cancel() }
            snapshot = session.snapshot()
            guard result.error == nil, !Task.isCancelled, snapshot.audioGeneration == generation else { return nil }
            if case .avatar(_, let revision) = source, revision.utf8.count == 32 {
                guard let bytes = try? Data(contentsOf: destination) else { return nil }
                let actual = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                guard actual == revision.lowercased() else { return nil }
            }
            guard
                  let imageSource = CGImageSourceCreateWithURL(destination as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  (1...4096).contains(width), (1...4096).contains(height) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
            ] as CFDictionary)
        }
        pending[request] = task
        tail = task
        let result = await task.value
        guard sessionID == id else { return nil }
        pending[request] = nil
        if pending.isEmpty { tail = nil }
        let snapshot = session.snapshot()
        guard !snapshot.reconnecting, snapshot.audioGeneration == generation else { return nil }
        if let result { cache.setObject(result, forKey: key) }
        return result
    }
}

struct ServerArtworkContext {
    let store: ServerArtwork
    let session: Session
    let generation: UInt64
}

private struct ServerArtworkKey: EnvironmentKey {
    static let defaultValue: ServerArtworkContext? = nil
}

extension EnvironmentValues {
    var serverArtwork: ServerArtworkContext? {
        get { self[ServerArtworkKey.self] }
        set { self[ServerArtworkKey.self] = newValue }
    }
}

struct ServerArtworkImage: View {
    let source: ServerImage?
    var size: CGFloat = 16
    var fallback: String? = nil

    @Environment(\.serverArtwork) private var context
    @State private var loaded: CGImage?

    private struct Identity: Hashable {
        let image: ServerImage?
        let session: ObjectIdentifier?
        let generation: UInt64?
    }

    var body: some View {
        let identity = Identity(image: source, session: context.map { ObjectIdentifier($0.session) },
                                generation: context?.generation)
        Group {
            if let loaded {
                Image(decorative: loaded, scale: 1).resizable().scaledToFit()
                    .frame(width: size, height: size)
            } else if let fallback {
                Image(systemName: fallback).frame(width: size, height: size)
            } else if source != nil {
                Color.clear.frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
        .task(id: identity) {
            loaded = nil
            guard let source, let context else { return }
            let image = await context.store.image(source, session: context.session, generation: context.generation)
            if !Task.isCancelled { loaded = image }
        }
    }
}
