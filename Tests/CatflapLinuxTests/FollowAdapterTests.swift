import CGtk
import CAdwaita
import Foundation
import Testing
@testable import CatflapCore
@testable import CatflapLinux

private final class NativeClock: TransferClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date()
    func now() -> Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}
private final class NativeOwnedTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []
    func capture(_ task: Task<Void, Never>) { lock.withLock { tasks.append(task) } }
    func close() async {
        let all = lock.withLock { defer { tasks = [] }; return tasks }
        for task in all { task.cancel() }
        for task in all { await task.value }
    }
}
private final class NativeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Owns one private surface; no environment-enabled empty pass or synthetic adapter.
@Suite(.serialized, .timeLimit(.minutes(5))) struct FollowAdapterTests {
    @Test(.enabled(if: FollowNativeSession.runnable, "CI=true: no Xvfb with xclip or nested KWin installed"))
    func nativeClipboardPromptTypedURIAndQueuedShutdown() async throws {
        if ProcessInfo.processInfo.environment["CATFLAP_FOLLOW_NATIVE_CHILD"] == "1" {
            let session = try FollowNativeSession(attached: ProcessInfo.processInfo.environment)
            // Refuse handler registration unless GLib's cached paths are private too.
            try #require(String(cString: g_get_home_dir()) == session.root.appendingPathComponent("home").path)
            try #require(String(cString: g_get_user_config_dir()) == session.root.appendingPathComponent("config").path)
            try #require(String(cString: g_get_user_data_dir()) == session.root.appendingPathComponent("share").path)
            do { try await exercise(session) } catch { try await session.closeReaders(); throw error }
            try await session.closeReaders()
            try Data("completed".utf8).write(to: session.root.appendingPathComponent("native-finished"))
        } else {
            let session = try FollowNativeSession()
            do { try await session.start(); try await session.runTestChild() }
            catch {
                let original = error
                do { try await session.close() } catch { throw FollowNativeSession.Failure.nativeAndCleanup }
                throw original
            }
            try await session.close()
        }
    }
    private func exercise(_ session: FollowNativeSession) async throws {
        let runtime = try AgentRuntime(paths: AgentPaths(directory: session.root.appendingPathComponent("data")))
        let inbox = try TransferInbox(directory: session.root.appendingPathComponent("inbox"))
        let store = await runtime.store
        let transfers = TransferService(store: store, inbox: inbox)
        let clock = NativeClock(), timers = NativeOwnedTasks()
        let follow = FollowService(store: store, transfers: transfers, clock: clock)
        await transfers.setMemoryTaskCaptureForTesting { timers.capture($0) }
        let loop = try #require(await GtkLoop.start())
        let publisher = try #require(await loop.perform { LinuxClipboardPublisher(loop: loop) })
        let tasks = FollowEffectTasks()
        let adapter = LinuxFollowAdapter(loop: loop, follow: follow, runtime: runtime, tasks: tasks, publisher: publisher)
        let writer = ClipboardWriter(follow: follow, runtime: runtime, loop: loop, tasks: tasks, publisher: publisher)
        await follow.setPlatform(adapter)
        do {
            try session.stage("gtk")
            try await effects(session, follow, adapter, writer, loop, transfers, clock)
        } catch {
            await follow.drain(); await timers.close(); await transfers.stop(); await loop.perform { publisher.close() }; await loop.stop(); await runtime.stop()
            throw error
        }
        await follow.drain(); await timers.close(); await transfers.stop()
        let publication = try #require(await loop.perform { publisher.close(); return publisher.snapshot })
        #expect(publication["offers"] == 0 && publication["transfers"] == 0 && publication["fds"] == 0 && publication["timer"] == 0 && publication["closed"] == 1)
        #expect(await loop.perform { adapter.prompts.count } == 0)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        #expect(loop.enqueue { entered.signal(); release.wait() })
        try await FollowNativeSession.thread { entered.wait() }
        let count = NativeCount()
        for _ in 0..<64 { #expect(loop.enqueue { count.increment() }) }
        let jobs = (0..<16).map { n in Task { await loop.perform { n } } }
        let closing = Task { await loop.stop() }
        var rejected = false
        for _ in 0..<10000 {
            if !loop.enqueue({}) { rejected = true; break }
            await Task.yield()
        }
        release.signal()
        await closing.value
        for job in jobs { _ = await job.value }
        #expect(rejected)
        #expect(count.value == 64)
        #expect(await loop.perform { 7 } == nil)
        await runtime.stop()
        try JSONEncoder().encode(publication).write(to: session.root.appendingPathComponent("publisher-diagnostic.json"))
        try session.stage("drained")
    }
    private func effects(_ session: FollowNativeSession, _ follow: FollowService, _ adapter: LinuxFollowAdapter,
                         _ writer: ClipboardWriter, _ loop: GtkLoop, _ transfers: TransferService, _ clock: NativeClock) async throws {
        try await NativePublisherChecks.protectedOffers(session, follow: follow, writer: writer, loop: loop)
        let device = "synthetic-native-peer"
        try await follow.setPermission(.allowed, deviceID: device)
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10]) + Data(repeating: 0, count: 24)
        let jpeg = Data([255, 216, 255, 224]) + Data(repeating: 0, count: 24)
        let contents: [ClipboardContent] = [.text("synthetic native kept"),
            .init(kind: .url, data: Data("https://example.invalid/native".utf8)),
            .init(kind: .image, data: png, mime: "image/png"), .init(kind: .image, data: jpeg, mime: "image/jpeg")]
        for (n, content) in contents.enumerated() {
            var row = TransferRecord(id: "native-\(n)", deviceID: device, direction: "received", kind: content.kind == .image ? "file" : "text",
                size: Int64(content.data.count), status: "ok", keep: true)
            row.intent = "follow"; row.clipKind = content.kind.rawValue
            try await transfers.history.save(row)
            try await follow.received(deviceID: device, id: row.id, content: content, keep: true, intent: "follow")
            let mime = content.kind == .image ? content.mime! : content.kind == .url ? "text/uri-list" : "text/plain;charset=utf-8"
            #expect(try await session.read(mime) == content.data)
            let origin = try JSONDecoder().decode(ClipboardOrigin.self, from: await session.read(ClipboardOrigin.linuxType))
            #expect(origin.deviceID == device && origin.keep)
            let saved = try #require(await transfers.history.record(deviceID: device, id: row.id))
            #expect(content.kind == .image ? saved.path != nil : saved.text != nil)
            try session.stage(["clipboard-text", "clipboard-url", "clipboard-png", "clipboard-jpeg"][n])
        }
        let markerSupported = gdk_intern_mime_type(ClipboardWriter.secretMarker) != nil
        session.privacy.markerSupported = markerSupported
        session.privacy.remoteCall = .running
        try session.savePrivacy()
        var refusedUnprotectedWrite = false
        do {
            try await follow.received(deviceID: device, id: "unkept", content: .text("synthetic native unkept"), keep: false, intent: "follow")
            session.privacy.remoteCall = .returned
        } catch {
            switch error as? LinuxFollowFailure {
            case .some(.failed): session.privacy.remoteCall = .linuxFailure
            case .some(.partialOrUncertain): session.privacy.remoteCall = .partialOrUncertain
            case .none: session.privacy.remoteCall = .otherError
            }
            try session.savePrivacy()
            guard !markerSupported else { throw error }
            refusedUnprotectedWrite = true
            session.privacy.refusedUnprotectedWrite = true
            session.privacy.safetyBranch = .entered
            try session.savePrivacy()
            // This is a safety proof, not acceptance of the missing native feature below.
            let priorJPEG = try await session.read("image/jpeg", diagnostic: .priorJPEG)
            session.privacy.priorJPEGChecked = true
            session.privacy.priorJPEGPreserved = priorJPEG == jpeg
            try session.savePrivacy()
            #expect(priorJPEG == jpeg)
            let priorData = try await session.read(ClipboardOrigin.linuxType, diagnostic: .priorOrigin)
            session.privacy.priorOriginDecode = .running
            try session.savePrivacy()
            let prior: ClipboardOrigin
            do { prior = try JSONDecoder().decode(ClipboardOrigin.self, from: priorData) }
            catch { session.privacy.priorOriginDecode = .decodeFailure; try session.savePrivacy(); throw error }
            session.privacy.priorOriginDecode = .decoded
            session.privacy.priorOriginChecked = true
            session.privacy.priorOriginKept = prior.keep
            session.privacy.priorOriginDeviceMatches = prior.deviceID == device
            session.privacy.localSecretCopy = .running
            try session.savePrivacy()
            #expect(prior.keep)
            let localCopy = await loop.perform { writer.set(text: "synthetic private local", secret: true, lease: follow.admitLocalCopy()) }
            session.privacy.localSecretCopy = localCopy == nil ? .loopClosed : localCopy == true ? .copyCommitted : .copyRejected
            try session.savePrivacy()
            #expect(localCopy == false)
            let afterLocalJPEG = try await session.read("image/jpeg", diagnostic: .afterLocalJPEG)
            session.privacy.afterLocalJPEGChecked = true
            session.privacy.afterLocalJPEGPreserved = afterLocalJPEG == jpeg
            session.privacy.safetyBranch = .completed
            try session.savePrivacy()
            #expect(afterLocalJPEG == jpeg)
        }
        try session.savePrivacy()
        let marker = try await session.read(ClipboardWriter.secretMarker, diagnostic: .marker)
        #expect(marker == Data("secret".utf8))
        if !refusedUnprotectedWrite {
            let unkept = try JSONDecoder().decode(ClipboardOrigin.self, from: await session.read(ClipboardOrigin.linuxType))
            #expect(!unkept.keep)
        }
        try session.stage("secret")
        let old = follow.admitLocalCopy(), new = follow.admitLocalCopy()
        #expect(await loop.perform { writer.set(text: "synthetic current local", secret: false, lease: new) } == true)
        #expect(await loop.perform { writer.set(text: "synthetic stale local", secret: false, lease: old) } == false)
        #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic current local".utf8))
        try await follow.setPermission(.refused, deviceID: device)
        try await follow.received(deviceID: device, id: "refused", content: .text("synthetic refused"), keep: true, intent: "follow")
        #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic current local".utf8))
        try session.stage("ordering")
        try await follow.setPermission(.unset, deviceID: device)
        try await follow.received(deviceID: device, id: "question", content: .text("synthetic question"), keep: true, intent: "follow")
        #expect(await loop.perform { adapter.prompts.count } == 1)
        let question = try #require(await follow.prompts().first)
        try await follow.answer(id: question.id, allow: true)
        _ = await loop.perform {}
        #expect(await loop.perform { adapter.prompts.count } == 0)
        #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic question".utf8))
        try await follow.received(deviceID: device, id: "open-a", content: .text("https://example.invalid/a"), keep: false, intent: "open")
        try await follow.received(deviceID: device, id: "open-b", content: .text("https://example.invalid/b"), keep: false, intent: "open")
        _ = await loop.perform {}
        #expect(await loop.perform { adapter.prompts.count } == 1)
        clock.advance(601); await follow.expire()
        _ = await loop.perform {}
        #expect(await loop.perform { adapter.prompts.count } == 0)
        try session.stage("prompts")
        // A prompt id shown again under a new lifetime replaces its window; the old one is
        // destroyed rather than left open, uncloseable and out of every retire's reach.
        let reusing = FollowPromptController(follow: follow, tasks: FollowEffectTasks())
        let reused = FollowPrompt(id: "synthetic-reused", deviceID: device, kind: "follow", expiresAt: Date().addingTimeInterval(600), url: nil)
        let toplevels: @Sendable () -> UInt32 = { g_list_model_get_n_items(gtk_window_get_toplevels()) }
        let windowsBefore = try #require(await loop.perform { toplevels() })
        let firstLease = follow.admitLocalCopy()
        #expect(await loop.perform { reusing.present(reused, name: "Synthetic", lease: firstLease) } == .committed)
        let oldLifetime = follow.admitLocalCopy().lifetimeID
        await follow.setPlatform(nil)
        #expect(follow.admitLocalCopy().commit {} == .rejected)
        await follow.setPlatform(adapter)
        #expect(follow.admitLocalCopy().lifetimeID != oldLifetime)
        let secondLease = follow.admitLocalCopy()
        #expect(secondLease.lifetimeID != firstLease.lifetimeID)
        #expect(await loop.perform { reusing.present(reused, name: "Synthetic", lease: secondLease) } == .committed)
        #expect(await loop.perform { reusing.count == 1 && toplevels() == windowsBefore + 1 } == true)
        await loop.perform { reusing.retire(secondLease.lifetimeID) }
        #expect(await loop.perform { reusing.count == 0 && toplevels() == windowsBefore } == true)
        let handler = session.root.appendingPathComponent("uri-handler.py"), output = session.root.appendingPathComponent("uri-receipt")
        try "import pathlib,sys\npathlib.Path(\(String(reflecting: output.path))).write_text(sys.argv[1])\n".write(to: handler, atomically: true, encoding: .utf8)
        let command = "/usr/bin/python3 " + handler.path + " %u"
        #expect(await loop.perform {
            var error: UnsafeMutablePointer<GError>?
            guard let app = g_app_info_create_from_commandline(command, "Catflap private native proof", GAppInfoCreateFlags(rawValue: 2), &error) else {
                if let error { g_error_free(error) }; return false
            }
            defer { g_object_unref(UnsafeMutableRawPointer(app)) }
            let ok = g_app_info_set_as_default_for_type(app, "x-scheme-handler/https", &error)
            if let error { g_error_free(error) }
            return ok != 0
        } == true)
        try session.stage("handler")
        try await follow.setOpenPolicy(.always, deviceID: device)
        try await follow.received(deviceID: device, id: "actual-open", content: .text("https://example.invalid/native-proof"), keep: false, intent: "open")
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !FileManager.default.fileExists(atPath: output.path) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try String(contentsOf: output, encoding: .utf8) == "https://example.invalid/native-proof")
        try session.stage("uri")
    }
}
