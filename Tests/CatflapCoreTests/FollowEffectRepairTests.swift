import Foundation
import Testing
@testable import CatflapCore

private enum EarlierPolicy: CaseIterable, Sendable { case none, otherDevice, sameAsk, sameAlways, failedSameDevice }

@Suite(.timeLimit(.minutes(1))) struct FollowEffectRepairTests {
    @Test(arguments: EarlierPolicy.allCases)
    private func freshOneShotAnswerSurvivesEarlierPolicyChoice(choice: EarlierPolicy) async throws {
        try await withEffectContext { c in
            try await c.follow.setOpenPolicy(.ask, deviceID: c.sender)
            try await c.link(1)
            let prompt = try #require(await c.follow.prompts().first)
            switch choice {
            case .none: break
            case .otherDevice: try await c.follow.setOpenPolicy(.ask, deviceID: "synthetic-other")
            case .sameAsk: try await c.follow.setOpenPolicy(.ask, deviceID: c.sender)
            case .sameAlways: try await c.follow.setOpenPolicy(.always, deviceID: c.sender)
            case .failedSameDevice:
                try await c.fixture.store.execute("""
                    CREATE TRIGGER fail_repair_policy BEFORE INSERT ON settings
                    WHEN NEW.key LIKE 'links.open_policy.%'
                    BEGIN SELECT RAISE(FAIL, 'synthetic failure'); END
                    """)
                await #expect(throws: AgentError.storage) { try await c.follow.setOpenPolicy(.always, deviceID: c.sender) }
                #expect(try await c.follow.openPolicy(deviceID: c.sender) == .ask)
            }
            #expect(await c.follow.prompts().first?.id == prompt.id)
            #expect(prompt.expiresAt > c.clock.now())
            try await c.follow.answer(id: prompt.id, allow: true)
            #expect(await c.platform.handoffs.map(\.absoluteString) == ["https://example.invalid/1"])
            #expect(await c.follow.prompts().isEmpty)
        }
    }

    @Test func committedPresentationBeforeCallbackReturnIsNotPresentedAgain() async throws {
        try await withEffectContext { c in
            let platform = FollowProofPlatform(), gate = FollowProofLatch()
            let old = try await c.seed(1), latest = try await c.seed(2)
            await platform.configure(promptGate: gate)
            await c.follow.setPlatform(platform)
            try await effectPaused(gate, operation: { try await c.receive(old) }) {
                // The first terminal presentation has committed, but its callback cannot return.
                let initial = try #require(await c.follow.prompts().first)
                #expect(await platform.prompts.map(\.id) == [initial.id])
                c.clock.advance(300)
                try await c.receive(latest)
                let current = try #require(await c.follow.prompts().first)
                #expect(current.id == initial.id && current.expiresAt == initial.expiresAt)
                #expect(await platform.prompts.map(\.id) == [initial.id])
                try await c.follow.answer(id: current.id, allow: true)
                #expect(await platform.writes.map { $0.content.data } == [latest.1.data])
                #expect(try await c.fixture.service.copyText(deviceID: c.sender, id: latest.0) == String(decoding: latest.1.data, as: UTF8.self))
            }
            #expect(await platform.prompts.count == 1)
            #expect(await c.follow.prompts().isEmpty)
        }
    }

    @Test func replacementBeforeCommitPresentsOnlyCurrentQuestion() async throws {
        try await withEffectContext { c in
            let gate = FollowProofLatch(), old = try await c.seed(1), latest = try await c.seed(2)
            await c.platform.configure(prompt: gate)
            try await effectPaused(gate, operation: { try await c.receive(old) }) {
                let initial = try #require(await c.follow.prompts().first)
                c.clock.advance(300)
                try await c.receive(latest)
                let current = try #require(await c.follow.prompts().first)
                #expect(current.id == initial.id && current.expiresAt == initial.expiresAt)
                #expect(await c.platform.presentations.map(\.id) == [initial.id])
            }
            #expect(await c.platform.presentations.count == 1)
        }
    }

    @Test func policyAdmittedAfterAnswerStillFencesUncommittedHandoff() async throws {
        try await withEffectContext { c in
            try await c.link(1)
            let prompt = try #require(await c.follow.prompts().first), gate = FollowProofLatch()
            await c.platform.configure(open: gate)
            try await effectPaused(gate, operation: { try await c.follow.answer(id: prompt.id, allow: true) }) {
                try await c.follow.setOpenPolicy(.ask, deviceID: c.sender)
            }
            #expect(await c.platform.handoffs.isEmpty)
        }
    }
}

