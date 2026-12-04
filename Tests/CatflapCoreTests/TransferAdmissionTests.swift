import CatflapCore
import Foundation
import Testing

/// An explicit EOF/handler barrier. No elapsed-time assertion decides admission.
private actor AdmissionBarrier {
    private var arrived = 0
    private var released = false
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var releases: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        arrived += 1
        arrivals.forEach { $0.resume() }; arrivals.removeAll()
        if !released { await withCheckedContinuation { releases.append($0) } }
    }
    func waitForArrival(count: Int = 1) async {
        while arrived < count && !released { await withCheckedContinuation { arrivals.append($0) } }
    }
    func release() {
        released = true
        arrivals.forEach { $0.resume() }; arrivals.removeAll()
        releases.forEach { $0.resume() }; releases.removeAll()
    }
    var isBlocked: Bool { arrived > 0 && !released }
}

/// One reader per direction; close wakes the reader. No unowned timeout tasks.
private actor AdmissionBytes {
    private var bytes = Data()
    private var closed = false
    private var waiter: CheckedContinuation<Void, Never>?
    func append(_ data: Data) throws {
        guard !closed else { throw WireError.closed }
        bytes.append(data); waiter?.resume(); waiter = nil
    }
    func read(_ count: Int) async -> Data? {
        while bytes.isEmpty && !closed { await withCheckedContinuation { waiter = $0 } }
        guard !bytes.isEmpty else { return nil }
        let chunk = Data(bytes.prefix(count)); bytes.removeFirst(chunk.count)
        return chunk
    }
    func close() { closed = true; waiter?.resume(); waiter = nil }
}

private struct AdmissionEnd: WireTransport {
    let incoming: AdmissionBytes
    let outgoing: AdmissionBytes
    func read(upTo count: Int, timeout: Duration?) async throws -> Data? { await incoming.read(count) }
    func write(_ data: Data, timeout: Duration?) async throws { try await outgoing.append(data) }
    func closeWrite(timeout: Duration?) async throws { await outgoing.close() }
    func close() async { await outgoing.close(); await incoming.close() }
}

/// Only the receiver's read after its half-close waits at the test-owned EOF barrier.
/// The fixture watchdog bounds this seam; it does not shorten a production timeout.
private actor AdmissionReceiver: WireTransport {
    let end: AdmissionEnd
    let eof = AdmissionBarrier()
    private var halfClosed = false
    private var failAck: Bool
    private(set) var ackFailed = false
    private(set) var closeCount = 0
    init(_ end: AdmissionEnd, failAck: Bool) { self.end = end; self.failAck = failAck }
    func read(upTo count: Int, timeout: Duration?) async throws -> Data? {
        if halfClosed { await eof.hold() }
        return try await end.read(upTo: count, timeout: timeout)
    }
    func write(_ data: Data, timeout: Duration?) async throws {
        if failAck {
            var decoder = FrameDecoder(); decoder.append(data)
            if try decoder.next()?.type == TransferAck.type {
                failAck = false; ackFailed = true
                throw WireError.closed
            }
        }
        try await end.write(data, timeout: timeout)
    }
    func closeWrite(timeout: Duration?) async throws {
        halfClosed = true
        try await end.closeWrite(timeout: timeout)
    }
    func close() async { closeCount += 1; await eof.release(); await end.close() }
}

private struct AdmissionSession: Sendable {
    let sender: WireConnection
    let receiver: AdmissionReceiver
    let task: Task<Void, Never>
    func release() async {
        await receiver.eof.release()
        await sender.close()
    }
}

/// Retain all receive handles before any protocol operation. Both error and success teardown
/// open every barrier, close endpoints, join receives and watchdog, then remove the fixture.
private actor AdmissionFixture {
    let fixture: TransferFixture
    private var sessions: [AdmissionSession] = []
    private var handlers: [AdmissionBarrier] = []
    private var watchdog: Task<Void, Never>?
    private var timedOut = false
    private var joined = 0
    init() throws { fixture = try TransferFixture() }
    func startWatchdog() {
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            await self?.expire()
        }
    }
    private func expire() async { timedOut = true; await releaseAll() }
    func session(failAck: Bool = false) -> AdmissionSession {
        let ab = AdmissionBytes(), ba = AdmissionBytes()
        let receiver = AdmissionReceiver(AdmissionEnd(incoming: ab, outgoing: ba), failAck: failAck)
        let service = fixture.service
        let task = Task { await service.receive(deviceID: "admission-peer", connection: WireConnection(receiver)) }
        let session = AdmissionSession(sender: WireConnection(AdmissionEnd(incoming: ba, outgoing: ab)), receiver: receiver, task: task)
        sessions.append(session)
        return session
    }
    func holdHandlers() async -> AdmissionBarrier {
        let barrier = AdmissionBarrier(); handlers.append(barrier)
        await fixture.service.setReceivedHandler { _, _, _, _, _ in await barrier.hold() }
        return barrier
    }
    private func releaseAll() async {
        for barrier in handlers { await barrier.release() }
        for session in sessions { await session.release() }
    }
    func cleanup() async throws {
        watchdog?.cancel()
        await releaseAll()
        for session in sessions {
            session.task.cancel()
            await session.task.value
            joined += 1
            #expect(await session.receiver.closeCount == 1, "WireConnection closes its transport exactly once")
        }
        await watchdog?.value
        #expect(!timedOut, "admission fixture watchdog fired, not a behavioral red")
        #expect(joined == sessions.count, "all retained receive tasks joined before fixture removal")
        await fixture.service.setReceivedHandler(nil)
        try FileManager.default.removeItem(at: fixture.directory)
    }
}

