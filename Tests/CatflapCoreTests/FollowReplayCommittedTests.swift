import Foundation
import Testing
@testable import CatflapCore

private actor CommittedReplayPlatform: FollowPlatform {
    var shown: [FollowPrompt] = []
    var publications: [Data] = []
    var gate: FollowProofLatch?
    func configure(_ gate: FollowProofLatch) { self.gate = gate }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult {
        let result = lease.commit { shown.append(prompt) }
        await gate?.pauseOnce()
        return result
    }
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) async throws -> FollowEffectResult {
        lease.commit { publications.append(content.data) }
    }
    func openURL(_ url: URL, lease: FollowEffectLease) async throws -> FollowEffectResult { lease.commit {} }
    func withdrawPrompt(id: String, lifetime: UUID) async {}
    func retire(lifetime: UUID) async {}
}

/// Additional coverage requested by the R1 reviewer; not a claimed baseline defect.
@Suite(.timeLimit(.minutes(1))) struct FollowReplayCommittedTests {
    @Test func secondQuestionCommittedDuringReplayIsNotPresentedTwice() async throws {
        try await withEffectContext { c in
            let replacement = CommittedReplayPlatform(), gate = FollowProofLatch()
            let senders = [c.sender, "synthetic-committed-other"]
            for sender in senders { try await c.receive(c.seed(1, sender: sender), sender: sender) }
            let originals = await c.follow.prompts()
            await replacement.configure(gate)
            var otherID: String?
            try await effectPaused(gate, operation: { await c.follow.setPlatform(replacement) }) {
                let first = try #require(await replacement.shown.first)
                let other = try #require(senders.first { $0 != first.deviceID })
                let latest = try await c.seed(3, sender: other)
                try await c.receive(latest, sender: other)
                let second = await replacement.shown.filter { $0.deviceID == other }
                #expect(second.count == 1)
                otherID = second.first?.id
            }
            let shown = await replacement.shown
            #expect(shown.count == 2)
            #expect(Set(shown.map(\.id)) == Set(originals.map(\.id)))
            #expect(shown.allSatisfy { p in originals.contains { $0.id == p.id && $0.expiresAt == p.expiresAt } })
            try await c.follow.answer(id: #require(otherID), allow: true)
            #expect(await replacement.publications == [Data(String(repeating: "synthetic ", count: 3).utf8)])
        }
    }
}
