import Foundation
import Testing
@testable import CatflapCore

private actor RetirementPlatform: FollowPlatform {
    var retired: [UUID] = []
    var withdrawals: [String] = []
    var gate: FollowProofLatch?
    func configure(_ gate: FollowProofLatch) { self.gate = gate }
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) async throws -> FollowEffectResult { lease.commit {} }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult { lease.commit {} }
    func openURL(_ url: URL, lease: FollowEffectLease) async throws -> FollowEffectResult { lease.commit {} }
    func withdrawPrompt(id: String, lifetime: UUID) async { withdrawals.append(id) }
    func retire(lifetime: UUID) async { await gate?.pauseOnce(); retired.append(lifetime) }
}
@Suite(.timeLimit(.minutes(1))) struct FollowDrainTests {
    @Test func concurrentSameAdapterReplacementRetiresOnlyOldLifetimes() async throws {
        try await withEffectContext { c in
            let adapter = RetirementPlatform(), gate = FollowProofLatch()
            await c.follow.setPlatform(adapter)
            let old = c.follow.admitLocalCopy()
            await adapter.configure(gate)
            try await effectPaused(gate, operation: { await c.follow.setPlatform(adapter) }) {
                let middle = c.follow.admitLocalCopy()
                await c.follow.setPlatform(adapter)
                let newest = c.follow.admitLocalCopy()
                #expect(old.commit {} == .rejected)
                #expect(middle.commit {} == .rejected)
                #expect(newest.commit {} == .committed)
                #expect(!(await adapter.retired).contains(newest.lifetimeID))
            }
            await c.follow.drain()
            #expect(Set(await adapter.retired).count == 3)
            #expect(c.follow.admitLocalCopy().commit {} == .rejected)
        }
    }
    @Test func replacedAndExpiredOpenQuestionsWithdrawBeforeDrainReturns() async throws {
        try await withEffectContext { c in
            let adapter = RetirementPlatform()
            await c.follow.setPlatform(adapter)
            try await c.link(1)
            let first = try #require(await c.follow.prompts().first)
            try await c.link(2)
            let second = try #require(await c.follow.prompts().first)
            #expect(first.id != second.id)
            c.clock.advance(601)
            await c.follow.expire()
            await c.follow.drain()
            #expect(Set(await adapter.withdrawals) == Set([first.id, second.id]))
            #expect(await c.follow.prompts().isEmpty)
        }
    }
}