private func withAdmissionFixture(_ body: (AdmissionFixture, TransferFixture) async throws -> Void) async throws {
    let owner = try AdmissionFixture()
    await owner.startWatchdog()
    do { try await body(owner, owner.fixture) }
    catch { try await owner.cleanup(); throw error }
    try await owner.cleanup()
}

private func admissionOffer(_ session: AdmissionSession, id: String, intent: String = "deliver") async throws -> WireFrame {
    let bytes = Data("https://example.invalid/admission".utf8)
    try await session.sender.send(TransferOffer(id: id, kind: "text", name: "", size: Int64(bytes.count), mime: "text/plain",
                                              sha256: transferHash(bytes), intent: intent, clipKind: intent == "follow" ? "text" : nil))
    return try #require(try await session.sender.readFrame(timeout: .seconds(30)))
}
private func admissionBody(_ session: AdmissionSession) async throws {
    let bytes = Data("https://example.invalid/admission".utf8)
    try await session.sender.write(bytes)
    try await session.sender.send(TransferDone(sha256: transferHash(bytes)))
}
private func admissionComplete(_ session: AdmissionSession, id: String, intent: String = "deliver") async throws {
    let response = try await admissionOffer(session, id: id, intent: intent)
    // The intended pre-fix red: public reject/busy, not timeout or private active-count state.
    #expect(response.type == TransferAccept.type, "a distinct offer must be accepted while completed receives still drain")
    guard response.type == TransferAccept.type else {
        let checked1 = try response.decode(TransferReject.self).reason == .busy
        #expect(checked1)
        throw AdmissionFailure.refused
    }
    let checked2 = try response.decode(TransferAccept.self).offset == 0
    #expect(checked2)
    try await admissionBody(session)
    let ack = try #require(try await session.sender.readFrame(timeout: .seconds(30)))
    #expect(ack.type == TransferAck.type)
    _ = try ack.decode(TransferAck.self)
}
private enum AdmissionFailure: Error { case refused }

@Suite(.serialized) struct TransferAdmissionTests {
    @Test(arguments: ["deliver", "follow", "open"])
    func completedReceivesReleaseAdmissionBeforeEOF(intent: String) async throws {
        try await withAdmissionFixture { owner, f in
            #expect(TransferLimits().receivesPerDevice == 2)
            let first = await owner.session(), second = await owner.session()
            try await admissionComplete(first, id: "first", intent: intent)
            try await admissionComplete(second, id: "second", intent: intent)
            await first.receiver.eof.waitForArrival(); await second.receiver.eof.waitForArrival()
            #expect(await first.receiver.eof.isBlocked)
            #expect(await second.receiver.eof.isBlocked)
            let third = await owner.session()
            try await admissionComplete(third, id: "third", intent: intent)
            let checked3 = try await f.service.status(deviceID: "admission-peer", id: "third")?.status == "ok"
            #expect(checked3)
            #expect(await first.receiver.eof.isBlocked, "third ACK preceded release of first EOF")
            #expect(await second.receiver.eof.isBlocked, "third ACK preceded release of second EOF")
            let checked4 = try await f.service.history.rows().count == 3
            #expect(checked4)
        }
    }

    @Test func uncommittedPayloadsKeepCapacityAndSameIDProtection() async throws {
        try await withAdmissionFixture { owner, f in
            let first = await owner.session()
            let checked5 = try await admissionOffer(first, id: "first").type == TransferAccept.type
            #expect(checked5)
            let same = await owner.session()
            let checked6 = try await admissionOffer(same, id: "first").decode(TransferReject.self).reason == .busy
            #expect(checked6)
            let second = await owner.session()
            let checked7 = try await admissionOffer(second, id: "second").type == TransferAccept.type
            #expect(checked7)
            let third = await owner.session()
            let checked8 = try await admissionOffer(third, id: "third").decode(TransferReject.self).reason == .busy
            #expect(checked8)
            let checked9 = try await f.service.status(deviceID: "admission-peer", id: "first")?.status == "receiving"
            #expect(checked9)
            let checked10 = try await f.service.status(deviceID: "admission-peer", id: "second")?.status == "receiving"
            #expect(checked10)
        }
    }

