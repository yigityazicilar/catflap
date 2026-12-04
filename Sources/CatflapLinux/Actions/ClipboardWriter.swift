import CGtk
import CatflapCore
import Foundation

enum LinuxFollowFailure: Error { case failed, partialOrUncertain }

/// Immutable byte offer: body, origin and secrecy cannot come from different selections.
struct LinuxClipboardOffer: Sendable {
    let representations: [(Data, String)]
    init(_ content: ClipboardContent, origin: ClipboardOrigin? = nil, secret: Bool = false) throws {
        var parts: [(Data, String)]
        switch content.kind {
        case .text:
            parts = [(content.data, "text/plain;charset=utf-8"), (content.data, "text/plain")]
        case .url:
            parts = [(content.data, "text/uri-list"), (content.data, "text/plain;charset=utf-8")]
        case .files:
            let paths = String(decoding: content.data, as: UTF8.self).split(whereSeparator: \.isNewline)
                .compactMap { URL(string: String($0))?.path }.joined(separator: "\n")
            parts = [(content.data, "text/uri-list"), (Data(paths.utf8), "text/plain;charset=utf-8")]
        case .image:
            guard ["image/png", "image/jpeg"].contains(content.mime) else { throw LinuxFollowFailure.failed }
            parts = [(content.data, content.mime!)]
        }
        if let origin { parts.append((try JSONEncoder().encode(origin), ClipboardOrigin.linuxType)) }
        if secret || origin?.keep == false { parts.append((Data("secret".utf8), ClipboardWriter.secretMarker)) }
        representations = parts
    }
    /// GTK thread only. Preparing providers does not mutate the clipboard.
    func publishGDK(lease: FollowEffectLease, observe: ((UnsafeMutablePointer<GdkContentProvider>) -> Void)? = nil,
                    makeBytes: ((Data) -> OpaquePointer?)? = nil,
                    didCommit: (UnsafeMutablePointer<GdkContentProvider>) -> Void) throws -> FollowEffectResult {
        guard let display = gdk_display_get_default(), let clipboard = gdk_display_get_clipboard(display) else {
            throw LinuxFollowFailure.failed
        }
        // Recent GDK rejects legacy non-MIME targets (including KDE's password hint).
        // Reject the whole offer before commit; never silently strip protection and publish its body.
        guard representations.allSatisfy({ gdk_intern_mime_type($0.1) != nil }) else {
            throw LinuxFollowFailure.failed
        }
        var providers: [UnsafeMutablePointer<GdkContentProvider>?] = representations.map { data, mime in
            let bytes = makeBytes.map { $0(data) } ?? data.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
            defer { g_bytes_unref(bytes) }
            let provider = gdk_content_provider_new_for_bytes(mime, bytes)
            if let provider { observe?(provider) }
            return provider
        }
        guard providers.allSatisfy({ $0 != nil }) else {
            for provider in providers { if let provider { g_object_unref(UnsafeMutableRawPointer(provider)) } }
            throw LinuxFollowFailure.failed
        }
        let union = providers.withUnsafeMutableBufferPointer { gdk_content_provider_new_union($0.baseAddress, gsize($0.count)) }
        guard let union else { throw LinuxFollowFailure.failed }
        observe?(union)
        defer { g_object_unref(UnsafeMutableRawPointer(union)) }
        return try lease.commit {
            guard gdk_clipboard_set_content(clipboard, union) != 0 else { throw LinuxFollowFailure.failed }
            didCommit(union)
        }
    }
}

/// All local writes admit intent synchronously on the same authority as remote Follow.
/// No per-writer counter, raw command fallback, or detached idle can bypass that authority.
final class ClipboardWriter: @unchecked Sendable {
    static let secretMarker = "x-kde-passwordManagerHint"
    private let follow: FollowService
    private let runtime: AgentRuntime
    private let loop: GtkLoop
    let tasks: FollowEffectTasks
    private let publisher: LinuxClipboardPublisher
    init(follow: FollowService, runtime: AgentRuntime, loop: GtkLoop, tasks: FollowEffectTasks, publisher: LinuxClipboardPublisher) {
        self.follow = follow; self.runtime = runtime; self.loop = loop; self.tasks = tasks; self.publisher = publisher
    }
    func reserveCopy() -> FollowEffectLease { follow.admitLocalCopy() }
    @discardableResult
    func set(text: String, secret: Bool, lease: FollowEffectLease) -> Bool {
        do { return try publisher.publish(LinuxClipboardOffer(.text(text), secret: secret), lease: lease) == .committed }
        catch { return false }
    }
    func set(text: String, secret: Bool = false) {
        _ = set(text: text, secret: secret, lease: reserveCopy())
    }
    func set(files uris: [String]) {
        let lease = reserveCopy()
        _ = try? publisher.publish(LinuxClipboardOffer(.init(kind: .files, data: Data(uris.joined(separator: "\r\n").utf8))), lease: lease)
    }
    func set(_ item: ClipboardItem) {
        let lease = reserveCopy()
        guard item.truncated else { write(item, lease: lease); return }
        let runtime = runtime, loop = loop
        tasks.launch(lifetime: lease.lifetimeID) { [weak self] in
            let response = await runtime.handle(ControlRequest("clip.get", arguments: ["id": item.id]))
            guard !Task.isCancelled, response.ok, let whole = try? response.decode(ClipboardItem.self), !whole.truncated else { return }
            await loop.perform { [weak self] in self?.write(whole, lease: lease) }
        }
    }
    private func write(_ item: ClipboardItem, lease: FollowEffectLease) {
        _ = try? publisher.publish(LinuxClipboardOffer(.init(kind: item.kind, data: item.content, mime: item.mime)), lease: lease)
    }
    func set(secret text: String) { set(text: text, secret: true) }

    /// Reads the files on the clipboard as file URIs and calls `done` on the GTK thread.
    static func readFiles(_ clipboard: OpaquePointer, _ done: @escaping ([String]) -> Void) {
        let box = Unmanaged.passRetained(FilesCallback(done)).toOpaque()
        gdk_clipboard_read_value_async(clipboard, gdk_file_list_get_type(), 0, nil, { source, result, data in
            guard let data else { return }
            let callback = Unmanaged<FilesCallback>.fromOpaque(data).takeRetainedValue()
            var uris: [String] = []
            if let source, let value = gdk_clipboard_read_value_finish(OpaquePointer(source), result, nil),
               let boxed = g_value_get_boxed(value) {
                var node = gdk_file_list_get_files(OpaquePointer(boxed))
                let head = node
                while let current = node {
                    if let file = current.pointee.data, let uri = g_file_get_uri(OpaquePointer(file)) {
                        uris.append(String(cString: uri))
                        g_free(uri)
                    }
                    node = current.pointee.next
                }
                g_slist_free(head)
            }
            callback.body(uris)
        }, box)
    }
}

final class FilesCallback {
    let body: ([String]) -> Void
    init(_ body: @escaping ([String]) -> Void) { self.body = body }
}
