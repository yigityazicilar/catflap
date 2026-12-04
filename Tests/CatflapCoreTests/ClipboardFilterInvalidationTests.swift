import Foundation
import Synchronization
import Testing
@testable import CatflapCore

/// Releases both async reads/commit hooks and the worker's dedicated detector queue.
/// Never blocks Swift's cooperative executor, and release is safe on an error path.
private final class FilterCaptureBarrier: Sendable {
    let entered = AsyncSignal()
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let semaphore = DispatchSemaphore(value: 0)

    init() { (stream, continuation) = AsyncStream<Void>.makeStream() }
    func suspend() async {
        await entered.fire()
        for await _ in stream { break }
    }
    func suspendDetector() {
        Task { await entered.fire() }
        semaphore.wait()
    }
    func release() { continuation.finish(); semaphore.signal() }
}

@Suite struct ClipboardFilterInvalidationTests {
    private enum Stage { case read, detector, commit }

    // The raw value deliberately compiles against the unfixed source, so fail-first
    // evidence is a runtime state failure rather than a missing-enum compiler error.
    private func expectCancelledLatest(_ history: ClipboardHistory) async {
        do {
            _ = try await history.latestItem(wait: .zero)
            Issue.record("A cancelled newest copy must not send an older recorded item")
        } catch let failure as ClipboardFailure {
            #expect(failure != .latestReading, "A filter toggle must terminate latest reading")
            #expect(failure.rawValue == "The last copy was skipped because the secret-filter setting changed. Copy it again to record it.")
        } catch {
            Issue.record("Expected a terminal clipboard cancellation failure")
        }
    }

    /// A completed setter must settle latest before obsolete work is released.
    /// A newer copy, if requested, must survive the obsolete capture's completion.
    private func exerciseSuspendedCapture(_ stage: Stage, enabled: Bool, replace: Bool = false) async throws {
        let f = try ClipboardFixture(); defer { f.cleanup() }
        let barrier = FilterCaptureBarrier(); defer { barrier.release() }
        let armed = Mutex(false)
        let worker = ClipboardFilterWorker { _ in
            if armed.withLock({ $0 }) {
                barrier.suspendDetector()
                return true // A stale positive verdict must not recreate a Keep candidate.
            }
            return false
        }
        let history = ClipboardHistory(store: f.store, filterWorker: worker)
        let old = try await history.ingest(offeredTypes: []) { .text("previous ordinary note") }
        let callbacks = Mutex<[String]>([])
        await history.setRecordedHandler { id, _, _ in callbacks.withLock { $0.append(id) } }
        try await history.setFiltersSecrets(stage == .detector ? true : !enabled)
        if stage == .detector { armed.withLock { $0 = true } }
        if stage == .commit { await history.setBeforeCommit { await barrier.suspend() } }
        let capture = Task {
            try await history.ingest(offeredTypes: []) {
                if stage == .read { await barrier.suspend() }
                return .text("cancelled ordinary note")
            }
        }
        await barrier.entered.wait()
        do {
            await #expect(throws: ClipboardFailure.latestReading) { try await history.latestItem(wait: .zero) }
            if stage == .detector { try await history.setFiltersSecrets(false) }
            try await history.setFiltersSecrets(enabled)
            await expectCancelledLatest(history)
            #expect(try await history.filtersSecrets() == enabled)
            #expect(try await history.items().map(\.id) == [old.id])
            #expect(callbacks.withLock { $0.isEmpty })
            await #expect(throws: ClipboardFailure.noPending) { try await history.keep(id: "cancelled") }
            if replace {
                armed.withLock { $0 = false }
                await history.setBeforeCommit(nil)
                // Images bypass the detector, so even the blocked-worker case can
                // install a newer outcome before the obsolete detector returns.
                let newer = try await history.ingest(offeredTypes: [], kind: .image) {
                    .init(kind: .image, data: Data([1]), mime: "image/png")
                }
                #expect(try await history.latestItem(wait: .zero).id == newer.id)
                barrier.release()
                #expect(try await capture.value.status == "superseded")
                #expect(try await history.latestItem(wait: .zero).id == newer.id)
                #expect(callbacks.withLock { $0 } == [newer.id])
                #expect(try await history.items().count == 2)
            } else {
                barrier.release()
                let result = try await capture.value
                #expect(result.status == "superseded" && result.id == nil && !result.canKeep)
                await expectCancelledLatest(history)
                #expect(try await history.items().map(\.id) == [old.id])
                #expect(callbacks.withLock { $0.isEmpty })
                await #expect(throws: ClipboardFailure.noPending) { try await history.keep(id: "cancelled") }
                armed.withLock { $0 = false }
                await history.setBeforeCommit(nil)
                let next = try await history.ingest(offeredTypes: []) { .text("subsequent ordinary note") }
                #expect(next.status == "stored")
                #expect(try await history.latestItem(wait: .zero).id == next.id)
                #expect(callbacks.withLock { $0 } == [next.id])
                #expect(try await history.items().count == 2)
            }
        } catch {
            armed.withLock { $0 = false }
            barrier.release()
            _ = await capture.result
            throw error
        }
    }

    @Test(arguments: [false, true])
    func toggleDuringReadSettlesLatestBeforeReadReturns(enabled: Bool) async throws {
        try await exerciseSuspendedCapture(.read, enabled: enabled)
    }

