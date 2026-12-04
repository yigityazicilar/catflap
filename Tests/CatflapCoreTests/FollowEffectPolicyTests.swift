import Foundation
import Testing
@testable import CatflapCore

@Suite(.timeLimit(.minutes(1))) struct FollowEffectPolicyTests {
    @Test func dispatchedAlwaysOpenCannotHandoffAfterAskPolicy() async throws {
        try await withEffectContext { c in
            let gate = FollowProofLatch()
            try await c.follow.setOpenPolicy(.always, deviceID: c.sender)
            await c.platform.configure(open: gate)
            try await effectPaused(gate, operation: { try await c.link(1) }) {
                try await c.follow.setOpenPolicy(.ask, deviceID: c.sender)
            }
            #expect(await c.platform.handoffs.isEmpty)
        }
    }
    @Test func policyReadCannotReuseOldGrantAfterAskCompletes() async throws {
        try await withEffectContext { c in
            let gate = FollowProofLatch()
            try await c.follow.setOpenPolicy(.always, deviceID: c.sender)
            let schedule = FollowProofSchedule([(.openPolicyDidLoad, gate)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            try await effectPaused(gate, operation: { try await c.link(1) }) {
                try await c.follow.setOpenPolicy(.ask, deviceID: c.sender)
            }
            await c.follow.setProofHookForTesting(nil)
            #expect(await c.platform.handoffs.isEmpty)
            #expect(await c.platform.presentations.count == 1)
        }
    }
    @Test func answeredOpenCannotHandoffAfterDeadline() async throws {
        try await withEffectContext { c in
            try await c.link(1)
            let prompt = try #require(await c.follow.prompts().first), gate = FollowProofLatch()
            await c.platform.configure(open: gate)
            try await effectPaused(gate, operation: { try await c.follow.answer(id: prompt.id, allow: true) }) {
                c.clock.advance(601)
            }
            #expect(await c.platform.handoffs.isEmpty)
        }
    }
    @Test func answeredOpenCannotHandoffAfterReplacement() async throws {
        try await withEffectContext { c in
            try await c.link(1)
            let prompt = try #require(await c.follow.prompts().first), gate = FollowProofLatch()
            await c.platform.configure(open: gate)
            try await effectPaused(gate, operation: { try await c.follow.answer(id: prompt.id, allow: true) }) {
                try await c.link(2)
            }
            #expect(await c.platform.handoffs.isEmpty)
            #expect(await c.follow.prompts().first?.id != prompt.id)
        }
    }
    @Test func currentOneShotHandoffIsNormalizedAndIrreversible() async throws {
        try await withEffectContext { c in
            try await c.link(1)
            let prompt = try #require(await c.follow.prompts().first)
            try await c.follow.answer(id: prompt.id, allow: true)
            await c.follow.stop()
            #expect(await c.platform.handoffs.map(\.absoluteString) == ["https://example.invalid/1"])
            await #expect(throws: ClipboardFailure.missing) { try await c.follow.answer(id: prompt.id, allow: true) }
        }
    }
}

// Additional persistence and lifecycle controls for the new policy handshake.
extension FollowEffectPolicyTests {
    @Test func askAdmissionFencesHandoffAndReadWaitsForPersistence() async throws {
        try await withEffectContext { c in
            let native = FollowProofLatch(), store = FollowProofLatch()
            try await c.follow.setOpenPolicy(.always, deviceID: c.sender)
            await c.platform.configure(open: native)
            let old = Task { try await c.link(1) }
            await native.entered.wait()
            let schedule = FollowProofSchedule([(.openPolicyWriteWillStart(.ask), store)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let ask = Task { try await c.follow.setOpenPolicy(.ask, deviceID: c.sender) }
            await store.entered.wait()
            let new = Task { try await c.link(2) }
            await schedule.waitFor(.openPolicyReadWillWait)
            await native.released.fire()
            let oldResult = await old.result
            #expect(await c.platform.handoffs.isEmpty)
            #expect(await c.platform.presentations.isEmpty)
            await store.released.fire()
            let askResult = await ask.result, newResult = await new.result
            await c.follow.setProofHookForTesting(nil)
            try oldResult.get(); try askResult.get(); try newResult.get()
            #expect(await c.platform.handoffs.isEmpty)
            #expect(await c.platform.presentations.count == 1)
            #expect(try await c.follow.openPolicy(deviceID: c.sender) == .ask)
        }
    }
    @Test func failedOpenPolicyPredecessorDoesNotOverrideLaterAsk() async throws {
        try await withEffectContext { c in
            try await c.fixture.store.execute("""
                CREATE TRIGGER fail_effect_always BEFORE INSERT ON settings
                WHEN NEW.key LIKE 'links.open_policy.%' AND NEW.value='always'
                BEGIN SELECT RAISE(FAIL, 'synthetic failure'); END
                """)
            let gate = FollowProofLatch()
            let schedule = FollowProofSchedule([(.openPolicyWriteWillStart(.always), gate)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let grant = Task { try await c.follow.setOpenPolicy(.always, deviceID: c.sender) }
            await gate.entered.wait()
            let ask = Task { try await c.follow.setOpenPolicy(.ask, deviceID: c.sender) }
            await schedule.waitFor(.openPolicyAdmitted(.ask))
            let receive = Task { try await c.link(1) }
            await schedule.waitFor(.openPolicyReadWillWait)
            await gate.released.fire()
            let granted = await grant.result, asked = await ask.result, received = await receive.result
            await c.follow.setProofHookForTesting(nil)
            if case .failure(let error) = granted { #expect(error as? AgentError == .storage) }
            else { Issue.record("Expected real policy persistence failure") }
            try asked.get(); try received.get()
            #expect(try await c.follow.openPolicy(deviceID: c.sender) == .ask)
            #expect(await c.platform.handoffs.isEmpty)
            #expect(await c.platform.presentations.count == 1)
        }
    }
    @Test(arguments: EffectTransition.allCases)
    func dispatchedOneShotCannotCrossAdapterLifetime(transition: EffectTransition) async throws {
        try await withEffectContext { c in
            try await c.link(1)
            let prompt = try #require(await c.follow.prompts().first), gate = FollowProofLatch()
            await c.platform.configure(open: gate)
            try await effectPaused(gate, operation: { try await c.follow.answer(id: prompt.id, allow: true) }) {
                switch transition {
                case .stop: await c.follow.stop()
                case .detach: await c.follow.setPlatform(nil)
                case .replace: await c.follow.setPlatform(EffectPlatform())
                }
            }
            #expect(await c.platform.handoffs.isEmpty)
        }
    }
}
