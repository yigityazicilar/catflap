import Foundation
import Testing
@testable import CatflapCore

// Synthetic PNG-signature bytes exercise core framing/retention, not desktop image decoding.
private let proofImage = ClipboardContent(kind: .image,
    data: Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] + Array(repeating: 0x42, count: 40)), mime: "image/png")

private func receiveProofImage(_ c: FollowProofContext, keep: Bool) async throws {
    let runtime = try AgentRuntime(paths: AgentPaths(directory: c.fixture.directory))
    let history = ClipboardHistory(store: c.fixture.store)
    let clipboard = ClipboardService(history: history, transfers: c.fixture.service, store: c.fixture.store, directory: c.fixture.directory)
    await c.follow.install(on: runtime, clipboard: clipboard)
    var bytes = try WireCodec.frame(TransferOffer(id: "synthetic-image", kind: "image", name: "synthetic.png",
        size: Int64(proofImage.data.count), mime: "image/png", keep: keep,
        sha256: transferHash(proofImage.data), intent: "follow", clipKind: "image"))
    bytes.append(proofImage.data)
    bytes.append(try WireCodec.frame(TransferDone(sha256: transferHash(proofImage.data))))
    let script = TransferScript(bytes)
    await c.fixture.service.receive(deviceID: c.sender, connection: WireConnection(script))
    #expect(try await script.frames().map(\.type) == ["accept", "ack"])
}

private func proofInboxEntries(_ c: FollowProofContext) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: c.fixture.inbox.directory.path).sorted()
}
private func proofImageRow(_ c: FollowProofContext) async throws -> TransferRecord {
    try #require(try await c.fixture.service.status(deviceID: c.sender, id: "synthetic-image"))
}
private func expectNoRetainedImage(_ c: FollowProofContext) async throws {
    let row = try await proofImageRow(c)
    #expect(row.status == "ok" && row.intent == "follow" && row.kind == "image")
    #expect(row.path == nil && row.text == nil && row.sha256 == nil && row.targetName == nil)
    #expect(try await c.fixture.service.copyImage(deviceID: c.sender, id: row.id) == nil)
    #expect(try proofInboxEntries(c).isEmpty)
}

private func expectRetainedImage(_ c: FollowProofContext, keep: Bool) async throws {
    let row = try await proofImageRow(c)
    #expect(row.status == "ok" && row.keep == keep)
    let copied = try #require(try await c.fixture.service.copyImage(deviceID: c.sender, id: row.id))
    #expect(copied.data == proofImage.data && copied.mime == proofImage.mime)
    let reloaded = TransferService(store: c.fixture.store, inbox: c.fixture.inbox)
    if keep {
        let path = try #require(row.path)
        let url = URL(fileURLWithPath: path)
        #expect(try Data(contentsOf: url) == proofImage.data)
        #expect(try posixMode(url) == 0o600)
        #expect(row.sha256 == transferHash(proofImage.data))
        #expect(row.targetName == url.lastPathComponent)
        #expect(try proofInboxEntries(c) == [url.lastPathComponent])
        #expect(try await reloaded.copyImage(deviceID: c.sender, id: row.id)?.data == proofImage.data)
    } else {
        #expect(row.path == nil && row.text == nil && row.sha256 == nil && row.targetName == nil)
        #expect(try proofInboxEntries(c).isEmpty)
        #expect(try await reloaded.copyImage(deviceID: c.sender, id: row.id) == nil)
        #expect(try await c.fixture.service.copyImage(deviceID: c.sender, id: row.id, now: Date().addingTimeInterval(601)) == nil)
    }
    #expect(try await c.fixture.store.query("SELECT * FROM parts").isEmpty)
    // A core callback does not itself insert a clipboard capture/history row.
    #expect(try await c.fixture.store.query("SELECT * FROM clipboard").isEmpty)
}

