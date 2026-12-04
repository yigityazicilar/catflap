import ArgumentParser
import CatflapCore
import Foundation

struct MigrateRelay: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "migrate-relay",
        abstract: "Move existing pairs to a self-hosted TLS relay. Stop the local agent first.",
        subcommands: [Select.self, Export.self, Import.self])

    struct Options: ParsableArguments {
        @Option(name: .long, help: "Agent data directory.") var dataDir: String?

        func perform(_ body: (RelayMigration) async throws -> Void) async throws {
            do {
                let directory = dataDir.map { URL(fileURLWithPath: $0) } ?? AgentPaths.defaultDirectory
                try await body(RelayMigration(paths: AgentPaths(directory: directory)))
            } catch let error as RelayMigrationError {
                FileHandle.standardError.write(Data((error.rawValue + "\n").utf8))
                throw ExitCode.failure
            } catch let error as RelaySelectionError {
                FileHandle.standardError.write(Data((error.rawValue + "\n").utf8))
                throw ExitCode.validationFailure
            } catch {
                reportAgentError(error) // Never echo an address, file contents or native diagnostic.
                throw ExitCode.failure
            }
        }
    }

    struct Select: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Switch this paired device's listener. Does not change peer locations.")
        @OptionGroup var options: Options
        @Argument(help: "New relay DNS hostname on the standard TLS port.") var hostname: String
        func run() async throws {
            try await options.perform { try await $0.select(hostname: hostname) }
            print("Local relay saved. Exchange location files with your paired devices.")
        }
    }

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Write this device's encrypted location for one existing peer.")
        @OptionGroup var options: Options
        @Argument(help: "Recipient device ID from catflap devices.") var peer: String
        @Argument(help: "New output filename in a private directory.") var file: String
        func run() async throws {
            try await options.perform { try await $0.exportLocation(for: peer, to: URL(fileURLWithPath: file)) }
            print("Encrypted location exported.")
        }
    }

    struct Import: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Accept a newer authenticated location from one existing peer.")
        @OptionGroup var options: Options
        @Argument(help: "Sender device ID from catflap devices.") var peer: String
        @Argument(help: "Location filename received from the sender.") var file: String
        func run() async throws {
            try await options.perform { try await $0.importLocation(from: URL(fileURLWithPath: file), for: peer) }
            print("Peer location saved.")
        }
    }
}
