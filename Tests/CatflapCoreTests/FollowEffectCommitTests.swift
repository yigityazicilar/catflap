import Foundation
import Testing
@testable import CatflapCore

/// Synthetic native state changes only AFTER the controlled preparation suspension.
actor EffectPlatform: FollowPlatform {
    // No native resources; synthetic queued work is explicitly owned/drained by the fixture.
    func withdrawPrompt(id: String, lifetime: UUID) async {}
    func retire(lifetime: UUID) async {}
    var publications: [Data] = []
    var presentations: [FollowPrompt] = []
    var handoffs: [URL] = []
    var writeGate: FollowProofLatch?
    var promptGate: FollowProofLatch?
    var openGate: FollowProofLatch?
    var failWrite = false
    var lastWriteLease: FollowEffectLease?
    var writeResults: [FollowEffectResult] = []
    func configure(write: FollowProofLatch? = nil, prompt: FollowProofLatch? = nil,
                   open: FollowProofLatch? = nil, fail: Bool = false) {
        writeGate = write; promptGate = prompt; openGate = open; failWrite = fail
    }
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) async throws -> FollowEffectResult {
        lastWriteLease = lease
        await writeGate?.pauseOnce()
        let result = try lease.commit {
            if failWrite { throw AgentError.storage }
            publications.append(content.data)
        }
        writeResults.append(result)
        return result
    }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult {
        await promptGate?.pauseOnce()
        return lease.commit { presentations.append(prompt) }
    }
    func openURL(_ url: URL, lease: FollowEffectLease) async throws -> FollowEffectResult {
        await openGate?.pauseOnce()
        return lease.commit { handoffs.append(url) }
    }
}

struct EffectContext: Sendable {
    let fixture: TransferFixture
    let follow: FollowService
    let platform = EffectPlatform()
    let clock = TestClock()
    let tasks = FollowProofTasks()
    let sender = "synthetic-effect-sender"
    init() throws {
        fixture = try TransferFixture()
        follow = FollowService(store: fixture.store, transfers: fixture.service, clock: clock)
    }
    func start() async {
        let tasks = tasks
        await follow.setTimerTaskCaptureForTesting { tasks.capture($0) }
        await fixture.service.setMemoryTaskCaptureForTesting { tasks.capture($0) }
        await follow.setPlatform(platform)
    }
    func seed(_ n: Int, sender: String? = nil) async throws -> (String, ClipboardContent) {
        let content = ClipboardContent.text(String(repeating: "synthetic ", count: n))
        let id = "synthetic-effect-\(n)"
        var row = TransferRecord(id: id, deviceID: sender ?? self.sender, direction: "received",
            kind: "text", size: Int64(content.data.count), status: "ok", keep: true)
        row.intent = "follow"; row.clipKind = "text"
        try await fixture.service.history.save(row)
        return (id, content)
    }
    func receive(_ item: (String, ClipboardContent), sender: String? = nil) async throws {
        try await follow.received(deviceID: sender ?? self.sender, id: item.0, content: item.1, keep: true, intent: "follow")
    }
    func link(_ n: Int) async throws {
        try await follow.received(deviceID: sender, id: "synthetic-link-\(n)",
            content: .text("HTTPS://EXAMPLE.INVALID:443/\(n)\n"), keep: false, intent: "open")
    }
    func close() async {
        await follow.stop(); await fixture.service.stop()
        await tasks.cancelAndJoin()
        await follow.setTimerTaskCaptureForTesting(nil)
        await fixture.service.setMemoryTaskCaptureForTesting(nil)
        #expect(tasks.counts().retained == 0)
        fixture.cleanup()
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    }
}
func withEffectContext(_ body: (EffectContext) async throws -> Void) async throws {
    let c = try EffectContext(); await c.start()
    do { try await body(c) } catch { await c.close(); throw error }
    await c.close()
}
func effectPaused(_ gate: FollowProofLatch, operation: @escaping @Sendable () async throws -> Void,
                  during: () async throws -> Void) async throws {
    let task = Task { try await operation() }
    await gate.entered.wait()
    do { try await during() } catch {
        await gate.released.fire(); _ = await task.result; throw error
    }
    await gate.released.fire()
    try await task.value
}

