import Foundation
import Testing
@testable import CatflapCore

@Suite(.timeLimit(.minutes(1))) struct RepairConsentTests {
    /// Re-pairing a known id with another client key is a new peer: it does not inherit the
    /// Follow permission, Open policy or Follow target given to the old key.
    @Test func samePairedIDWithANewKeyStartsWithoutTheOldGrants() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            try await c.follow.setOpenPolicy(.always, deviceID: "peer")
            try await c.follow.setTarget("peer")
            // The same key again keeps them.
            try await c.peers.commitPairing(consentDevice("peer"))
            #expect(try await c.follow.permission(deviceID: "peer") == .allowed)
            #expect(try await c.follow.openPolicy(deviceID: "peer") == .always)
            #expect(try await c.follow.target() == "peer")
            var replaced = consentDevice("peer")
            replaced.clientPublicKey = "synthetic-other-key"
            try await c.peers.commitPairing(replaced)
            #expect(try await c.follow.permission(deviceID: "peer") == .unset)
            #expect(try await c.follow.openPolicy(deviceID: "peer") == .ask)
            #expect(try await c.follow.target() == nil)
            // A held question for the old key is gone, and the new peer can be granted afresh.
            try await c.follow.received(deviceID: "peer", id: "new", content: .text("synthetic"), keep: true, intent: "follow")
            #expect(await c.platform.writes == 0)
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            #expect(await c.platform.writes == 1)
        }
    }
}
