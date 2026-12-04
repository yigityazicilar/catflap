import ArgumentParser
import CatflapCore
import Foundation

struct RelayKeys: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "relay-keys", abstract: "Print public node keys for relay registration. Stop the agent first.")
    @Option(name: .long, help: "Agent data directory.") var dataDir: String?

    @Flag(name: .long, help: "Enable recipient-bound pairing for the selected relay and create its dedicated node key once.")
    var enrollPairing = false

    func run() throws {
        do {
            let directory = dataDir.map { URL(fileURLWithPath: $0) } ?? AgentPaths.defaultDirectory
            let keys = try IdentityStore(paths: AgentPaths(directory: directory)).relayPublicKeys(enrollPairing: enrollPairing)
            print(try ControlJSON.text(keys))
        } catch let error as PairingError {
            FileHandle.standardError.write(Data(((error.errorDescription ?? "Enrollment failed.") + "\n").utf8))
            throw ExitCode.failure
        } catch {
            reportAgentError(error)
            throw ExitCode.failure
        }
    }
}
