import Foundation
import Testing
@testable import CatflapCore

/// Only the desktop boundary is replaced. Store and transfer retention run normally.
private actor RacePlatform: FollowPlatform {
    // No native resources; synthetic queued work is explicitly owned/drained by the fixture.
    func withdrawPrompt(id: String, lifetime: UUID) async {}
    func retire(lifetime: UUID) async {}
    struct Write: Sendable {
        let content: ClipboardContent
        let origin: ClipboardOrigin
    }
    var writes: [Write] = []
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) async throws -> FollowEffectResult {
        lease.commit { writes.append(Write(content: content, origin: origin)) }
    }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult { lease.commit {} }
    func openURL(_ url: URL, lease: FollowEffectLease) async throws -> FollowEffectResult { lease.commit {} }
    func matches(_ content: ClipboardContent, sender: String, keep: Bool) -> Bool {
        writes.count == 1 && writes[0].content.data == content.data &&
            writes[0].origin.deviceID == sender && writes[0].origin.keep == keep
    }
}

private actor RetentionLatch {
    let entered = AsyncSignal()
    let released = AsyncSignal()
    private var used = false
    func pauseOnce() async {
        guard !used else { return }
        used = true
        await entered.fire()
        await released.wait()
    }
}

private struct RaceContext: Sendable {
    let fixture: TransferFixture
    let service: FollowService
    let platform = RacePlatform()
    let clock = TestClock()
    let sender = UUID().uuidString
    init() throws {
        fixture = try TransferFixture()
        service = FollowService(store: fixture.store, transfers: fixture.service, clock: clock)
    }
    func seed(_ ordinal: Int, keep: Bool = true) async throws -> (String, ClipboardContent) {
        let id = UUID().uuidString
        let content = ClipboardContent.text(String(repeating: "x", count: ordinal))
        var row = TransferRecord(id: id, deviceID: sender, direction: "received", kind: "text",
                                 size: Int64(content.data.count), status: "ok", keep: keep)
        row.intent = "follow"
        row.clipKind = "text"
        try await fixture.service.history.save(row)
        return (id, content)
    }
    func receive(_ item: (String, ClipboardContent), keep: Bool = true) async throws {
        try await service.received(deviceID: sender, id: item.0, content: item.1, keep: keep, intent: "follow")
    }
    func retained(_ item: (String, ClipboardContent)) async throws -> Bool {
        let row = try await fixture.service.status(deviceID: sender, id: item.0)
        return row?.text == String(decoding: item.1.data, as: UTF8.self)
    }
}

private enum RaceOperation: CaseIterable, Sendable { case receive, grant, answer }
private enum Teardown { case stop, detach, reattach }

@Suite struct FollowRaceTests {
    private func withContext(_ body: (RaceContext) async throws -> Void) async throws {
        let context = try RaceContext()
        await context.service.setPlatform(context.platform)
        do {
            try await body(context)
        } catch {
            await context.service.stop()
            context.fixture.cleanup()
            throw error
        }
        await context.service.stop()
        context.fixture.cleanup()
    }

    /// Joining happens before an assertion can unwind fixture cleanup, including errors
    /// in the concurrent control action. There are no sleeps or executor-blocking waits.
    private func paused(_ context: RaceContext, operation: @escaping @Sendable () async throws -> Void,
                        during: () async throws -> Void) async throws {
        let latch = RetentionLatch()
        await context.service.setBeforeRetainForTesting { await latch.pauseOnce() }
        let work = Task { try await operation() }
        await latch.entered.wait()
        do {
            try await during()
        } catch {
            await latch.released.fire()
            _ = await work.result
            await context.service.setBeforeRetainForTesting(nil)
            throw error
        }
        await latch.released.fire()
        let result = await work.result
        await context.service.setBeforeRetainForTesting(nil)
        try result.get()
    }

    private func prepare(_ context: RaceContext, _ operation: RaceOperation,
                         item: (String, ClipboardContent)) async throws -> @Sendable () async throws -> Void {
        if operation == .receive {
            try await context.service.setPermission(.allowed, deviceID: context.sender)
            return { try await context.receive(item) }
        }
        try await context.receive(item)
        if operation == .grant {
            return { try await context.service.setPermission(.allowed, deviceID: context.sender) }
        }
        let prompt = try #require(await context.service.prompts().first)
        return { try await context.service.answer(id: prompt.id, allow: true) }
    }