    @Test func unfinishedHandlersKeepCapacityUntilTheyReturn() async throws {
        try await withAdmissionFixture { owner, f in
            let handlers = await owner.holdHandlers()
            let first = await owner.session(), second = await owner.session()
            let checked11 = try await admissionOffer(first, id: "first").type == TransferAccept.type
            #expect(checked11)
            try await admissionBody(first)
            await handlers.waitForArrival()
            let checked12 = try await admissionOffer(second, id: "second").type == TransferAccept.type
            #expect(checked12)
            try await admissionBody(second)
            await handlers.waitForArrival(count: 2)
            // Both committed receives are still executing their received handlers.
            let third = await owner.session()
            let checked13 = try await admissionOffer(third, id: "third").decode(TransferReject.self).reason == .busy
            #expect(checked13)
            #expect(await handlers.isBlocked)
            await handlers.release()
            let checked14 = try await first.sender.readFrame(timeout: .seconds(30))?.type == TransferAck.type
            #expect(checked14)
            let checked15 = try await second.sender.readFrame(timeout: .seconds(30))?.type == TransferAck.type
            #expect(checked15)
            let after = await owner.session()
            try await admissionComplete(after, id: "after-handlers")
            let checked16 = try await f.service.status(deviceID: "admission-peer", id: "after-handlers")?.status == "ok"
            #expect(checked16)
        }
    }

    @Test func committedDuplicateDuringDrainKeepsOneRow() async throws {
        try await withAdmissionFixture { owner, f in
            let first = await owner.session()
            try await admissionComplete(first, id: "first")
            await first.receiver.eof.waitForArrival()
            let duplicate = await owner.session()
            let checked17 = try await admissionOffer(duplicate, id: "first").decode(TransferReject.self).reason == .duplicate
            #expect(checked17)
            #expect(await first.receiver.eof.isBlocked)
            let checked18 = try await f.service.history.rows().count == 1
            #expect(checked18)
        }
    }

    @Test func ackWriteFailureKeepsCommitAndReleasesAdmission() async throws {
        try await withAdmissionFixture { owner, f in
            let failed = await owner.session(failAck: true)
            let checked19 = try await admissionOffer(failed, id: "failed-ack").type == TransferAccept.type
            #expect(checked19)
            try await admissionBody(failed)
            let checked20 = try await failed.sender.readFrame(timeout: .seconds(30)) == nil
            #expect(checked20)
            await failed.task.value
            #expect(await failed.receiver.ackFailed)
            let checked21 = try await f.service.status(deviceID: "admission-peer", id: "failed-ack")?.status == "ok"
            #expect(checked21)
            let duplicate = await owner.session()
            let checked22 = try await admissionOffer(duplicate, id: "failed-ack").decode(TransferReject.self).reason == .duplicate
            #expect(checked22)
            let first = await owner.session(), second = await owner.session()
            let checked23 = try await admissionOffer(first, id: "new-first").type == TransferAccept.type
            #expect(checked23)
            let checked24 = try await admissionOffer(second, id: "new-second").type == TransferAccept.type
            #expect(checked24)
            let third = await owner.session()
            let checked25 = try await admissionOffer(third, id: "new-third").decode(TransferReject.self).reason == .busy
            #expect(checked25)
            let checked26 = try await f.service.history.rows().filter { $0.status == "ok" }.count == 1
            #expect(checked26)
        }
    }

    @Test func oldDrainCleanupCannotRemoveReadmittedSameID() async throws {
        try await withAdmissionFixture { owner, f in
            let old = await owner.session()
            try await admissionComplete(old, id: "reused")
            await old.receiver.eof.waitForArrival()
            // Model history retention removing a committed ID while its connection drains.
            try await f.store.execute("DELETE FROM history WHERE device_id=? AND id=?", bindings: [.text("admission-peer"), .text("reused")])
            let current = await owner.session()
            let response = try await admissionOffer(current, id: "reused")
            #expect(response.type == TransferAccept.type)
            guard response.type == TransferAccept.type else { throw AdmissionFailure.refused }
            await old.release(); await old.task.value
            let same = await owner.session()
            let checked27 = try await admissionOffer(same, id: "reused").decode(TransferReject.self).reason == .busy
            #expect(checked27)
            let second = await owner.session()
            let checked28 = try await admissionOffer(second, id: "second").type == TransferAccept.type
            #expect(checked28)
            let third = await owner.session()
            let checked29 = try await admissionOffer(third, id: "third").decode(TransferReject.self).reason == .busy
            #expect(checked29)
        }
    }
}
