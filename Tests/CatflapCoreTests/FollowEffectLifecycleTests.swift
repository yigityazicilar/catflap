import Foundation
import Testing
@testable import CatflapCore

enum EffectTransition: CaseIterable, Sendable { case stop, detach, replace }
enum EffectKind: CaseIterable, Sendable { case clipboard, prompt, open }

@Suite(.timeLimit(.minutes(1))) struct FollowEffectLifecycleTests {
    @Test(arguments: EffectTransition.allCases, EffectKind.allCases)
    func dispatchedEffectCannotMutateAcrossLifetime(transition: EffectTransition, kind: EffectKind) async throws {
        try await withEffectContext { c in
            let gate = FollowProofLatch(), replacement = EffectPlatform(), item = try await c.seed(1)
            switch kind {
            case .clipboard:
                try await c.follow.setPermission(.allowed, deviceID: c.sender)
                await c.platform.configure(write: gate)
            case .prompt: await c.platform.configure(prompt: gate)
            case .open:
                try await c.follow.setOpenPolicy(.always, deviceID: c.sender)
                await c.platform.configure(open: gate)
            }
            try await effectPaused(gate, operation: {
                if kind == .clipboard { try await c.receive(item) } else { try await c.link(1) }
            }) {
                switch transition {
                case .stop: await c.follow.stop()
                case .detach: await c.follow.setPlatform(nil)
                case .replace: await c.follow.setPlatform(replacement)
                }
            }
            #expect(await c.platform.publications.isEmpty)
            #expect(await c.platform.presentations.isEmpty)
            #expect(await c.platform.handoffs.isEmpty)
            #expect(await replacement.publications.isEmpty)
            #expect(await replacement.handoffs.isEmpty)
            #expect(await replacement.presentations.count == (transition == .replace && kind == .prompt ? 1 : 0))
        }
    }
    @Test func queuedOpenPresentationCannotSurviveReplacement() async throws {
        try await withEffectContext { c in
            let gate = FollowProofLatch()
            await c.platform.configure(prompt: gate)
            try await effectPaused(gate, operation: { try await c.link(1) }) { try await c.link(2) }
            let current = try #require(await c.follow.prompts().first)
            #expect(await c.platform.presentations.map(\.id) == [current.id])
            #expect(await c.platform.presentations.map(\.url) == ["https://example.invalid/2"])
        }
    }
    @Test(arguments: ["follow", "open"])
    func queuedPresentationChecksDeadlineAtMutation(kind: String) async throws {
        try await withEffectContext { c in
            let gate = FollowProofLatch(), item = try await c.seed(1)
            await c.platform.configure(prompt: gate)
            try await effectPaused(gate, operation: {
                if kind == "follow" { try await c.receive(item) } else { try await c.link(1) }
            }) { c.clock.advance(601) }
            #expect(await c.platform.presentations.isEmpty)
        }
    }
    @Test func followReplacementKeepsInitialDeadlineAndCurrentQuestion() async throws {
        try await withEffectContext { c in
            let old = try await c.seed(1), new = try await c.seed(2)
            try await c.receive(old)
            let initial = try #require(await c.follow.prompts().first)
            c.clock.advance(300)
            try await c.receive(new)
            let current = try #require(await c.follow.prompts().first)
            #expect(current.id == initial.id && current.expiresAt == initial.expiresAt)
            #expect(await c.platform.presentations.count == 1)
        }
    }
}

extension FollowEffectLifecycleTests {
    @Test func queuedFollowReplacementInvalidatesOldPresentationWithoutExtendingDeadline() async throws {
        try await withEffectContext { c in
            let old = try await c.seed(1), new = try await c.seed(2), gate = FollowProofLatch()
            await c.platform.configure(prompt: gate)
            try await effectPaused(gate, operation: { try await c.receive(old) }) {
                let initial = try #require(await c.follow.prompts().first)
                c.clock.advance(300)
                try await c.receive(new)
                let current = try #require(await c.follow.prompts().first)
                #expect(current.id == initial.id && current.expiresAt == initial.expiresAt)
            }
            #expect(await c.platform.presentations.count == 1)
        }
    }
}
