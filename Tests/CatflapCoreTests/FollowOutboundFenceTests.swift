import Foundation
import Testing
@testable import CatflapCore

@Suite(.timeLimit(.minutes(1))) struct FollowOutboundFenceTests {
    /// A failed removal leaves the device fenced and still the Follow target: local copies
    /// stop following there as inbound Follow does, and other targets are unaffected.
    @Test func localCopiesDoNotFollowToADeviceLeftFencedByAFailedUnpair() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            try await c.runtime.store.saveDevice(consentDevice("other"))
            let store = await c.runtime.store
            let history = ClipboardHistory(store: store)
            let clipboard = ClipboardService(history: history, transfers: c.transfers, store: store, directory: c.paths.directory)
            let copy = try #require(try await history.ingest(offeredTypes: []) { .text("synthetic local copy") }.id)
            func sent() async throws -> [String] {
                try await c.runtime.store.history().filter { $0.direction == "sent" }.map(\.deviceID)
            }
            try await c.follow.setTarget("peer")
            try await c.runtime.store.execute("CREATE TRIGGER fail_remove BEFORE DELETE ON devices BEGIN SELECT RAISE(ABORT,'synthetic'); END")
            #expect(!(await c.runtime.handle(.init("unpair", arguments: ["device": "peer"]))).ok)
            #expect(try await c.follow.target() == "peer")
            try await c.follow.recorded(id: copy, content: .text("synthetic local copy"), keep: true, clipboard: clipboard)
            #expect(try await sent().isEmpty)
            try await c.runtime.store.execute("DROP TRIGGER fail_remove")
            try await c.follow.setTarget("other")
            try await c.follow.recorded(id: copy, content: .text("synthetic local copy"), keep: true, clipboard: clipboard)
            #expect(try await sent() == ["other"])
        }
    }
}
