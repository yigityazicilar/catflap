#if os(macOS)
import AppKit
import CatflapCore

enum FollowWriteFailure: Error { case unsupported }

/// Writes to the general pasteboard for Copy. Every write names Catflap as its source
/// (nspasteboard.org's `org.nspasteboard.source`), and a pairing code is also marked
/// concealed, so clipboard managers, Catflap's own history included, leave it out.
@MainActor
enum PasteboardWriter {
    static let sourceType = NSPasteboard.PasteboardType("org.nspasteboard.source")
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let source = "io.github.yigityazicilar.Catflap"

    static func write(text: String, concealed: Bool = false, to board: NSPasteboard = .general) {
        board.clearContents()
        let item = NSPasteboardItem()
        // The marker comes first: a watcher reads the types and can stop before any content.
        if concealed { item.setString("", forType: concealedType) }
        item.setString(source, forType: sourceType)
        item.setString(text, forType: .string)
        board.writeObjects([item])
    }

    static func write(files: [URL], to board: NSPasteboard = .general) {
        board.clearContents()
        let items = files.map { url -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString(source, forType: sourceType)
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        board.writeObjects(items)
    }

    static func write(image data: Data, mime: String?, to board: NSPasteboard = .general) {
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(source, forType: sourceType)
        item.setData(data, forType: mime == "image/jpeg" ? NSPasteboard.PasteboardType("public.jpeg") : .png)
        board.writeObjects([item])
    }

    static let originType = NSPasteboard.PasteboardType(ClipboardOrigin.macType)

    /// One followed copy as a single item. The origin marker comes first, so the watcher sees
    /// it among the types before any content, records the copy as followed and never follows
    /// it on. A copy its sender did not keep is also marked concealed, so no history keeps it.
    static func followItem(_ content: ClipboardContent, origin: ClipboardOrigin) throws -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(try JSONEncoder().encode(origin), forType: originType)
        if !origin.keep { item.setString("", forType: concealedType) }
        item.setString(source, forType: sourceType)
        switch content.kind {
        case .text:
            item.setData(content.data, forType: .string)
        case .url:
            item.setData(content.data, forType: .URL)
            item.setData(content.data, forType: .string)
        case .image:
            switch content.mime {
            case "image/png": item.setData(content.data, forType: .png)
            case "image/jpeg": item.setData(content.data, forType: NSPasteboard.PasteboardType("public.jpeg"))
            default: throw FollowWriteFailure.unsupported
            }
        case .files:
            // Paths name files on the sender; Follow never carries them.
            throw FollowWriteFailure.unsupported
        }
        return item
    }

    /// Replaces the pasteboard with `items` in one write.
    static func publish(_ items: [NSPasteboardItem], to board: NSPasteboard) {
        board.clearContents()
        board.writeObjects(items)
    }

    /// File URLs on `board`, for pasting files into the panel.
    static func files(on board: NSPasteboard = .general) -> [URL] {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter(\.isFileURL)
    }
}
#endif
