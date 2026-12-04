import CatflapCore
import Foundation
import Testing

/// Actual public CLI/control-boundary regression witnesses. These do not claim
/// native file-manager expansion, transfer completion or panel rendering.
struct FileManagerExecE2E {
    @Test func testSendPreservesRelativeOptionsAndNewlineText() async throws {
        let device = DeviceSummary(DeviceRecord(id: "fixture-device", name: "Fixture", clientPublicKey: "unused", address: "unused", pairSecret: Data(), build: "test", pairedAt: Date(), lastSentAt: nil))
        let double = try RecordingAgentDouble { request in
            request.command == "devices" ? answering([device]) : ControlResponse(error: .unsupported)
        }
        do {
            let file = double.harness.dataDirectory.appendingPathComponent("ordinary.txt")
            let directory = double.harness.dataDirectory.appendingPathComponent("ordinary folder")
            try Data("synthetic".utf8).write(to: file)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let up = String(repeating: "../", count: FileManager.default.currentDirectoryPath.split(separator: "/").count)
            for arguments in [["--file", up + String(file.path.dropFirst())], ["--folder", up + String(directory.path.dropFirst())], ["--text", "first\nsecond"]] {
                let result = try await onThread { try double.harness.command(["send", "--to", "fixture-device"] + arguments) }
                #expect(result.code == 1) // The recording boundary refuses, not a usage error.
            }
            let sent = double.requests.filter { $0.command == "transfers.send" }
            #expect(sent.count == 3)
            #expect(sent.first?.arguments["files"] == file.path)
            #expect(sent.dropFirst().first?.arguments["folders"] == directory.path)
            #expect(sent.last?.arguments["text"] == "first\nsecond")
        } catch { await double.stop(); throw error }
        await double.stop()
    }

    @Test func testAttachRejectsUnsupportedPathsWithoutControlRequests() async throws {
        let double = try RecordingAgentDouble { _ in answering(UIState()) }
        do {
            for path in ["relative.txt", "smb://server/file", "file://remote/file",
                         "/fixture/carriage\rreturn", "/fixture/paragraph\u{2029}separator"] {
                for suffix in [[path], ["--file", path]] {
                    let result = try await onThread { try double.harness.command(["ui", "invoke", "attach"] + suffix) }
                    #expect(result.code == 64)
                }
            }
            #expect(double.requests.isEmpty)
        } catch { await double.stop(); throw error }
        await double.stop()
    }

    @Test func testAttachPreservesAdversarialSelectionOrderAndCardinality() async throws {
        let double = try RecordingAgentDouble { _ in answering(UIState()) }
        do {
            let names = ["space name", "single'quote", "double\"quote", "literal $()`;&|*?", "-dash", "a directory"]
            let paths = names.map { double.harness.dataDirectory.appendingPathComponent($0).path }
            for path in paths.dropLast() { try Data("synthetic".utf8).write(to: URL(fileURLWithPath: path)) }
            try FileManager.default.createDirectory(atPath: paths.last!, withIntermediateDirectories: false)
            let result = try await onThread { try double.harness.command(["ui", "invoke", "attach"] + paths) }
            #expect(result.code == 0)
            let requests = double.requests.filter { $0.command == "ui.invoke" }
            #expect(requests.count == 1)
            #expect(requests.first?.arguments["files"]?.components(separatedBy: "\n") == paths)
        } catch { await double.stop(); throw error }
        await double.stop()
    }

    /// The current Dolphin per-device Exec uses positional `send --to ID %f`, so folders classify.
    /// Positional paths must still not silently split newline filenames.
    @Test func testDolphinDevicePathsRefuseNewlinesBeforeDispatch() async throws {
        let device = DeviceSummary(DeviceRecord(id: "fixture-device", name: "Fixture device",
                                               clientPublicKey: "unused", address: "unused", pairSecret: Data(),
                                               build: "test", pairedAt: Date(), lastSentAt: nil))
        let double = try RecordingAgentDouble { request in
            if request.command == "devices" { return answering([device]) }
            return ControlResponse(error: .unsupported)
        }
        do {
            let path = double.harness.dataDirectory.appendingPathComponent("first\nsecond.txt")
            try Data("synthetic".utf8).write(to: path)
            for arguments in [["send", "--to", "fixture-device", "--file", path.path],
                              ["send", "--to", "fixture-device", path.path]] {
                let result = try await onThread { try double.harness.command(arguments) }
                #expect(result.code == 64)
            }
            let sent = double.requests.filter { $0.command == "transfers.send" }
            #expect(sent.isEmpty)
        } catch {
            await double.stop()
            throw error
        }
        await double.stop()
    }

    @Test func testAttachRefusesNewlinePathsBeforeDispatch() async throws {
        let double = try RecordingAgentDouble { _ in answering(UIState()) }
        do {
            let path = double.harness.dataDirectory.appendingPathComponent("first\nsecond.txt")
            try Data("synthetic".utf8).write(to: path)
            for arguments in [["ui", "invoke", "attach", path.path],
                              ["ui", "invoke", "attach", "--file", path.path]] {
                let result = try await onThread { try double.harness.command(arguments) }
                #expect(result.code == 64)
            }
            #expect(double.requests.filter { $0.command == "ui.invoke" }.isEmpty)
        } catch {
            await double.stop()
            throw error
        }
        await double.stop()
    }
}
