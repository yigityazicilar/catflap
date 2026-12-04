import Foundation
import Testing
@testable import CatflapCore
@testable import CatflapLinux

/// Public-boundary regression checks run in the already confined native child.
/// The same checks run before/after publisher implementation; no new API seam is required.
enum NativePublisherChecks {
    static func protectedOffers(_ session: FollowNativeSession, follow: FollowService,
                                writer: ClipboardWriter, loop: GtkLoop) async throws {
        let device = "synthetic-publisher-peer"
        try await follow.setPermission(.allowed, deviceID: device)
        let contents: [ClipboardContent] = [
            .text("synthetic private λ 日本語 🐈"),
            .init(kind: .url, data: Data("https://example.invalid/protected".utf8)),
            .init(kind: .image, data: Data([137,80,78,71,13,10,26,10]) + Data(repeating: 19, count: 24), mime: "image/png"),
            .init(kind: .image, data: Data([255,216,255,224]) + Data(repeating: 23, count: 24), mime: "image/jpeg"),
            .text(String(repeating: "x", count: 4 * 1024 * 1024)),
            .init(kind: .image, data: Data([255,216,255,224]) + Data(repeating: 29, count: 20_000_000 - 4), mime: "image/jpeg")
        ]
        for (index, content) in contents.enumerated() {
            var committed = false
            do {
                try await follow.received(deviceID: device, id: "publisher-\(index)", content: content, keep: false, intent: "follow")
                committed = true
            } catch { }
            #expect(committed, "protected remote publication must succeed")
            if committed {
                let target = content.kind == .image ? content.mime! : content.kind == .url ? "text/uri-list" : "text/plain;charset=utf-8"
                #expect(try await session.read(target) == content.data)
                #expect(try await session.read(ClipboardWriter.secretMarker) == Data("secret".utf8))
                let origin = try JSONDecoder().decode(ClipboardOrigin.self, from: await session.read(ClipboardOrigin.linuxType))
                #expect(origin.deviceID == device && !origin.keep)
            }
        }
        let copied = await loop.perform { writer.set(text: "synthetic local secret λ", secret: true, lease: follow.admitLocalCopy()) }
        #expect(copied == true, "protected local Copy must succeed")
        if copied == true {
            #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic local secret λ".utf8))
            #expect(try await session.read(ClipboardWriter.secretMarker) == Data("secret".utf8))
        }
    }
}
