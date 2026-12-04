#if os(macOS)
import AppKit
@testable import CatflapCore
@testable import CatflapMac
import Foundation
import Testing

/// The Mac Follow adapter against the real core authority, a private named pasteboard and a
/// recording opener: no agent, identity, Keychain, general pasteboard or browser.
@MainActor
private final class Fixture {
    let directory: URL
    let store: Store
    let transfers: TransferService
    let follow: FollowService
    let board: NSPasteboard
    var opened: [URL] = []
    var adapter: MacFollowAdapter!
    init() throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("mf-" + UUID().uuidString.prefix(8))
        store = try Store(paths: AgentPaths(directory: directory))
        transfers = TransferService(store: store, inbox: try TransferInbox(directory: directory.appendingPathComponent("inbox")))
        follow = FollowService(store: store, transfers: transfers)
        board = NSPasteboard(name: NSPasteboard.Name("catflap-follow-test-" + UUID().uuidString))
        adapter = MacFollowAdapter(follow: follow, board: board, deviceName: { _ in "Peer" }) { [unowned self] url in
            opened.append(url); return true
        }
    }
    func attach() async { await follow.setPlatform(adapter) }
    func close() async {
        await follow.drain()
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: directory)
    }
    var origin: ClipboardOrigin? {
        board.data(forType: PasteboardWriter.originType).flatMap { try? JSONDecoder().decode(ClipboardOrigin.self, from: $0) }
    }
    func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

@MainActor
@Suite(.serialized) struct MacFollowAdapterTests {
    @Test func allowedSenderReplacesTheClipboardWithItsOriginFirst() async throws {
        let f = try Fixture(); await f.attach()
        try await f.follow.setPermission(.allowed, deviceID: "peer")
        try await f.follow.received(deviceID: "peer", id: "one", content: .text("followed note"), keep: true, intent: "follow")
        #expect(await f.eventually { f.board.string(forType: .string) == "followed note" })
        let types = f.board.types?.map(\.rawValue) ?? []
        #expect(types.first == ClipboardOrigin.macType)
        #expect(f.origin?.deviceID == "peer" && f.origin?.keep == true)
        #expect(!types.contains(PasteboardWriter.concealedType.rawValue))
        #expect(f.adapter.shownPrompts.isEmpty)
        await f.close()
    }

    @Test func aCopyItsSenderDidNotKeepIsConcealed() async throws {
        let f = try Fixture(); await f.attach()
        try await f.follow.setPermission(.allowed, deviceID: "peer")
        try await f.follow.received(deviceID: "peer", id: "one", content: .text("memory only"), keep: false, intent: "follow")
        #expect(await f.eventually { f.board.string(forType: .string) == "memory only" })
        #expect(f.board.types?.contains(PasteboardWriter.concealedType) == true)
        #expect(f.origin?.keep == false)
        await f.close()
    }

