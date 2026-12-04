import Foundation

/// A single TLS relay on its standard ports. Never accept URL credentials, address overrides,
/// custom certificate names or tailcat's test-only TLS switches from a pairing code.
public struct SelfHostedRelay: Sendable, Equatable, CustomStringConvertible {
    public let hostname: String
    public var description: String { "SelfHostedRelay(<redacted>)" }

    public init?(hostname: String) {
        let bytes = hostname.utf8
        guard !bytes.isEmpty, bytes.count <= 253, bytes.allSatisfy({ $0 < 128 }) else { return nil }
        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.last?.contains(where: { $0.isLetter }) == true,
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
              }) else { return nil }
        self.hostname = hostname.lowercased()
    }

    public var region: TailcatRegion {
        // The native server requires nonzero IDs even though tailcat strips them on the wire.
        // Hostnames admitted above contain no JSON metacharacters.
        .record(#"{"RegionID":1,"RegionCode":"1","RegionName":"","Nodes":[{"Name":"\#(hostname)","RegionID":1,"HostName":"\#(hostname)"}]}"#)
    }

    public func admits(address: String) -> Bool {
        // An alternate address, port, or TLS setting changes the endpoint even on a node
        // whose HostName matches. Compare the whole normalized region the native ABI parsed.
        guard case .record(let embedded) = TailcatServer.region(of: address),
              case .record(let configured) = region,
              let actual = try? JSONSerialization.jsonObject(with: Data(embedded.utf8)) as? NSDictionary,
              let expected = try? JSONSerialization.jsonObject(with: Data(configured.utf8)) as? NSDictionary
        else { return false }
        return actual.isEqual(expected)
    }
}