// Additional shared-authority coverage, not baseline F1/F2 defect witnesses.
// Blocking gates run only on this non-cooperative Dispatch executor. The group joins
// every submitted work item before the async test resumes; no owned thread is detached.
private func repairConcurrent(_ operations: [@Sendable () -> Void]) async {
    await withCheckedContinuation { continuation in
        let queue = DispatchQueue(label: "catflap.synthetic-effect-race", attributes: .concurrent)
        let group = DispatchGroup()
        for operation in operations { queue.async(group: group, execute: operation) }
        group.notify(queue: queue) { continuation.resume() }
    }
}
private final class RepairRaceState: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    func record(_ event: String) { lock.withLock { events.append(event) } }
    func snapshot() -> [String] { lock.withLock { events } }
}

extension FollowEffectRepairTests {
    @Test func copiedLeaseContendsWithRevocationDuringTerminalCommit() async throws {
        let authority = FollowEffectAuthority(), lifetime = UUID(), clock = TestClock()
        authority.set(.lifetime, lifetime.uuidString)
        authority.set(.permission("synthetic"), "allowed")
        let lease = authority.lease(lifetime: lifetime, stamps: [(.permission("synthetic"), "allowed")], clock: clock)
        let copy = lease, state = RepairRaceState()
        let entered = DispatchSemaphore(value: 0), attempting = DispatchSemaphore(value: 0)
        await repairConcurrent([
            {
                let result = lease.commit {
                    state.record("publication")
                    entered.signal(); entered.signal()
                    for _ in 0..<2 {
                        if attempting.wait(timeout: .now() + 20) != .success { state.record("timeout") }
                    }
                    state.record("terminal-return")
                }
                state.record(result == .committed ? "first-committed" : "first-rejected")
            },
            {
                if entered.wait(timeout: .now() + 20) != .success { state.record("timeout") }
                attempting.signal()
                let result = copy.commit { state.record("duplicate-publication") }
                state.record(result == .rejected ? "copy-rejected" : "copy-committed")
            },
            {
                if entered.wait(timeout: .now() + 20) != .success { state.record("timeout") }
                attempting.signal()
                authority.set(.permission("synthetic"), "refused")
                state.record("revocation-return")
            }
        ])
        let events = state.snapshot()
        #expect(!events.contains("timeout"))
        #expect(events.filter { $0 == "publication" }.count == 1)
        #expect(!events.contains("duplicate-publication"))
        #expect(events.contains("first-committed") && events.contains("copy-rejected"))
        let terminal = try #require(events.firstIndex(of: "terminal-return"))
        let revoked = try #require(events.firstIndex(of: "revocation-return"))
        #expect(terminal < revoked)
    }

    @Test func rejectedLeaseStaysConsumedAfterAuthorityBecomesValid() {
        let authority = FollowEffectAuthority(), lifetime = UUID(), clock = TestClock()
        authority.set(.lifetime, lifetime.uuidString)
        let lease = authority.lease(lifetime: lifetime, stamps: [(.permission("synthetic"), "allowed")], clock: clock)
        let copy = lease
        var publications = 0
        #expect(lease.commit { publications += 1 } == .rejected)
        authority.set(.permission("synthetic"), "allowed")
        #expect(copy.commit { publications += 1 } == .rejected)
        #expect(lease.commit { publications += 1 } == .rejected)
        #expect(publications == 0)
        let fresh = authority.lease(lifetime: lifetime, stamps: [(.permission("synthetic"), "allowed")], clock: clock)
        #expect(fresh.commit { publications += 1 } == .committed)
        #expect(publications == 1)
    }

