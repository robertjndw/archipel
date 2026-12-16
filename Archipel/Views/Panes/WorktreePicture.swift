import AppKit
import ArchipelCore
import IOSurface
import SwiftUI

/// A picture of a window's panes, taken right before another window takes their worktree.
struct WorktreePicture {
    let image: CGImage
    let screenFrame: CGRect

    /// Small, because the window keeps it for as long as the worktree is elsewhere. It is only shown
    /// blurred.
    func thumbnail() -> CGImage? {
        let width = 480
        let height = max(1, Int(CGFloat(width) * screenFrame.height / max(screenFrame.width, 1)))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

/// What a window shows of a worktree whose panes it does not have (yet).
struct WorktreeTrace {
    let worktreeID: Worktree.ID
    let image: CGImage
}

extension WindowModel {
    /// Photographs the open worktree's panes. Nil while they are not laid out in the window.
    func photographPanes() -> WorktreePicture? {
        guard let nsWindow, let content = nsWindow.contentView, let frame = openPanesFrame else { return nil }
        let rect = WindowGeometry.local(frame, in: content).integral.intersection(content.bounds)
        guard rect.width > 1, rect.height > 1, let rep = content.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        content.cacheDisplay(in: rect, to: rep)
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            Self.drawSurfaces(in: content, relativeTo: rect, of: content, into: context)
        }
        guard let image = rep.cgImage else { return nil }
        return WorktreePicture(image: image, screenFrame: nsWindow.convertToScreen(content.convert(rect, to: nil)))
    }

    /// The panes of the open worktree together, in SwiftUI's global space.
    var openPanesFrame: CGRect? {
        guard let worktree = openWorktree else { return nil }
        let frames = worktree.panes.compactMap { paneFrames[$0.id] }
        guard frames.count == worktree.panes.count, let first = frames.first else { return nil }
        let frame = frames.dropFirst().reduce(first) { $0.union($1) }
        return frame.width > 1 && frame.height > 1 ? frame : nil
    }

    /// Terminals are missing from what AppKit draws. Ghostty renders them into an IOSurface that
    /// it sets as the layer's contents, so they are copied over from there.
    private static func drawSurfaces(in view: NSView, relativeTo rect: CGRect, of content: NSView, into context: NSGraphicsContext) {
        for subview in view.subviews where !subview.isHidden {
            if let contents = subview.layer?.contents as CFTypeRef?, CFGetTypeID(contents) == IOSurfaceGetTypeID(),
               let image = copy(of: unsafeDowncast(contents, to: IOSurface.self)) {
                var target = subview.convert(subview.bounds, to: content).offsetBy(dx: -rect.minX, dy: -rect.minY)
                // The bitmap has its origin at the bottom, whichever way up the content view is.
                if content.isFlipped { target.origin.y = rect.height - target.maxY }
                context.cgContext.draw(image, in: target)
            } else {
                drawSurfaces(in: subview, relativeTo: rect, of: content, into: context)
            }
        }
    }

    /// A copy, because the renderer draws its next frames into the same few surfaces.
    private static func copy(of surface: IOSurface) -> CGImage? {
        guard surface.pixelFormat == kCVPixelFormatType_32BGRA else { return nil }
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        return CGContext(
            data: surface.baseAddress, width: surface.width, height: surface.height, bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )?.makeImage()
    }
}

/// Between SwiftUI's global space, which on macOS is the hosting view's with a top-left origin,
/// and AppKit's spaces.
enum WindowGeometry {
    @MainActor
    static func local(_ global: CGRect, in content: NSView) -> CGRect {
        content.isFlipped ? global : CGRect(
            x: global.minX, y: content.bounds.height - global.maxY, width: global.width, height: global.height)
    }

    @MainActor
    static func screen(_ global: CGRect, in window: NSWindow) -> CGRect? {
        guard let content = window.contentView else { return nil }
        return window.convertToScreen(content.convert(local(global, in: content), to: nil))
    }
}