    @Test func anUnknownSenderAsksAndOnlyAnAllowWritesTheHeldCopy() async throws {
        let f = try Fixture(); await f.attach()
        f.board.clearContents(); f.board.setString("mine", forType: .string)
        try await f.follow.received(deviceID: "peer", id: "one", content: .text("from peer"), keep: true, intent: "follow")
        #expect(await f.eventually { f.adapter.shownPrompts.count == 1 })
        #expect(f.board.string(forType: .string) == "mine")
        let prompt = try #require(await f.follow.prompts().first)
        f.adapter.answer(prompt, allow: true, lifetime: try #require(f.adapter.lifetime(of: prompt.id)))
        #expect(f.adapter.shownPrompts.isEmpty)
        #expect(await f.eventually { f.board.string(forType: .string) == "from peer" })
        #expect(try await f.follow.permission(deviceID: "peer") == .allowed)
        await f.close()
    }

    @Test func aRefusalWritesNothingAndClosingTheQuestionRefuses() async throws {
        let f = try Fixture(); await f.attach()
        f.board.clearContents(); f.board.setString("mine", forType: .string)
        try await f.follow.received(deviceID: "peer", id: "one", content: .text("from peer"), keep: true, intent: "follow")
        #expect(await f.eventually { f.adapter.shownPrompts.count == 1 })
        try f.adapter.closeQuestionForTesting(#require(f.adapter.shownPrompts.first))
        #expect(await f.eventually { (try? await f.follow.permission(deviceID: "peer")) == .refused })
        try await Task.sleep(for: .milliseconds(100))
        #expect(f.board.string(forType: .string) == "mine")
        await f.close()
    }

    @Test func aLinkOpensOnlyAfterTheQuestionIsAnsweredAndOnlyOnce() async throws {
        let f = try Fixture(); await f.attach()
        try await f.follow.received(deviceID: "peer", id: "link", content: .text("HTTPS://Example.org:443/a\n"), keep: true, intent: "open")
        #expect(await f.eventually { f.adapter.shownPrompts.count == 1 })
        #expect(f.opened.isEmpty)
        let prompt = try #require(await f.follow.prompts().first)
        f.adapter.answer(prompt, allow: true, lifetime: try #require(f.adapter.lifetime(of: prompt.id)))
        #expect(await f.eventually { f.opened.count == 1 })
        #expect(f.opened.first?.absoluteString == "https://example.org/a")
        try await Task.sleep(for: .milliseconds(100))
        #expect(f.opened.count == 1)
        await f.close()
    }

    @Test func detachingClosesQuestionsAndALateAnswerDoesNothing() async throws {
        let f = try Fixture(); await f.attach()
        try await f.follow.received(deviceID: "peer", id: "link", content: .text("https://example.org/late"), keep: true, intent: "open")
        #expect(await f.eventually { f.adapter.shownPrompts.count == 1 })
        let prompt = try #require(await f.follow.prompts().first)
        let lifetime = try #require(f.adapter.lifetime(of: prompt.id))
        await f.follow.setPlatform(nil)
        #expect(f.adapter.shownPrompts.isEmpty)
        f.adapter.answer(prompt, allow: true, lifetime: lifetime)
        try await Task.sleep(for: .milliseconds(100))
        #expect(f.opened.isEmpty)
        await f.close()
    }

    @Test func aLocalCopyAdmittedAfterAFollowedOneWins() async throws {
        let f = try Fixture(); await f.attach()
        let older = f.follow.admitLocalCopy()
        let newer = f.follow.admitLocalCopy()
        #expect(newer.commit { PasteboardWriter.write(text: "newer", to: f.board) } == .committed)
        #expect(older.commit { PasteboardWriter.write(text: "older", to: f.board) } == .rejected)
        #expect(f.board.string(forType: .string) == "newer")
        await f.close()
    }

    @Test func theWatcherReadsTheOriginFromTheSameCopyAsItsBody() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("catflap-origin-test-" + UUID().uuidString))
        defer { board.releaseGlobally() }
        let source = SystemClipboardSource(board: board)
        let item = try PasteboardWriter.followItem(.text("followed"), origin: ClipboardOrigin(deviceID: "peer", keep: true))
        PasteboardWriter.publish([item], to: board)
        #expect(source.offeredTypes.contains(ClipboardOrigin.macType))
        let marker = try #require(try source.originMarker(limit: 4096))
        #expect(try JSONDecoder().decode(ClipboardOrigin.self, from: marker).deviceID == "peer")
        #expect(try source.content(type: "public.utf8-plain-text", kind: .text, limit: 1024).data == Data("followed".utf8))
        // A followed copy its sender did not keep is concealed: never read at all.
        PasteboardWriter.publish([try PasteboardWriter.followItem(.text("secret"), origin: ClipboardOrigin(deviceID: "peer", keep: false))], to: board)
        #expect(throws: ClipboardReadFailure.self) { _ = try source.originMarker(limit: 4096) }
        // Follow never carries file paths from another machine.
        #expect(throws: FollowWriteFailure.self) { _ = try PasteboardWriter.followItem(.init(kind: .files, data: Data("file:///x".utf8)), origin: ClipboardOrigin(deviceID: "peer", keep: true)) }
    }
}
#endif
