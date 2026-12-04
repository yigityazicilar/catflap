import Foundation
import Testing
@testable import CatflapCore

private final class ClosingDialClient: PeerDialClient {
    let closed = AsyncSignal()
    func dialTransport(port: UInt16, timeout: Duration?) async throws -> any WireTransport { throw WireError.timedOut }
    func close() async { await closed.fire() }
}

@Suite(.timeLimit(.minutes(1))) struct PeerOpenUnpairTests {
    /// An Open whose dial was in flight when the device was unpaired is refused and closed,
    /// not handed to its caller after the unpair's sweep of dialed sessions has run.
    @Test func dialInFlightDuringUnpairDoesNotReturnASession() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            let dialing = FollowProofLatch(), client = ClosingDialClient()
            await c.peers.setDialForTesting { device in
                await dialing.pauseOnce()
                return PeerSession(device: device, connection: WireConnection(TransferScript(Data())), client: client)
            }
            let open = Task { try await c.peers.open(deviceID: "peer") }
            await dialing.entered.wait()
            _ = try await c.peers.unpair(deviceID: "peer")
            await dialing.released.fire()
            await #expect(throws: PeerError.self) { _ = try await open.value }
            await client.closed.wait()
            #expect(await c.peers.openConnections(deviceID: "peer") == 0)
            await c.peers.setDialForTesting(nil)
        }
    }
    /// Without an unpair the same seam returns and registers the session.
    @Test func dialWithoutUnpairReturnsTheSession() async throws {
        try await withConsent { c in
            let client = ClosingDialClient()
            await c.peers.setDialForTesting { device in
                PeerSession(device: device, connection: WireConnection(TransferScript(Data())), client: client)
            }
            let session = try await c.peers.open(deviceID: "peer")
            #expect(await c.peers.openConnections(deviceID: "peer") == 1)
            await c.peers.release(session)
            await c.peers.setDialForTesting(nil)
        }
    }
}