@Suite(.timeLimit(.minutes(1))) struct FollowEffectCommitTests {
    @Test(arguments: [FollowPermission.refused, .unset])
    func dispatchedWriteCannotPublishAfterPermissionFence(value: FollowPermission) async throws {
        try await withEffectContext { c in
            let item = try await c.seed(1), gate = FollowProofLatch()
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            await c.platform.configure(write: gate)
            try await effectPaused(gate, operation: { try await c.receive(item) }) {
                try await c.follow.setPermission(value, deviceID: c.sender)
            }
            #expect(await c.platform.publications.isEmpty)
        }
    }
    @Test func dispatchedWriteCannotOvertakeNewerSameSender() async throws {
        try await withEffectContext { c in
            let old = try await c.seed(1), new = try await c.seed(2), gate = FollowProofLatch()
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            await c.platform.configure(write: gate)
            try await effectPaused(gate, operation: { try await c.receive(old) }) { try await c.receive(new) }
            #expect(await c.platform.publications == [new.1.data])
        }
    }
    @Test func crossSenderEligibleIngressCannotBeReorderedByRetention() async throws {
        try await withEffectContext { c in
            let other = "synthetic-effect-other", gate = FollowProofLatch()
            let old = try await c.seed(1), new = try await c.seed(2, sender: other)
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            try await c.follow.setPermission(.allowed, deviceID: other)
            await c.follow.setBeforeRetainForTesting { await gate.pauseOnce() }
            try await effectPaused(gate, operation: { try await c.receive(old) }) { try await c.receive(new, sender: other) }
            await c.follow.setBeforeRetainForTesting(nil)
            #expect(await c.platform.publications == [new.1.data])
        }
    }
    @Test func failedNewerEligibleWriteDoesNotResurrectOlder() async throws {
        try await withEffectContext { c in
            let old = try await c.seed(1), new = try await c.seed(2), gate = FollowProofLatch()
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            await c.platform.configure(write: gate)
            try await effectPaused(gate, operation: { try await c.receive(old) }) {
                await c.platform.configure(fail: true)
                await #expect(throws: AgentError.storage) { try await c.receive(new) }
                await c.platform.configure()
            }
            #expect(await c.platform.publications.isEmpty)
        }
    }
    @Test func unrelatedUnallowedSenderDoesNotFenceEligibleWrite() async throws {
        try await withEffectContext { c in
            let other = "synthetic-effect-other", gate = FollowProofLatch()
            let item = try await c.seed(1), unallowed = try await c.seed(2, sender: other)
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            await c.platform.configure(write: gate)
            try await effectPaused(gate, operation: { try await c.receive(item) }) { try await c.receive(unallowed, sender: other) }
            #expect(await c.platform.publications == [item.1.data])
        }
    }
    @Test func committedPublicationIsNotRolledBackByRevocation() async throws {
        try await withEffectContext { c in
            let item = try await c.seed(1)
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            try await c.receive(item)
            try await c.follow.setPermission(.refused, deviceID: c.sender)
            #expect(await c.platform.publications == [item.1.data])
        }
    }
}

// New API controls, not claimed as original defect witnesses.
extension FollowEffectCommitTests {
    @Test func successfulLeaseCopyCannotCommitTwice() async throws {
        try await withEffectContext { c in
            let item = try await c.seed(1)
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            try await c.receive(item)
            let lease = try #require(await c.platform.lastWriteLease), copy = lease
            var extra = 0
            #expect(copy.commit { extra += 1 } == .rejected)
            #expect(lease.commit { extra += 1 } == .rejected)
            #expect(extra == 0)
            #expect(await c.platform.writeResults == [.committed])
            #expect(await c.platform.publications == [item.1.data])
        }
    }
    @Test func thrownNativeFailureConsumesLeaseWithoutPublication() async throws {
        try await withEffectContext { c in
            let item = try await c.seed(1)
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            await c.platform.configure(fail: true)
            await #expect(throws: AgentError.storage) { try await c.receive(item) }
            let lease = try #require(await c.platform.lastWriteLease)
            var extra = 0
            #expect(lease.commit { extra += 1 } == .rejected)
            #expect(extra == 0)
            #expect(await c.platform.publications.isEmpty)
        }
    }
    @Test func refusalFencesBeforePersistenceCompletes() async throws {
        try await withEffectContext { c in
            let item = try await c.seed(1), native = FollowProofLatch(), store = FollowProofLatch()
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            await c.platform.configure(write: native)
            let receive = Task { try await c.receive(item) }
            await native.entered.wait()
            let schedule = FollowProofSchedule([(.permissionWriteWillStart(.refused), store)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let refusal = Task { try await c.follow.setPermission(.refused, deviceID: c.sender) }
            await store.entered.wait()
            await native.released.fire()
            let received = await receive.result
            #expect(await c.platform.publications.isEmpty)
            #expect(await c.platform.writeResults == [.rejected])
            await store.released.fire()
            let refused = await refusal.result
            await c.follow.setProofHookForTesting(nil)
            try received.get(); try refused.get()
        }
    }
}
