import Foundation
import Testing
@testable import CatflapCore

@Suite(.timeLimit(.minutes(1))) struct FollowLocalCopyTests {
    @Test func newerLocalIntentFencesRemoteBeforeLocalPreparation() async throws {
        try await withEffectContext { c in
            let item = try await c.seed(1), gate = FollowProofLatch()
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            await c.platform.configure(write: gate)
            try await effectPaused(gate, operation: { try await c.receive(item) }) {
                // The newer local fetch fails: admission still permanently fences old work.
                _ = c.follow.admitLocalCopy()
            }
            #expect(await c.platform.publications.isEmpty)
        }
    }
    @Test func laterEligibleRemoteFencesEarlierLocalFetch() async throws {
        try await withEffectContext { c in
            let local = c.follow.admitLocalCopy()
            let item = try await c.seed(1)
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            try await c.receive(item)
            var stalePublication = false
            #expect(local.commit { stalePublication = true } == .rejected)
            #expect(!stalePublication)
            #expect(await c.platform.publications == [item.1.data])
        }
    }
    @Test func failedNewerLocalDoesNotReviveOlderLocal() async throws {
        try await withEffectContext { c in
            let old = c.follow.admitLocalCopy(), newer = c.follow.admitLocalCopy()
            #expect(throws: AgentError.storage) { try newer.commit { throw AgentError.storage } }
            var stalePublication = false
            #expect(old.commit { stalePublication = true } == .rejected)
            #expect(!stalePublication)
        }
    }
    @Test func currentLocalCommitsOnceAndRefusedRemoteDoesNotFenceIt() async throws {
        try await withEffectContext { c in
            try await c.follow.setPermission(.refused, deviceID: c.sender)
            let local = c.follow.admitLocalCopy(), item = try await c.seed(1)
            try await c.receive(item)
            var publications = 0
            #expect(local.commit { publications += 1 } == .committed)
            #expect(local.commit { publications += 1 } == .rejected)
            #expect(publications == 1)
            #expect(await c.platform.publications.isEmpty)
        }
    }
    @Test func localCommitBeforeRemoteIsNotRolledBack() async throws {
        try await withEffectContext { c in
            let local = c.follow.admitLocalCopy()
            var published = false
            #expect(local.commit { published = true } == .committed)
            let item = try await c.seed(1)
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            try await c.receive(item)
            #expect(published)
            #expect(await c.platform.publications == [item.1.data])
        }
    }
}
