import Foundation
import Testing
@testable import CatflapCore

@Suite(.timeLimit(.minutes(1))) struct FollowAnswerTests {
    /// A Store failure while an answer retains the held copy does not lose the question.
    @Test func retentionFailureLeavesTheQuestionToAnswerAgain() async throws {
        try await withConsent { c in
            var row = TransferRecord(id: "held", deviceID: "peer", direction: "received", kind: "text",
                                     size: 9, status: "ok", keep: true)
            row.intent = "follow"; row.clipKind = "text"
            try await c.transfers.history.save(row)
            try await c.follow.received(deviceID: "peer", id: "held", content: .text("synthetic"), keep: true, intent: "follow")
            let prompt = try #require(await c.follow.prompts().first)
            try await c.runtime.store.execute("""
                CREATE TRIGGER fail_retain BEFORE UPDATE ON history WHEN NEW.text IS NOT NULL
                BEGIN SELECT RAISE(FAIL, 'synthetic failure'); END
                """)
            await #expect(throws: AgentError.storage) { try await c.follow.answer(id: prompt.id, allow: true) }
            #expect(await c.follow.prompts().map(\.id) == [prompt.id])
            #expect(try await c.follow.permission(deviceID: "peer") == .unset)
            #expect(await c.platform.writes == 0)
            try await c.runtime.store.execute("DROP TRIGGER fail_retain")
            try await c.follow.answer(id: prompt.id, allow: true)
            #expect(try await c.follow.permission(deviceID: "peer") == .allowed)
            #expect(await c.platform.writes == 1)
            #expect(await c.follow.prompts().isEmpty)
            #expect(try await c.transfers.history.record(deviceID: "peer", id: "held")?.text == "synthetic")
        }
    }
    /// An answer fenced by an unpair while it retained is reported as not applied.
    @Test func answerFencedByUnpairIsNotReportedAsAnswered() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            try await c.follow.received(deviceID: "peer", id: "held", content: .text("synthetic"), keep: true, intent: "follow")
            let prompt = try #require(await c.follow.prompts().first)
            let retain = FollowProofLatch()
            await c.follow.setBeforeRetainForTesting { await retain.pauseOnce() }
            let answer = Task { try await c.follow.answer(id: prompt.id, allow: true) }
            await retain.entered.wait()
            let removed = await Task { try await c.peers.unpair(deviceID: "peer") }.result
            await retain.released.fire()
            let result = await answer.result
            _ = try removed.get()
            await c.follow.setBeforeRetainForTesting(nil)
            #expect(throws: ClipboardFailure.answerSuperseded) { try result.get() }
            #expect(await c.platform.writes == 0)
        }
    }
}