    /// An answer whose question changed while it was retained is reported, not claimed.
    private func answerSuperseded(_ operation: RaceOperation, _ action: @escaping @Sendable () async throws -> Void) -> @Sendable () async throws -> Void {
        guard operation == .answer else { return action }
        return { await #expect(throws: ClipboardFailure.answerSuperseded) { try await action() } }
    }

    private func revoked(_ operation: RaceOperation, value: FollowPermission, regrant: Bool = false) async throws {
        try await withContext { context in
            let item = try await context.seed(1)
            let action = try await answerSuperseded(operation, prepare(context, operation, item: item))
            try await paused(context, operation: action) {
                try await context.service.setPermission(value, deviceID: context.sender)
                if regrant { try await context.service.setPermission(.allowed, deviceID: context.sender) }
                #expect(await context.platform.writes.isEmpty)
            }
            #expect(await context.platform.writes.isEmpty)
            #expect(try await context.service.permission(deviceID: context.sender) == (regrant ? .allowed : value))
            #expect(try await context.retained(item))
        }
    }

    @Test func receiveCannotWriteAfterRefusal() async throws { try await revoked(.receive, value: .refused) }
    @Test func receiveCannotWriteAfterReset() async throws { try await revoked(.receive, value: .unset) }
    @Test func receiveCannotReuseRegrantedPermission() async throws { try await revoked(.receive, value: .refused, regrant: true) }
    @Test func grantDrainCannotWriteAfterRefusal() async throws { try await revoked(.grant, value: .refused) }
    @Test func grantDrainCannotWriteAfterReset() async throws { try await revoked(.grant, value: .unset) }
    @Test func grantDrainCannotReuseRegrantedPermission() async throws { try await revoked(.grant, value: .refused, regrant: true) }
    @Test func answerCannotOverrideCompletedRefusal() async throws { try await revoked(.answer, value: .refused) }
    @Test func answerCannotOverrideCompletedReset() async throws { try await revoked(.answer, value: .unset) }
    @Test func answerCannotReuseRegrantedPermission() async throws { try await revoked(.answer, value: .refused, regrant: true) }

    private func replacement(_ operation: RaceOperation) async throws {
        try await withContext { context in
            let old = try await context.seed(1), newest = try await context.seed(2)
            let action = try await prepare(context, operation, item: old)
            try await paused(context, operation: action) { try await context.receive(newest) }
            #expect(await context.platform.matches(newest.1, sender: context.sender, keep: true))
            #expect(try await context.retained(old))
            #expect(try await context.retained(newest))
            #expect(await context.service.prompts().isEmpty)
        }
    }
    @Test func answerWritesOnlyNewestArrivalDuringRetention() async throws { try await replacement(.answer) }
    @Test func grantDrainCannotOverwriteNewerArrival() async throws { try await replacement(.grant) }
    @Test func receiveCannotOverwriteNewerArrival() async throws { try await replacement(.receive) }

    private func teardown(_ operation: RaceOperation, transition: Teardown) async throws {
        try await withContext { context in
            let item = try await context.seed(1)
            let action = try await answerSuperseded(operation, prepare(context, operation, item: item))
            try await paused(context, operation: action) {
                if transition == .stop { await context.service.stop() }
                else { await context.service.setPlatform(nil) }
                if transition == .reattach { await context.service.setPlatform(context.platform) }
            }
            #expect(await context.platform.writes.isEmpty)
            // An answer that could not apply leaves its question live, unless the service stopped.
            let live = operation == .answer && transition != .stop
            #expect(await context.service.prompts().count == (live ? 1 : 0))
        }
    }
    @Test func stoppedReceiveHasNoLateEffect() async throws { try await teardown(.receive, transition: .stop) }
    @Test func stoppedGrantHasNoLateEffect() async throws { try await teardown(.grant, transition: .stop) }
    @Test func stoppedAnswerHasNoLateEffect() async throws { try await teardown(.answer, transition: .stop) }
    @Test func detachedReceiveHasNoLateEffect() async throws { try await teardown(.receive, transition: .detach) }
    @Test func detachedGrantHasNoLateEffect() async throws { try await teardown(.grant, transition: .detach) }
    @Test func detachedAnswerHasNoLateEffect() async throws { try await teardown(.answer, transition: .detach) }
    @Test func reattachedReceiveCannotReuseOldAdapterLifetime() async throws { try await teardown(.receive, transition: .reattach) }
    @Test func reattachedGrantCannotReuseOldAdapterLifetime() async throws { try await teardown(.grant, transition: .reattach) }
    @Test func reattachedAnswerCannotReuseOldAdapterLifetime() async throws { try await teardown(.answer, transition: .reattach) }

    @Test func allowedWriteRetainsBodyAndOrigin() async throws {
        try await withContext { context in
            let item = try await context.seed(1)
            try await context.service.setPermission(.allowed, deviceID: context.sender)
            try await context.receive(item)
            #expect(await context.platform.matches(item.1, sender: context.sender, keep: true))
            #expect(try await context.retained(item))
        }
    }
    @Test func refusedAnswerRetainsWithoutWriting() async throws {
        try await withContext { context in
            let item = try await context.seed(1)
            try await context.receive(item)
            let prompt = try #require(await context.service.prompts().first)
            try await context.service.answer(id: prompt.id, allow: false)
            #expect(try await context.retained(item))
            #expect(await context.platform.writes.isEmpty)
        }
    }
    @Test func dontKeepGrantWritesOriginWithoutPersistingBody() async throws {
        try await withContext { context in
            let item = try await context.seed(1, keep: false)
            try await context.receive(item, keep: false)
            try await context.service.setPermission(.allowed, deviceID: context.sender)
            #expect(await context.platform.matches(item.1, sender: context.sender, keep: false))
            let row = try await context.fixture.service.status(deviceID: context.sender, id: item.0)
            #expect(row?.text == nil && row?.path == nil && row?.sha256 == nil)
            let available = try await context.fixture.service.copyText(deviceID: context.sender, id: item.0)
            #expect(available == String(decoding: item.1.data, as: UTF8.self))
        }
    }
    @Test func absentPlatformStillReportsUnsupported() async throws {
        try await withContext { context in
            await context.service.setPlatform(nil)
            try await context.service.setPermission(.allowed, deviceID: context.sender)
            let item = try await context.seed(1)
            await #expect(throws: AgentError.unsupported) { try await context.receive(item) }
        }
    }
    @Test func expiredHeldItemNeverWrites() async throws {
        try await withContext { context in
            let item = try await context.seed(1)
            try await context.receive(item)
            context.clock.advance(601)
            try await context.service.setPermission(.allowed, deviceID: context.sender)
            #expect(await context.platform.writes.isEmpty)
            #expect(try await !context.retained(item))
        }
    }
}
