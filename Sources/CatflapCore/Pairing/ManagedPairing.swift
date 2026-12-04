import Crypto
import Foundation
import Tailcat

/// Stored only in the private key backend. No invitation PSK is persisted.
struct ManagedPairingNode: Codable, Sendable, CustomStringConvertible, CustomReflectable {
    let privateKey: String
    let publicKey: String
    var description: String { "ManagedPairingNode(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    private static func raw(_ text: String, prefix: String) -> Data? {
        guard text.utf8.count == prefix.utf8.count + 64, text.hasPrefix(prefix) else { return nil }
        let hex = text.utf8.dropFirst(prefix.utf8.count)
        guard hex.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        func digit(_ ch: UInt8) -> UInt8 { ch <= 57 ? ch - 48 : ch - 87 }
        var bytes = Data(), it = hex.makeIterator()
        while let a = it.next(), let b = it.next() { bytes.append(digit(a) << 4 | digit(b)) }
        return bytes
    }

    static func isPublicKey(_ text: String) -> Bool {
        guard let bytes = raw(text, prefix: "nodekey:") else { return false }
        return bytes.contains { $0 != 0 }
    }

    var isValid: Bool {
        guard let secret = Self.raw(privateKey, prefix: "privkey:"), secret.contains(where: { $0 != 0 }),
              let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret),
              let advertised = Self.raw(publicKey, prefix: "nodekey:") else { return false }
        return key.publicKey.rawRepresentation == advertised
    }

    func serverKeys() throws -> TailcatKeys {
        .init(privateKey: privateKey, publicKey: publicKey, presharedKey: try TailcatKeys.generate().presharedKey)
    }
    var clientKeys: TailcatKeys { .init(privateKey: privateKey, publicKey: publicKey, presharedKey: "") }
}

/// Distinct from a legacy bearer code. The recipient field is public; the address contains
/// the invitation PSK, so the whole code is still sensitive. No private node key on the wire.
struct ManagedPairingCode: Sendable, CustomStringConvertible, CustomReflectable {
    static let prefix = "catflap-managed-pair-1."
    let address: String
    let recipient: String
    init(address: String, recipient: String) { self.address = address; self.recipient = recipient }
    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 16 * 1024, text.hasPrefix(Self.prefix) else { return nil }
        let parts = text.dropFirst(Self.prefix.count).split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, ManagedPairingNode.isPublicKey(String(parts[0])),
              let data = Data(base64Encoded: String(parts[1])), !data.isEmpty,
              let address = String(data: data, encoding: .utf8) else { return nil }
        self.init(address: address, recipient: String(parts[0]))
    }
    var encoded: String { Self.prefix + recipient + "." + Data(address.utf8).base64EncodedString() }
    var description: String { "ManagedPairingCode(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Choose both the listener's single allowed key and the invitation format together.
enum PairingOffer: Sendable {
    case legacy(joiner: TailcatKeys)
    case managed(node: ManagedPairingNode, recipient: String)

    init(identity: DeviceIdentity, recipient: String?) throws {
        switch (identity.pairingNode, recipient) {
        case (nil, nil): self = .legacy(joiner: try .generate())
        case let (node?, recipient?):
            guard identity.selfHostedRelay != nil, ManagedPairingNode.isPublicKey(recipient),
                  ![identity.clientKeys.publicKey, identity.serverKeys.publicKey, node.publicKey].contains(recipient)
            else { throw PairingError.invalidRecipient }
            self = .managed(node: node, recipient: recipient)
        default: throw PairingError.managedRequired
        }
    }
    var allowedClient: String {
        switch self { case .legacy(let key): key.publicKey; case .managed(_, let recipient): recipient }
    }
    func serverKeys() throws -> TailcatKeys {
        switch self { case .legacy: try .generate(); case .managed(let node, _): try node.serverKeys() }
    }
    func code(address: String) -> String {
        switch self {
        case .legacy(let key): PairingCode(address: address, clientKey: key.privateKey).encoded
        case .managed(_, let recipient): ManagedPairingCode(address: address, recipient: recipient).encoded
        }
    }
}
