import Foundation
import Testing
@testable import CatflapCore

private actor OfferCounts {
    var reads = 0
    var forwarded = 0
    func read() { reads += 1 }
    func forward() { forwarded += 1 }
}
@Suite(.timeLimit(.minutes(1))) struct FollowCapturedOfferTests {
    @Test func privacyGatesRunBeforeBothMetadataAndBodyReads() async throws {
        let f = try TransferFixture(); defer { f.cleanup() }
        let history = ClipboardHistory(store: f.store), counts = OfferCounts()
        let read: @Sendable () async throws -> CapturedClipboardOffer = {
            await counts.read()
            return CapturedClipboardOffer(content: .text("synthetic offer"), origin: nil)
        }
        let marked = try await history.ingestOffer(offeredTypes: ["x-kde-passwordManagerHint", ClipboardOrigin.linuxType], read: read)
        #expect(marked.status == "marked")
        try await history.setPaused(true)
        let paused = try await history.ingestOffer(offeredTypes: [], read: read)
        #expect(paused.status == "paused")
        try await history.setPaused(false)
        let oversize = try await history.ingestOffer(offeredTypes: [], declaredSize: ClipboardHistory.textLimit + 1, read: read)
        #expect(oversize.status == "oversize")
        #expect(await counts.reads == 0)
        await f.service.stop()
    }
    @Test func malformedMarkerSuppressesForwardingAndOriginKeepIsRetained() async throws {
        let f = try TransferFixture(); defer { f.cleanup() }
        let history = ClipboardHistory(store: f.store), counts = OfferCounts()
        await history.setRecordedHandler { _, _, _ in await counts.forward() }
        let malformed = try await history.ingestOffer(offeredTypes: [ClipboardOrigin.linuxType]) {
            CapturedClipboardOffer(content: .text("synthetic malformed metadata"), origin: nil)
        }
        // Unknown Keep: not recorded, and not shown as a local copy or offered Keep.
        #expect(malformed.status == "followed" && malformed.id == nil && !malformed.canKeep && malformed.followedFrom == nil)
        #expect(try await history.items().isEmpty)
        await #expect(throws: ClipboardFailure.latestFollowedNotKept) { try await history.latestItem(wait: .zero) }
        let kept = try await history.ingestOffer(offeredTypes: [ClipboardOrigin.linuxType]) {
            CapturedClipboardOffer(content: .text("synthetic kept metadata"), origin: ClipboardOrigin(deviceID: "synthetic-peer", keep: true))
        }
        let id = try #require(kept.id)
        #expect(try await history.item(id: id).followedFrom == "synthetic-peer")
        let unkept = try await history.ingestOffer(offeredTypes: [ClipboardOrigin.linuxType]) {
            CapturedClipboardOffer(content: .text("synthetic unkept metadata"), origin: ClipboardOrigin(deviceID: "synthetic-peer", keep: false))
        }
        #expect(unkept.status == "followed" && unkept.id == nil)
        #expect(await counts.forwarded == 0)
        await f.service.stop()
    }
}
