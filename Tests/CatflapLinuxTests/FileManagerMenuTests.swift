import CatflapCore
@testable import CatflapLinux
import Foundation
import Testing
import Glibc

private enum FileManagerCommandError: Error {
    case timedOut(joined: Bool, forced: Bool)
}

/// Owns its process entirely on a dedicated thread, never a cooperative Swift task.
private func fileManagerCommand(_ executable: String, _ arguments: [String], limit: Double = 15) async throws -> (Int32, Data) {
    try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread {
            do {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try Data().write(to: output)
                let handle = try FileHandle(forWritingTo: output)
                defer {
                    do { try handle.close(); try FileManager.default.removeItem(at: output) }
                    catch { FileHandle.standardError.write(Data("harness-error: manifest output cleanup failed\n".utf8)) }
                }
                process.standardOutput = handle
                process.standardError = FileHandle.nullDevice
                let ended = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in ended.signal() }
                try process.run()
                if ended.wait(timeout: .now() + limit) != .success {
                    if process.isRunning { process.terminate() }
                    var joined = ended.wait(timeout: .now() + 3) == .success
                    let forced = !joined
                    if forced {
                        FileHandle.standardError.write(Data("harness-error: manifest child required SIGKILL\n".utf8))
                        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                        joined = ended.wait(timeout: .now() + 5) == .success
                    }
                    if !joined { FileHandle.standardError.write(Data("harness-error: manifest child could not be joined\n".utf8)) }
                    throw FileManagerCommandError.timedOut(joined: joined, forced: forced)
                }
                let data = try Data(contentsOf: output)
                continuation.resume(returning: (process.terminationStatus, data))
            } catch { continuation.resume(throwing: error) }
        }
    }
}

/// Headless generated-menu and common-manifest tests, not native menu UI acceptance.
struct FileManagerMenuTests {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    @Test func testCommonManifestIncludesAllThreeFileManagersExactlyOnce() async throws {
        let (status, data) = try await fileManagerCommand("/bin/bash", [root.appendingPathComponent("packaging/linux/install.sh").path,
                             "--list", "--prefix", "/usr", "--binary", "/usr/bin/true"])
        #expect(status == 0)
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        for path in ["/usr/share/Thunar/sendto/catflap.desktop",
                     "/usr/share/nemo/actions/catflap.nemo_action",
                     "/usr/share/file-manager/actions/catflap.desktop"] {
            #expect(lines.filter { $0 == path }.count == 1)
        }
    }

    /// Intentional timeout control: proves the same helper joins before propagating.
    @Test func testManifestTimeoutJoinsOwnedChild() async throws {
        do {
            // An explicit TERM-responsive fixture: Swift's worker can inherit a
            // blocked TERM mask, which a plain sleep child inherits unchanged.
            _ = try await fileManagerCommand("/usr/bin/python3", ["-c", "import signal,time; signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM}); time.sleep(30)"], limit: 0.25)
            Issue.record("Synthetic timeout was not observed")
        } catch FileManagerCommandError.timedOut(let joined, let forced) {
            #expect(joined)
            #expect(!forced)
        }
    }

    @Test func testDolphinIncludesFoldersAndKeepsDeviceAndChooserActions() throws {
        let device = DeviceSummary(DeviceRecord(id: "fixture-device", name: "Fixture device",
                                               clientPublicKey: "unused", address: "unused", pairSecret: Data(),
                                               build: "test", pairedAt: Date(), lastSentAt: nil))
        let text = ServiceMenu.contents(devices: [device], executable: "/fixture/bin/catflap")
        #expect(text.contains("MimeType=all/all;"))
        #expect(text.contains("Actions=device0;choose;"))
        #expect(text.contains("[Desktop Action device0]"))
        #expect(text.contains("[Desktop Action choose]"))
        #expect(text.contains("Name=Choose in Catflap…"))
        #expect(text.contains("ui invoke attach %F"))
        #expect(text.contains("send --to fixture-device %f"))
        if let directory = ProcessInfo.processInfo.environment["CATFLAP_FILEMANAGER_MENU_DIR"] {
            let destination = URL(fileURLWithPath: directory)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            for (name, executable) in [("ordinary.desktop", root.appendingPathComponent(".build/debug/catflap").path),
                                       ("quoted.desktop", destination.appendingPathComponent("catflap space 'quote\" $`&;%\\").path)] {
                try ServiceMenu.contents(devices: [device], executable: executable).write(to: destination.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
        }
    }
}