    @Test(arguments: [false, true])
    func toggleDuringDetectorSettlesLatestAndDiscardsStaleKeep(enabled: Bool) async throws {
        try await exerciseSuspendedCapture(.detector, enabled: enabled)
    }

    @Test(arguments: [false, true])
    func toggleBeforeCommitSettlesLatestWithoutStoringCancelledCopy(enabled: Bool) async throws {
        try await exerciseSuspendedCapture(.commit, enabled: enabled)
    }

    @Test(arguments: [false, true])
    func newerCopySurvivesCancelledReadCompletion(enabled: Bool) async throws {
        try await exerciseSuspendedCapture(.read, enabled: enabled, replace: true)
    }

    @Test(arguments: [false, true])
    func newerCopySurvivesCancelledDetectorCompletion(enabled: Bool) async throws {
        try await exerciseSuspendedCapture(.detector, enabled: enabled, replace: true)
    }

    @Test(arguments: [false, true])
    func newerCopySurvivesCancelledCommitCompletion(enabled: Bool) async throws {
        try await exerciseSuspendedCapture(.commit, enabled: enabled, replace: true)
    }

    @Test func togglePreservesCompletedLatestAndEmptyHistory() async throws {
        let f = try ClipboardFixture(); defer { f.cleanup() }
        try await f.history.setFiltersSecrets(false)
        await #expect(throws: ClipboardFailure.latestEmpty) { try await f.history.latestItem(wait: .zero) }
        let stored = try await f.history.ingest(offeredTypes: []) { .text("completed ordinary note") }
        for enabled in [true, false] {
            try await f.history.setFiltersSecrets(enabled)
            #expect(try await f.history.latestItem(wait: .zero).id == stored.id)
        }
    }

    @Test func toggleSettlesNotedChangeAndDoesNotOverridePause() async throws {
        let f = try ClipboardFixture(); defer { f.cleanup() }
        await f.history.noteChange()
        try await f.history.setFiltersSecrets(false)
        await expectCancelledLatest(f.history)
        await f.history.noteChange()
        try await f.history.setPaused(true)
        try await f.history.setFiltersSecrets(true)
        await #expect(throws: ClipboardFailure.latestPaused) { try await f.history.latestItem(wait: .zero) }
        try await f.history.setPaused(false)
        await #expect(throws: ClipboardFailure.latestCopiedWhilePaused) { try await f.history.latestItem(wait: .zero) }
    }

    @Test func toggleInvalidatesExistingKeepWithoutResurrectingIt() async throws {
        let f = try ClipboardFixture(); defer { f.cleanup() }
        let history = ClipboardHistory(store: f.store, filterWorker: .init { _ in true })
        let filtered = try await history.ingest(offeredTypes: []) { .text("synthetically rejected note") }
        let id = try #require(filtered.id)
        try await history.setFiltersSecrets(false)
        await #expect(throws: ClipboardFailure.noPending) { try await history.keep(id: id) }
        #expect(try await history.items().isEmpty)
        try await history.setFiltersSecrets(true)
        await #expect(throws: ClipboardFailure.noPending) { try await history.keep(id: id) }
        #expect(try await history.items().isEmpty)
    }

    @Test func cancelledDetectorKeepsOnlyNewestPendingAndNeverRecordsStaleWork() async throws {
        let f = try ClipboardFixture(); defer { f.cleanup() }
        let barrier = FilterCaptureBarrier(); defer { barrier.release() }
        let detections = Mutex(0)
        let worker = ClipboardFilterWorker { _ in
            let first = detections.withLock { count in count += 1; return count == 1 }
            if first { barrier.suspendDetector() }
            return false
        }
        let history = ClipboardHistory(store: f.store, filterWorker: worker)
        let callbacks = Mutex<[String]>([])
        await history.setRecordedHandler { id, _, _ in callbacks.withLock { $0.append(id) } }
        let first = Task { try await history.ingest(offeredTypes: []) { .text("active ordinary note") } }
        await barrier.entered.wait()
        do {
            try await history.setFiltersSecrets(false)
            try await history.setFiltersSecrets(true)
            await expectCancelledLatest(history)
        } catch {
            barrier.release()
            _ = await first.result
            throw error
        }
        let middle = Task { try await history.ingest(offeredTypes: []) { .text("replaced ordinary note") } }
        await worker.waitForPending()
        let newest = Task { try await history.ingest(offeredTypes: []) { .text("newest ordinary note") } }
        // Replacement completes the middle caller without releasing the active detector.
        let middleResult = await middle.result
        do {
            #expect(try middleResult.get().status == "superseded")
            await #expect(throws: ClipboardFailure.latestReading) { try await history.latestItem(wait: .zero) }
            #expect(detections.withLock { $0 } == 1)
            #expect(callbacks.withLock { $0.isEmpty })
            barrier.release()
            #expect(try await first.value.status == "superseded")
            let result = try await newest.value
            #expect(result.status == "stored")
            #expect(try await history.latestItem(wait: .zero).id == result.id)
            #expect(try await history.items().count == 1)
            #expect(callbacks.withLock { $0 } == [result.id])
            #expect(detections.withLock { $0 } == 2)
        } catch {
            barrier.release()
            _ = await first.result
            _ = await newest.result
            throw error
        }
    }
}
