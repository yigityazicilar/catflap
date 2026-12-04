import Foundation
import Testing
@testable import CatflapCore

/// Only the terminal system boundary is synthetic. Queued work owns its leases until
/// drain() is awaited; callback pauses use continuations, never blocking executor waits.
private actor ReplayPlatform: FollowPlatform {
    // No native resources; synthetic queued work is explicitly owned/drained by the fixture.
    func withdrawPrompt(id: String, lifetime: UUID) async {}
    func retire(lifetime: UUID) async {}
    var presentations: [FollowPrompt] = []
    var publications: [Data] = []
    var handoffs: [URL] = []
    private var queuedPrompts: [(FollowPrompt, FollowEffectLease)] = []
    private var queuedWrites: [(Data, FollowEffectLease)] = []
    private var queuedOpens: [(URL, FollowEffectLease)] = []
    private var queueAll = false
    private var queueNext = false
    private var afterPresentation: FollowProofLatch?
    func configure(queueAll: Bool = false, afterPresentation: FollowProofLatch? = nil) {
        self.queueAll = queueAll; self.afterPresentation = afterPresentation
    }
    func queueNextPresentation() { queueNext = true }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult {
        if queueAll || queueNext {
            queueNext = false; queuedPrompts.append((prompt, lease)); return .rejected
        }
        let result = lease.commit { presentations.append(prompt) }
        await afterPresentation?.pauseOnce()
        return result
    }
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) async throws -> FollowEffectResult {
        if queueAll { queuedWrites.append((content.data, lease)); return .rejected }
        return lease.commit { publications.append(content.data) }
    }
    func openURL(_ url: URL, lease: FollowEffectLease) async throws -> FollowEffectResult {
        if queueAll { queuedOpens.append((url, lease)); return .rejected }
        return lease.commit { handoffs.append(url) }
    }
    func drain() -> [FollowEffectResult] {
        var results: [FollowEffectResult] = []
        for (prompt, lease) in queuedPrompts { results.append(lease.commit { presentations.append(prompt) }) }
        for (data, lease) in queuedWrites { results.append(lease.commit { publications.append(data) }) }
        for (url, lease) in queuedOpens { results.append(lease.commit { handoffs.append(url) }) }
        queuedPrompts = []; queuedWrites = []; queuedOpens = []
        return results
    }
}

private func failReplayPermission(_ c: EffectContext, sender: String? = nil) async throws {
    try await c.fixture.store.execute("""
        CREATE TRIGGER fail_replay_permission BEFORE INSERT ON settings
        WHEN NEW.key LIKE 'clipboard.follow_permission.%'
        BEGIN SELECT RAISE(FAIL, 'synthetic failure'); END
        """)
    await #expect(throws: AgentError.storage) {
        try await c.follow.setPermission(.allowed, deviceID: sender ?? c.sender)
    }
    #expect(try await c.follow.permission(deviceID: sender ?? c.sender) == .unset)
    try await c.fixture.store.execute("DROP TRIGGER fail_replay_permission")
}

/// Every adapter is drained after stop even on a throwing assertion, before the
/// shared context cancels/joins timers and removes its private fixture directory.
private func withReplayPlatforms(_ body: (EffectContext, ReplayPlatform, ReplayPlatform) async throws -> Void) async throws {
    try await withEffectContext { c in
        let old = ReplayPlatform(), replacement = ReplayPlatform()
        await c.follow.setPlatform(old)
        do { try await body(c, old, replacement) }
        catch {
            await c.follow.stop(); _ = await old.drain(); _ = await replacement.drain()
            throw error
        }
        await c.follow.stop(); _ = await old.drain(); _ = await replacement.drain()
    }
}