    @Test func replacementContendsWithCommittedPresentationAtomically() async throws {
        let authority = FollowEffectAuthority(), lifetime = UUID(), clock = TestClock()
        authority.set(.lifetime, lifetime.uuidString)
        #expect(!authority.replacePrompt("follow/synthetic", generation: "old", preservingPresentation: false))
        let old = authority.lease(lifetime: lifetime, stamps: [(.prompt("follow/synthetic"), "old")], clock: clock)
        let state = RepairRaceState(), entered = DispatchSemaphore(value: 0), replacing = DispatchSemaphore(value: 0)
        await repairConcurrent([
            {
                let result = old.commit {
                    state.record("presentation")
                    entered.signal()
                    if replacing.wait(timeout: .now() + 20) != .success { state.record("timeout") }
                    state.record("terminal-return")
                }
                state.record(result == .committed ? "old-committed" : "old-rejected")
            },
            {
                if entered.wait(timeout: .now() + 20) != .success { state.record("timeout") }
                replacing.signal()
                let shown = authority.replacePrompt("follow/synthetic", generation: "new", preservingPresentation: true)
                state.record(shown ? "preserved" : "lost")
                let new = authority.lease(lifetime: lifetime, stamps: [(.prompt("follow/synthetic"), "new")], clock: clock)
                let result = new.commit { state.record("duplicate-presentation") }
                state.record(result == .rejected ? "new-rejected" : "new-committed")
            }
        ])
        let events = state.snapshot()
        #expect(!events.contains("timeout"))
        #expect(events.filter { $0 == "presentation" }.count == 1)
        #expect(events.contains("old-committed") && events.contains("preserved") && events.contains("new-rejected"))
        #expect(!events.contains("duplicate-presentation"))
        let terminal = try #require(events.firstIndex(of: "terminal-return"))
        let preserved = try #require(events.firstIndex(of: "preserved"))
        #expect(terminal < preserved)
    }

    @Test func rejectedPresentationDoesNotPoisonReplacementOrNewLifetime() {
        let authority = FollowEffectAuthority(), lifetime = UUID(), clock = TestClock()
        authority.set(.lifetime, lifetime.uuidString)
        #expect(!authority.replacePrompt("follow/synthetic", generation: "old", preservingPresentation: false))
        let old = authority.lease(lifetime: lifetime, stamps: [(.prompt("follow/synthetic"), "old")], clock: clock)
        #expect(!authority.replacePrompt("follow/synthetic", generation: "current", preservingPresentation: true))
        var presentations = 0
        #expect(old.commit { presentations += 1 } == .rejected)
        let expired = authority.lease(lifetime: lifetime, stamps: [(.prompt("follow/synthetic"), "current")], deadline: clock.now(), clock: clock)
        #expect(expired.commit { presentations += 1 } == .rejected)
        #expect(!authority.replacePrompt("follow/synthetic", generation: "current", preservingPresentation: true))
        let current = authority.lease(lifetime: lifetime, stamps: [(.prompt("follow/synthetic"), "current")], clock: clock)
        #expect(current.commit { presentations += 1 } == .committed)
        #expect(authority.replacePrompt("follow/synthetic", generation: "next", preservingPresentation: true))
        let replaced = authority.lease(lifetime: lifetime, stamps: [(.prompt("follow/synthetic"), "next")], clock: clock)
        #expect(replaced.commit { presentations += 1 } == .rejected)
        #expect(presentations == 1)
        let nextLifetime = UUID()
        authority.set(.lifetime, nextLifetime.uuidString)
        let replay = authority.lease(lifetime: nextLifetime, stamps: [(.prompt("follow/synthetic"), "next")], clock: clock)
        #expect(replay.commit { presentations += 1 } == .committed)
        #expect(presentations == 2)
        authority.set(.prompt("follow/synthetic"), nil)
        #expect(!authority.replacePrompt("follow/synthetic", generation: "fresh", preservingPresentation: true))
    }

    @Test func failedPermissionWriteDoesNotRetireCommittedQuestion() async throws {
        try await withEffectContext { c in
            let old = try await c.seed(1), latest = try await c.seed(2)
            try await c.receive(old)
            let initial = try #require(await c.follow.prompts().first)
            #expect(await c.platform.presentations.map(\.id) == [initial.id])
            try await c.fixture.store.execute("""
                CREATE TRIGGER fail_repair_permission BEFORE INSERT ON settings
                WHEN NEW.key LIKE 'clipboard.follow_permission.%'
                BEGIN SELECT RAISE(FAIL, 'synthetic failure'); END
                """)
            await #expect(throws: AgentError.storage) { try await c.follow.setPermission(.allowed, deviceID: c.sender) }
            #expect(try await c.follow.permission(deviceID: c.sender) == .unset)
            try await c.receive(latest)
            let current = try #require(await c.follow.prompts().first)
            #expect(current.id == initial.id && current.expiresAt == initial.expiresAt)
            #expect(await c.platform.presentations.map(\.id) == [initial.id])
            #expect(await c.platform.publications.isEmpty)
        }
    }
}