@Suite struct FollowRetentionTests {
    @Test(arguments: [true, false], [true, false])
    func keptAndMemoryOnlyWireImagesWaitForAllowOrRefusal(keep: Bool, allow: Bool) async throws {
        try await withFollowProof { c in
            try await receiveProofImage(c, keep: keep)
            try await expectNoRetainedImage(c)
            #expect(await c.platform.writes.isEmpty)
            #expect(await c.platform.prompts.count == 1)
            for name in ["store.sqlite", "store.sqlite-wal"] {
                let bytes = try Data(contentsOf: c.fixture.directory.appendingPathComponent(name))
                #expect(bytes.range(of: proofImage.data) == nil)
            }
            let prompt = try #require(await c.platform.prompts.first)
            try await c.follow.answer(id: prompt.id, allow: allow)
            try await expectRetainedImage(c, keep: keep)
            #expect(try await c.follow.permission(deviceID: c.sender) == (allow ? .allowed : .refused))
            #expect(await c.follow.prompts().isEmpty)
            if allow { #expect(await c.platform.matches(proofImage, keep: keep)) }
            else { #expect(await c.platform.writes.isEmpty) }
        }
    }

    @Test(arguments: [true, false])
    func wireImageWaitsForInFlightPermissionPersistence(keep: Bool) async throws {
        try await withFollowProof { c in
            let gate = FollowProofLatch()
            let schedule = FollowProofSchedule([(.permissionWriteWillStart(.allowed), gate)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let grant = Task { try await c.follow.setPermission(.allowed, deviceID: c.sender) }
            await gate.entered.wait()
            let receive = Task { try await receiveProofImage(c, keep: keep) }
            await schedule.waitFor(.permissionReadWillWait)
            #expect(await c.platform.writes.isEmpty)
            #expect((try? proofInboxEntries(c).isEmpty) == true)
            #expect((try? await c.fixture.service.copyImage(deviceID: c.sender, id: "synthetic-image")) == nil)
            await gate.released.fire()
            let grantResult = await grant.result, receiveResult = await receive.result
            await c.follow.setProofHookForTesting(nil)
            try grantResult.get(); try receiveResult.get()
            try await expectRetainedImage(c, keep: keep)
            #expect(await c.platform.matches(proofImage, keep: keep))
            #expect(await c.platform.prompts.isEmpty)
        }
    }

    @Test func retentionPrepareFailureKeepsChoiceButNoBodyOrDispatch() async throws {
        try await withFollowProof { c in
            try await receiveProofImage(c, keep: true)
            let blocker = c.fixture.directory.appendingPathComponent("synthetic-not-directory")
            try Data().write(to: blocker)
            try await c.fixture.store.setSetting("inbox", value: blocker.path)
            await #expect(throws: TransferInboxError.notAFolder) {
                try await c.follow.setPermission(.allowed, deviceID: c.sender)
            }
            #expect(try await c.follow.permission(deviceID: c.sender) == .allowed)
            try await expectNoRetainedImage(c)
            #expect(await c.follow.prompts().isEmpty)
            #expect(await c.platform.writes.isEmpty)
        }
    }

    @Test func realPublicationFailureCleansPartAndNeverDispatches() async throws {
        try await withFollowProof { c in
            try await receiveProofImage(c, keep: true)
            // Fill the bounded publication name space. Every real link() gets EEXIST;
            // no production fault hook or replacement inbox implementation is needed.
            let names = ["Clipboard image.png"] + (1..<10_000).map { "Clipboard image (\($0)).png" }
            for name in names {
                let url = c.fixture.inbox.directory.appendingPathComponent(name)
                guard FileManager.default.createFile(atPath: url.path, contents: Data()) else { throw AgentError.storage }
            }
            await #expect(throws: AgentError.storage) {
                try await c.follow.setPermission(.allowed, deviceID: c.sender)
            }
            #expect(try await c.follow.permission(deviceID: c.sender) == .allowed)
            let row = try await proofImageRow(c)
            #expect(row.path == nil && row.sha256 == nil && row.targetName == nil)
            #expect(try await c.fixture.service.copyImage(deviceID: c.sender, id: row.id) == nil)
            #expect(try proofInboxEntries(c) == names.sorted())
            #expect(try !proofInboxEntries(c).contains(where: isRecoveryPart))
            for name in names {
                #expect(try Data(contentsOf: c.fixture.inbox.directory.appendingPathComponent(name)).isEmpty)
            }
            #expect(await c.platform.writes.isEmpty)
        }
    }

    @Test func historyStoreFailureAfterPublicationRemovesBothLinks() async throws {
        try await withFollowProof { c in
            try await receiveProofImage(c, keep: true)
            try await c.fixture.store.execute("""
                CREATE TRIGGER fail_proof_image BEFORE INSERT ON history
                WHEN NEW.path IS NOT NULL
                BEGIN SELECT RAISE(FAIL, 'synthetic failure'); END
                """)
            await #expect(throws: AgentError.storage) {
                try await c.follow.setPermission(.allowed, deviceID: c.sender)
            }
            #expect(try await c.follow.permission(deviceID: c.sender) == .allowed)
            try await expectNoRetainedImage(c)
            #expect(await c.platform.writes.isEmpty)
            #expect(try await c.fixture.store.query("SELECT * FROM parts").isEmpty)
        }
    }

    /// Retaining a kept image checks free space the way an ordinary kept receive does.
    @Test func keptImageRetentionRefusesWithoutFreeSpaceAndWritesNothing() async throws {
        try await withFollowProof { c in
            try await receiveProofImage(c, keep: true)
            let prompt = try #require(await c.platform.prompts.first)
            let limits = await c.fixture.service.limits
            await c.fixture.service.configure(freeBytes: limits.freeReserve + Int64(proofImage.data.count) - 1)
            await #expect(throws: TransferFailure.self) { try await c.follow.answer(id: prompt.id, allow: true) }
            try await expectNoRetainedImage(c)
            #expect(await c.platform.writes.isEmpty)
            // Not lost: the question can be answered once there is room.
            await c.fixture.service.configure(freeBytes: limits.freeReserve + Int64(proofImage.data.count))
            try await c.follow.answer(id: prompt.id, allow: true)
            try await expectRetainedImage(c, keep: true)
        }
    }

    @Test func answerPermissionStoreFailurePreservesAlreadyRetainedBodyWithoutDispatch() async throws {
        try await withFollowProof { c in
            try await receiveProofImage(c, keep: true)
            let prompt = try #require(await c.platform.prompts.first)
            try await c.fixture.store.execute("""
                CREATE TRIGGER fail_proof_permission BEFORE INSERT ON settings
                WHEN NEW.key LIKE 'clipboard.follow_permission.%'
                BEGIN SELECT RAISE(FAIL, 'synthetic failure'); END
                """)
            await #expect(throws: AgentError.storage) { try await c.follow.answer(id: prompt.id, allow: true) }
            // answer retains first: failure is not an invented transaction rollback.
            try await expectRetainedImage(c, keep: true)
            #expect(try await c.follow.permission(deviceID: c.sender) == .unset)
            // The question is not lost with the failed answer: it can be answered again.
            #expect(await c.follow.prompts().map(\.id) == [prompt.id])
            #expect(await c.platform.writes.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func adapterFailureDoesNotRollBackReceiptOrPermission(keep: Bool) async throws {
        try await withFollowProof { c in
            try await receiveProofImage(c, keep: keep)
            await c.platform.configure(failWrite: true)
            await #expect(throws: AgentError.storage) {
                try await c.follow.setPermission(.allowed, deviceID: c.sender)
            }
            #expect(try await c.follow.permission(deviceID: c.sender) == .allowed)
            try await expectRetainedImage(c, keep: keep)
            #expect(await c.platform.writes.isEmpty)
            #expect(await c.follow.prompts().isEmpty)
        }
    }
}
