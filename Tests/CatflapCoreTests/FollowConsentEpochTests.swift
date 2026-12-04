import Foundation
import Testing
@testable import CatflapCore

/// The consent epoch captured when Follow work is admitted is checked again after its
/// suspensions, on its own: these fence and re-pair the device's consent without resetting
/// the permission revision, which is the other layer that would also catch an unpair.
@Suite(.timeLimit(.minutes(1))) struct FollowConsentEpochTests {
    @Test func allowedReceiveCannotWriteAcrossAConsentEpochChange() async throws {
        try await withConsent { c in
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            await c.follow.setBeforeRetainForTesting { [follow = c.follow] in
                follow.fenceDevice("peer"); follow.pairedDevice("peer")
            }
            try await c.follow.received(deviceID: "peer", id: "epoch", content: .text("synthetic"), keep: true, intent: "follow")
            await c.follow.setBeforeRetainForTesting(nil)
            #expect(await c.platform.writes == 0)
            // The new epoch itself is usable: a later arrival writes.
            try await c.follow.received(deviceID: "peer", id: "after", content: .text("synthetic"), keep: true, intent: "follow")
            #expect(await c.platform.writes == 1)
        }
    }
    @Test func grantDrainCannotWriteAcrossAConsentEpochChange() async throws {
        try await withConsent { c in
            try await c.follow.received(deviceID: "peer", id: "held", content: .text("synthetic"), keep: true, intent: "follow")
            #expect(await c.follow.pendingCountForTesting() == 1)
            await c.follow.setBeforeRetainForTesting { [follow = c.follow] in
                follow.fenceDevice("peer"); follow.pairedDevice("peer")
            }
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            await c.follow.setBeforeRetainForTesting(nil)
            #expect(await c.platform.writes == 0)
        }
    }
}
