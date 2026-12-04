import ArgumentParser
import CatflapCore
import Foundation

struct SetRelay: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set-relay", abstract: "Select a self-hosted TLS relay while no device is paired. Stop the agent first.")
    @Argument(help: "DNS hostname of the relay, on the standard TLS port.") var hostname: String
    @Option(name: .long, help: "Agent data directory.") var dataDir: String?

    func run() async throws {
        do {
            let paths = try AgentPaths(directory: URL(fileURLWithPath: dataDir ?? AgentPaths.defaultDirectory.path))
            try await IdentityStore(paths: paths).selectRelay(hostname: hostname)
            print("Relay saved. Set the same relay on the other device before pairing.")
        } catch let error as RelaySelectionError {
            FileHandle.standardError.write(Data((error.rawValue + "\n").utf8))
            throw error == .invalidHostname ? ExitCode.validationFailure : ExitCode.failure
        } catch {
            reportAgentError(error)
            throw ExitCode.failure
        }
    }
}
