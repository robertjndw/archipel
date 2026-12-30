import ACPKit
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Observation
import RemoteFolderKit
import UISupport
import UniformTypeIdentifiers

/// An image a tool call returned, as the agent sent it.
struct ToolCallImage: Hashable, Sendable {
    /// Base64, as on the wire.
    var data: HeldText
    var mimeType: String
    var uri: String?

    /// The image file's bytes.
    var bytes: Data? {
        data.load().flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
    }
}

extension ToolCallImage {
    init(data: String, mimeType: String, uri: String? = nil) {
        self.init(data: .whole(data), mimeType: mimeType, uri: uri)
    }
}

/// A decoded image, small enough to draw as a thumbnail.
struct ToolImageThumbnail: @unchecked Sendable {
    /// Immutable once made; CoreGraphics images are safe to hand between threads.
    let image: CGImage
    /// The size of the full image, in pixels. The thumbnail is drawn no larger than this.
    let pixelSize: CGSize
}

/// Tool call images decoded once per distinct image, off the main actor.
///
/// An image arrives as base64 text, often a whole screenshot, and decoding it in a view's body
/// would stall the transcript on every redraw. Shaped like `DiffCache`: the first request starts
/// the work in the background, and every later one for the same image shares its result.
@MainActor
final class ToolImageCache {
    typealias Key = ToolCallImage

    @MainActor @Observable
    final class Entry {
        enum State {
            case loading
            case ready(ToolImageThumbnail)
            /// The data was not an image this Mac can read.
            case failed
        }

        fileprivate(set) var state = State.loading
        @ObservationIgnored fileprivate var lastUse = 0
    }

    /// The longest side of a thumbnail in pixels: the largest a thumbnail is drawn at the
    /// largest zoom on a Retina display.
    nonisolated static let maximumPixelSize = 1_000

    let capacity: Int
    private let decode: @Sendable (Key) -> ToolImageThumbnail?
    private var entries: [Key: Entry] = [:]
    private var uses = 0
    /// How many decodes were started, for tests.
    private(set) var decodesStarted = 0

    init(capacity: Int = 32, decode: @escaping @Sendable (Key) -> ToolImageThumbnail? = { ToolImageCache.thumbnail(of: $0) }) {
        self.capacity = capacity
        self.decode = decode
    }

    /// The entry for `key`, starting its decode when it is new. Safe to call from a body: what it
    /// changes is not observed.
    func entry(for key: Key) -> Entry {
        uses += 1
        if let entry = entries[key] {
            entry.lastUse = uses
            return entry
        }
        let entry = Entry()
        entry.lastUse = uses
        entries[key] = entry
        decodesStarted += 1
        let decode = decode
        Task { [weak entry] in
            let thumbnail = await Task.detached(priority: .userInitiated) { decode(key) }.value
            entry?.state = thumbnail.map(Entry.State.ready) ?? .failed
        }
        if entries.count > capacity, let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            entries[oldest] = nil
        }
        return entry
    }

    /// Lets go of an image's data once it is on disk. A view that shows it goes on with what is
    /// already decoded.
    func rename(_ old: Key, to new: Key) {
        if let entry = entries.removeValue(forKey: old) { entries[new] = entry }
    }

    var count: Int { entries.count }

    /// For views that are shown without a chat, such as a lone tool call in a preview.
    static let fallback = ToolImageCache()

    nonisolated static func thumbnail(of image: ToolCallImage) -> ToolImageThumbnail? {
        guard let data = image.bytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // An image the transform turned on its side has its sides swapped.
        let isTurned = (properties[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
        let size = isTurned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        return ToolImageThumbnail(image: thumbnail, pixelSize: size)
    }

    /// Opens the image in the app the system picks for it. An image file the agent named is opened
    /// as it is; anything else is written out first, since an app opens files and not data.
    nonisolated static func open(_ image: ToolCallImage, workingDirectory: String?) {
        Task.detached(priority: .userInitiated) {
            guard let url = fileURL(for: image, workingDirectory: workingDirectory) else { return }
            await ExternalFileOpen.openOrReveal(url)
        }
    }

    /// The thumbnail is drawn from the data, so nothing shows that the named file is an app or a
    /// script instead.
    private nonisolated static func isImageFile(_ url: URL) -> Bool {
        guard url.isFileURL, !ExternalFileOpen.runsCodeWhenOpened(url) else { return false }
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey])
        return values?.isRegularFile == true && values?.contentType?.conforms(to: .image) == true
    }

    /// An agent on another machine names a file there. The one at the same path on this Mac is not
    /// it, and looking would let that machine ask what is on this disk.
    nonisolated static func fileURL(for image: ToolCallImage, workingDirectory: String?) -> URL? {
        let isRemote = workingDirectory.map(RemotePath.isRemote(path:)) ?? false
        if !isRemote, let uri = image.uri, let url = URL(string: uri), isImageFile(url) {
            return url
        }
        guard let data = image.bytes else { return nil }
        // The agent names the type and the file, and the system decides by them what opens it.
        let type = UTType(mimeType: image.mimeType).flatMap { $0.conforms(to: .image) ? $0 : nil }
        let ext = type?.preferredFilenameExtension ?? "png"
        // An escaped slash in the address is a slash in here.
        let named = image.uri.flatMap(URL.init(string:))?.deletingPathExtension().lastPathComponent.split(separator: "/").last.map(String.init)
        let name = named.flatMap { $0.isEmpty || $0.hasPrefix(".") || $0.utf8.count > 200 || $0.contains("\0") ? nil : $0 } ?? "Image"
        // Named after the content, so opening the same image twice reuses its file.
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "ChatImages", directoryHint: .isDirectory)
            .appending(path: String(UInt(bitPattern: data.hashValue), radix: 36), directoryHint: .isDirectory)
        let url = folder.appending(path: "\(name).\(ext)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { try data.write(to: url, options: .atomic) }
            return url
        } catch {
            return nil
        }
    }
}