@Suite(.timeLimit(.minutes(1))) struct FollowReplayRepairTests {
    @Test func failedWriteReplaysCommittedLatestQuestionWithoutNewArrival() async throws {
        try await withReplayPlatforms { c, old, replacement in
            let first = try await c.seed(1), latest = try await c.seed(2)
            try await c.receive(first)
            let initial = try #require(await c.follow.prompts().first)
            c.clock.advance(300)
            try await c.receive(latest)
            #expect(await old.presentations.map(\.id) == [initial.id])
            try await failReplayPermission(c)
            // No arrival or expiry between the actual Store failure and attachment.
            await c.follow.setPlatform(replacement)
            #expect(await replacement.presentations.map(\.id) == [initial.id])
            #expect(await replacement.presentations.map(\.expiresAt) == [initial.expiresAt])
            #expect(await c.follow.prompts().map(\.id) == [initial.id])
            #expect(await replacement.publications.isEmpty)
            #expect(await replacement.handoffs.isEmpty)
            try await c.follow.answer(id: initial.id, allow: true)
            #expect(await replacement.publications == [latest.1.data])
            #expect(try await c.fixture.service.copyText(deviceID: c.sender, id: latest.0) == String(decoding: latest.1.data, as: UTF8.self))
            #expect(await old.presentations.map(\.id) == [initial.id])
            #expect(await old.publications.isEmpty)
            #expect(await old.handoffs.isEmpty)
            #expect(await c.follow.prompts().isEmpty)
        }
    }

    @Test func failedWriteReplaysQueuedQuestionWithoutRevivingRetiredWork() async throws {
        try await withReplayPlatforms { c, old, replacement in
            await old.configure(queueAll: true)
            let item = try await c.seed(1)
            try await c.receive(item)
            let initial = try #require(await c.follow.prompts().first)
            // Queue clipboard and Open effects for a different sender as well.
            let other = "synthetic-replay-other", otherItem = try await c.seed(2, sender: "synthetic-replay-other")
            try await c.follow.setPermission(.allowed, deviceID: other)
            try await c.receive(otherItem, sender: other)
            try await c.follow.setOpenPolicy(.always, deviceID: other)
            try await c.follow.received(deviceID: other, id: "synthetic-open", content: .text("https://example.invalid/queued"), keep: false, intent: "open")
            try await failReplayPermission(c)
            await c.follow.setPlatform(replacement)
            #expect(await replacement.presentations.map(\.id) == [initial.id])
            #expect(await replacement.presentations.map(\.expiresAt) == [initial.expiresAt])
            #expect(await old.drain() == [.rejected, .rejected, .rejected])
            #expect(await old.presentations.isEmpty)
            #expect(await old.publications.isEmpty)
            #expect(await old.handoffs.isEmpty)
            #expect(await replacement.publications.isEmpty)
            #expect(await replacement.handoffs.isEmpty)
            try await c.follow.answer(id: initial.id, allow: true)
            // Consent cannot let an older item overtake the newer eligible sender.
            #expect(await replacement.publications.isEmpty)
            #expect(try await c.follow.permission(deviceID: c.sender) == .allowed)
            #expect(await c.follow.prompts().isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func expiredOrRemovedQuestionCannotReplay(removed: Bool) async throws {
        try await withReplayPlatforms { c, old, replacement in
            await old.configure(queueAll: true)
            try await c.receive(c.seed(1))
            try await failReplayPermission(c)
            if removed { try await c.follow.setPermission(.refused, deviceID: c.sender) }
            else { c.clock.advance(600) }
            await c.follow.setPlatform(replacement)
            #expect(await replacement.presentations.isEmpty)
            #expect(await old.drain() == [.rejected])
            #expect(await old.presentations.isEmpty)
            #expect(await old.publications.isEmpty)
            #expect(await old.handoffs.isEmpty)
            #expect(await c.follow.prompts().isEmpty)
        }
    }

    @Test func replayUsesCurrentPendingGenerationAfterAwaitedCallback() async throws {
        try await withReplayPlatforms { c, old, replacement in
            let senders = [c.sender, "synthetic-replay-other"]
            for sender in senders { try await c.receive(c.seed(1, sender: sender), sender: sender) }
            let originals = await c.follow.prompts()
            let gate = FollowProofLatch()
            await replacement.configure(afterPresentation: gate)
            try await effectPaused(gate, operation: { await c.follow.setPlatform(replacement) }) {
                let first = try #require(await replacement.presentations.first)
                let other = try #require(senders.first { $0 != first.deviceID })
                let latest = try await c.seed(3, sender: other)
                c.clock.advance(120)
                await replacement.queueNextPresentation()
                try await c.receive(latest, sender: other)
                try await failReplayPermission(c, sender: other)
                #expect(await replacement.presentations.count == 1)
            }
            let shown = await replacement.presentations
            #expect(shown.count == 2)
            #expect(Set(shown.map(\.id)) == Set(originals.map(\.id)))
            #expect(shown.allSatisfy { prompt in originals.contains { $0.id == prompt.id && $0.expiresAt == prompt.expiresAt } })
            #expect(await replacement.drain() == [.rejected])
            let first = try #require(shown.first)
            let other = try #require(originals.first { $0.deviceID != first.deviceID })
            try await c.follow.answer(id: other.id, allow: true)
            #expect(await replacement.publications == [Data(String(repeating: "synthetic ", count: 3).utf8)])
            #expect(await old.publications.isEmpty)
            #expect(await old.handoffs.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func detachedOrStoppedReplayCannotCommitQueuedPresentation(stopped: Bool) async throws {
        try await withReplayPlatforms { c, old, replacement in
            try await c.receive(c.seed(1))
            try await failReplayPermission(c)
            await replacement.configure(queueAll: true)
            await c.follow.setPlatform(replacement)
            if stopped { await c.follow.stop() }
            else { await c.follow.setPlatform(nil) }
            #expect(await replacement.drain() == [.rejected])
            #expect(await replacement.presentations.isEmpty)
            #expect(await replacement.publications.isEmpty)
            #expect(await replacement.handoffs.isEmpty)
            if stopped {
                await c.follow.setPlatform(old)
                #expect(await c.follow.prompts().isEmpty)
            } else {
                await c.follow.setPlatform(old)
                #expect(await old.presentations.count == 2)
            }
        }
    }
}
