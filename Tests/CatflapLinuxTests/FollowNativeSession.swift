import Foundation
import Glibc
import Testing

/// Private native effects only. Synchronous child waits run on an owned dedicated thread.
final class FollowNativeSession: @unchecked Sendable {
    enum Failure: Error { case missingSurface, startup, command, timeout, cleanup, nativeAndCleanup }
    /// The surface `init()` would choose is installed: Xvfb with xclip, or a nested KWin.
    static var surfaceInstalled: Bool {
        let files = FileManager.default
        return files.isExecutableFile(atPath: "/usr/bin/Xvfb") ? files.isExecutableFile(atPath: "/usr/bin/xclip")
            : files.isExecutableFile(atPath: "/usr/bin/kwin_wayland")
    }
    /// Like the other desktop tests: skipped only when CI=true and no surface is installed, so a
    /// local run without one still fails rather than passing silently.
    static var runnable: Bool { surfaceInstalled || ProcessInfo.processInfo.environment["CI"] != "true" }
    let root: URL
    let surface: String
    var environment: [String: String]
    private var children: [Process] = []
    private var childStatus: Int32?
    private var childPID: Int32?
    private var childFilter = "FollowAdapterTests"
    private var forcedPIDs: [Int32] = []
    private var stopStates: [[String: String]] = []
    private var starts: [Int32: String] = [:]
    private var programs: [Int32: String] = [:]
    // Diagnostic state contains only finite enums and booleans, never content or error text.
    struct PrivacyDiagnostic: Codable, Sendable {
        enum Outcome: String, Codable, Sendable {
            case notStarted, running, returned, linuxFailure, partialOrUncertain, otherError
            case entered, completed, readerZero, readerNonzero, timeout, launchFailure, dataReadFailure
            case decoded, decodeFailure, loopClosed, copyRejected, copyCommitted
        }
        enum ReaderMessage: String, Codable, Sendable { case none, targetUnavailable, noSelection, displayUnavailable, other }
        var markerSupported = false
        var remoteCall = Outcome.notStarted
        var refusedUnprotectedWrite = false
        var safetyBranch = Outcome.notStarted
        var priorJPEGRead = Outcome.notStarted
        var priorJPEGChecked = false
        var priorJPEGPreserved = false
        var priorOriginRead = Outcome.notStarted
        var priorOriginDecode = Outcome.notStarted
        var priorOriginChecked = false
        var priorOriginKept = false
        var priorOriginDeviceMatches = false
        var localSecretCopy = Outcome.notStarted
        var afterLocalJPEGRead = Outcome.notStarted
        var afterLocalJPEGChecked = false
        var afterLocalJPEGPreserved = false
        var markerRead = Outcome.notStarted
        var markerReaderMessage = ReaderMessage.none
        var markerExactChecked = false
        var markerExact = false
        var markerEmpty = false
    }
    enum LifecycleStep: String, Codable, Sendable { case initialPublish, initialRead, barrierAcknowledged, cachedBeforeClose, closeInvocation, successorBody, successorMarker, finalization }
    enum LifecycleOutcome: String, Codable, Sendable { case entered, returned, exactMatch, mismatch, acknowledged, completed, timeout, readerNonzero, threw }
    private var lifecycle: [String: String] = [:]
    func recordLifecycle(_ step: LifecycleStep, _ outcome: LifecycleOutcome) throws {
        lifecycle[step.rawValue] = outcome.rawValue
        try JSONEncoder().encode(lifecycle).write(to: root.appendingPathComponent("lifecycle-diagnostic.json"), options: .atomic)
    }
    enum PrivacyRead: Sendable { case none, priorJPEG, priorOrigin, afterLocalJPEG, marker }
    var privacy = PrivacyDiagnostic()
    func savePrivacy() throws {
        try JSONEncoder().encode(privacy).write(to: root.appendingPathComponent("secrecy-diagnostic.json"), options: .atomic)
    }
    private func readOutcome(_ step: PrivacyRead, _ outcome: PrivacyDiagnostic.Outcome) throws {
        switch step {
        case .none: return
        case .priorJPEG: privacy.priorJPEGRead = outcome
        case .priorOrigin: privacy.priorOriginRead = outcome
        case .afterLocalJPEG: privacy.afterLocalJPEGRead = outcome
        case .marker: privacy.markerRead = outcome
        }
        try savePrivacy()
    }
    private func metadata(_ pid: Int32) -> [String: String] {
        guard let text = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let end = text.lastIndex(of: ")") else {
            return ["pid": String(pid), "state": "absent"]
        }
        let fields = text[text.index(after: end)...].split(whereSeparator: \.isWhitespace)
        guard fields.count > 19 else { return ["pid": String(pid), "state": "unknown"] }
        var result = ["pid": String(pid), "state": String(fields[0]), "parent": String(fields[1]), "group": String(fields[2]), "session": String(fields[3]), "start_ticks": String(fields[19])]
        if let status = try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8) {
            for line in status.split(separator: "\n") {
                let pair = line.split(separator: ":", maxSplits: 1)
                if pair.count == 2, ["SigBlk", "SigIgn", "SigCgt"].contains(String(pair[0])) {
                    result[String(pair[0])] = pair[1].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return result
    }
    private func isLive(_ data: [String: String]) -> Bool { !["absent", "Z", "X"].contains(data["state"] ?? "unknown") }
    func closeReaders() async throws {
        try await Self.thread { [self] in
            var cleanupFailed = false
            for child in children.reversed() {
                let pid = child.processIdentifier
                var before = metadata(pid)
                before["program"] = programs[pid] ?? "unknown"
                guard isLive(before) else { before["action"] = "no_live_process"; stopStates.append(before); continue }
                guard let owned = starts[pid], before["start_ticks"] == owned else {
                    before["action"] = "identity_not_confirmed"; stopStates.append(before); cleanupFailed = true; continue
                }
                let sent = kill(pid, SIGTERM)
                before["signal"] = "SIGTERM"; before["result"] = String(sent); before["errno"] = sent == 0 ? "0" : String(errno)
                stopStates.append(before)
                let until = Date().addingTimeInterval(8)
                while isLive(metadata(pid)) && Date() < until { Thread.sleep(forTimeInterval: 0.01) }
                var last = metadata(pid)
                if isLive(last), last["start_ticks"] == owned {
                    cleanupFailed = true; forcedPIDs.append(pid)
                    let sent = kill(pid, SIGKILL)
                    last["signal"] = "SIGKILL"; last["result"] = String(sent); last["errno"] = sent == 0 ? "0" : String(errno)
                    stopStates.append(last)
                    let end = Date().addingTimeInterval(8)
                    while isLive(metadata(pid)) && Date() < end { Thread.sleep(forTimeInterval: 0.01) }
                }
                if isLive(metadata(pid)) { cleanupFailed = true }
            }
            if cleanupFailed { throw Failure.cleanup }
        }
    }
    init(attached env: [String: String]) throws {
        guard let path = env["CATFLAP_FOLLOW_NATIVE_ROOT"], let kind = env["CATFLAP_FOLLOW_NATIVE_SURFACE"],
              ["x11", "kwin"].contains(kind) else { throw Failure.startup }
        root = URL(fileURLWithPath: path); surface = kind; environment = env
        guard env["HOME"] == root.appendingPathComponent("home").path,
              env["XDG_CONFIG_HOME"] == root.appendingPathComponent("config").path,
              env["XDG_DATA_HOME"] == root.appendingPathComponent("share").path,
              env["XDG_RUNTIME_DIR"] == root.path,
              env["DBUS_SESSION_BUS_ADDRESS"] == "unix:path=" + root.appendingPathComponent("bus").path,
              FileManager.default.fileExists(atPath: root.appendingPathComponent("owned-session").path) else { throw Failure.startup }
    }
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fn-" + UUID().uuidString.prefix(8))
        surface = FileManager.default.isExecutableFile(atPath: "/usr/bin/Xvfb") ? "x11" : "kwin"
        guard FileManager.default.isExecutableFile(atPath: surface == "x11" ? "/usr/bin/xclip" : "/usr/bin/kwin_wayland") else { throw Failure.missingSurface }
        environment = ["PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "HOME": root.appendingPathComponent("home").path,
            "XDG_RUNTIME_DIR": root.path, "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
            "XDG_DATA_HOME": root.appendingPathComponent("share").path, "XDG_CACHE_HOME": root.appendingPathComponent("cache").path,
            "XDG_STATE_HOME": root.appendingPathComponent("state").path, "TMPDIR": root.path,
            "DBUS_SESSION_BUS_ADDRESS": "unix:path=" + root.appendingPathComponent("bus").path,
            "GTK_A11Y": "none", "GTK_USE_PORTAL": "0", "GSK_RENDERER": "cairo", "QT_QPA_PLATFORM": "offscreen",
            "LIBGL_ALWAYS_SOFTWARE": "1", "KWIN_COMPOSE": "Q"]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for part in ["home", "config", "share/applications", "cache", "state"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(part), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
    static func thread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Thread { continuation.resume(with: Result { try body() }) }.start()
        }
    }
    func start() async throws {
        try await Self.thread { [self] in
            let xml = "<busconfig><type>session</type><listen>\(environment["DBUS_SESSION_BUS_ADDRESS"]!)</listen><policy context=\"default\"><allow send_destination=\"*\"/><allow own=\"*\"/><allow eavesdrop=\"true\"/></policy></busconfig>"
            let config = root.appendingPathComponent("bus.conf")
            try xml.write(to: config, atomically: true, encoding: .utf8)
            let bus = try launch("/usr/bin/dbus-daemon", ["--nofork", "--config-file=" + config.path])
            try waitReady { bus.isRunning && FileManager.default.fileExists(atPath: root.appendingPathComponent("bus").path) }
            if surface == "x11" {
                var cookie = [UInt8](repeating: 0, count: 16)
                for n in cookie.indices { cookie[n] = UInt8.random(in: 0...255) }
                func field(_ value: [UInt8]) -> [UInt8] { [UInt8(value.count >> 8), UInt8(value.count & 255)] + value }
                let auth = Data([0xff, 0xff] + field([]) + field([]) + field(Array("MIT-MAGIC-COOKIE-1".utf8)) + field(cookie))
                let authority = root.appendingPathComponent("authority")
                try auth.write(to: authority)
                environment["XAUTHORITY"] = authority.path
                let number = root.appendingPathComponent("number")
                let display = try launch("/usr/bin/Xvfb", ["-displayfd", "1", "-nolisten", "tcp", "-auth", authority.path, "-screen", "0", "640x480x24"], output: number)
                try waitReady { display.isRunning && ((try? Data(contentsOf: number).isEmpty) == false) }
                environment["DISPLAY"] = ":" + (try String(contentsOf: number, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)
                environment["GDK_BACKEND"] = "x11"
            } else {
                let display = try launch("/usr/bin/kwin_wayland", ["--virtual", "--no-lockscreen", "--no-global-shortcuts", "--no-kactivities", "--socket", "follow-native", "--width", "640", "--height", "480"], errorOutput: root.appendingPathComponent("kwin-errors"))
                try waitReady { display.isRunning && FileManager.default.fileExists(atPath: root.appendingPathComponent("follow-native").path) }
                environment["WAYLAND_DISPLAY"] = "follow-native"
                environment["GDK_BACKEND"] = "wayland"
                environment["XDG_CURRENT_DESKTOP"] = "KDE"
            }
        }
        try Data("private native follow session".utf8).write(to: root.appendingPathComponent("owned-session"))
    }
    func runTestChild(filter: String = "FollowAdapterTests") async throws {
        guard ["FollowAdapterTests", "LinuxClipboardPublisherTests"].contains(filter) else { throw Failure.startup }
        childFilter = filter
        if let library = ProcessInfo.processInfo.environment["CATFLAP_GDK_TRACE_LIB"],
           let directory = ProcessInfo.processInfo.environment["CATFLAP_GDK_TRACE_DIR"] {
            guard ProcessInfo.processInfo.environment["CATFLAP_NATIVE_EVIDENCE_DIR"]?.hasPrefix(URL(fileURLWithPath: directory).deletingLastPathComponent().path + "/") == true else { throw Failure.startup }
            _ = library // Debug output is parsed into finite metadata; no interposition.
            environment["WAYLAND_DEBUG"] = "client"
            environment["CATFLAP_GDK_TRACE_DIR"] = directory
        }
        try await Self.thread { [self] in
            environment["CATFLAP_FOLLOW_NATIVE_CHILD"] = "1"
            environment["CATFLAP_FOLLOW_NATIVE_ROOT"] = root.path
            environment["CATFLAP_FOLLOW_NATIVE_SURFACE"] = surface
            environment["CATFLAP_PLATFORM"] = "off"
            let child = try launch(CommandLine.arguments[0], ["--testing-library", "swift-testing", "--filter", childFilter], output: root.appendingPathComponent("child-output"), mergeErrors: true)
            childPID = child.processIdentifier
            let until = Date().addingTimeInterval(180)
            while child.isRunning && Date() < until { Thread.sleep(forTimeInterval: 0.02) }
            guard !child.isRunning else { throw Failure.timeout }
            childStatus = child.terminationStatus
            guard child.terminationStatus == 0, FileManager.default.fileExists(atPath: root.appendingPathComponent("native-finished").path) else { throw Failure.command }
        }
    }
    func stage(_ value: String) throws { try Data(value.utf8).write(to: root.appendingPathComponent("native-stage")) }

    private func launch(_ path: String, _ arguments: [String], output: URL? = nil, mergeErrors: Bool = false, errorOutput: URL? = nil) throws -> Process {
        let child = Process()
        // Foundation launches from Swift worker threads can inherit blocked signals. Record
        // the actual mask, then restore default TERM/INT delivery before this exact exec.
        let bootstrap = "import os,sys,signal,json,pathlib; b=signal.pthread_sigmask(signal.SIG_BLOCK,[]); pathlib.Path(sys.argv[1]+'/signal-'+str(os.getpid())+'.json').write_text(json.dumps({'pid':os.getpid(),'blocked_term':signal.SIGTERM in b,'blocked_int':signal.SIGINT in b})); signal.pthread_sigmask(signal.SIG_UNBLOCK,{signal.SIGTERM,signal.SIGINT}); signal.signal(signal.SIGTERM,signal.SIG_DFL); signal.signal(signal.SIGINT,signal.SIG_DFL); os.execv(sys.argv[2],sys.argv[2:])"
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        if path == "/usr/bin/kwin_wayland",
           let helper = ProcessInfo.processInfo.environment["CATFLAP_KWIN_FD_LAUNCHER"],
           let evidence = ProcessInfo.processInfo.environment["CATFLAP_KWIN_LAUNCH_EVIDENCE"] {
            // Output-only evidence launcher hashes and execs one descriptor. It never
            // inspects the running compositor's executable or mapped libraries.
            child.arguments = ["-c", bootstrap, root.path, "/usr/bin/python3", helper, evidence, path] + arguments
        } else { child.arguments = ["-c", bootstrap, root.path, path] + arguments }
        child.environment = environment
        child.standardInput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        if let output {
            _ = FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let handle = try FileHandle(forWritingTo: output)
            child.standardOutput = handle
            if mergeErrors { child.standardError = handle }
        } else { child.standardOutput = FileHandle.nullDevice }
        if let errorOutput {
            _ = FileManager.default.createFile(atPath: errorOutput.path, contents: nil, attributes: [.posixPermissions: 0o600])
            child.standardError = try FileHandle(forWritingTo: errorOutput)
        }
        try child.run(); children.append(child)
        starts[child.processIdentifier] = metadata(child.processIdentifier)["start_ticks"]
        programs[child.processIdentifier] = URL(fileURLWithPath: path).lastPathComponent
        return child
    }
    func compilePublisherReader(_ source: String) async throws {
        try await Self.thread { [self] in
            let file = root.appendingPathComponent("publisher-reader.c")
            try source.write(to: file, atomically: true, encoding: .utf8)
            let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let protocols = sourceRoot.appendingPathComponent("Sources/CDataControl")
            let child = try launch("/usr/bin/cc", [file.path, "-I", protocols.path,
                protocols.appendingPathComponent("ext-data-control-v1-protocol.c").path,
                protocols.appendingPathComponent("wlr-data-control-unstable-v1-protocol.c").path,
                "-lwayland-client", "-lwayland-server", "-lX11", "-o", root.appendingPathComponent("publisher-reader").path])
            let until = Date().addingTimeInterval(30)
            while child.isRunning && Date() < until { Thread.sleep(forTimeInterval: 0.01) }
            guard !child.isRunning else { throw Failure.timeout }
            guard child.terminationStatus == 0 else { throw Failure.command }
        }
    }
    func startPublisherReader(mode: String) async throws -> Int32 {
        guard ["replace", "early", "retire", "no-seat", "no-manager", "input", "successor-barrier", "close-barrier"].contains(mode) else { throw Failure.startup }
        if ["input", "successor-barrier", "close-barrier"].contains(mode) {
            guard surface == "kwin", environment["WAYLAND_DISPLAY"] == "follow-native",
                  environment["XDG_RUNTIME_DIR"] == root.path,
                  environment["CATFLAP_FOLLOW_NATIVE_ROOT"] == root.path,
                  environment["HOME"] == root.appendingPathComponent("home").path,
                  environment["DBUS_SESSION_BUS_ADDRESS"] == "unix:path=" + root.appendingPathComponent("bus").path,
                  FileManager.default.fileExists(atPath: root.appendingPathComponent("owned-session").path),
                  FileManager.default.fileExists(atPath: root.appendingPathComponent("follow-native").path) else { throw Failure.startup }
        }
        return try await Self.thread { [self] in
            try launch(root.appendingPathComponent("publisher-reader").path, [surface, mode, root.path]).processIdentifier
        }
    }
    func finishPublisherReader(_ pid: Int32) async throws {
        try await Self.thread { [self] in
            guard let child = children.first(where: { $0.processIdentifier == pid }) else { throw Failure.startup }
            let until = Date().addingTimeInterval(30)
            while child.isRunning && Date() < until { Thread.sleep(forTimeInterval: 0.01) }
            guard !child.isRunning else { throw Failure.timeout }
            guard child.terminationStatus == 0 else { throw Failure.command }
        }
    }
    private func waitReady(_ condition: () -> Bool) throws {
        let until = Date().addingTimeInterval(30)
        while !condition() { if Date() > until { throw Failure.startup }; Thread.sleep(forTimeInterval: 0.02) }
    }
    func read(_ mime: String, diagnostic step: PrivacyRead = .none, lifecycle lifecycleStep: LifecycleStep? = nil, expected: Data? = nil) async throws -> Data {
        try await Self.thread { [self] in
            if let lifecycleStep { try recordLifecycle(lifecycleStep, .entered) }
            try readOutcome(step, .running)
            let output = root.appendingPathComponent("read-" + UUID().uuidString)
            let errors = root.appendingPathComponent("reader-errors-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: output); try? FileManager.default.removeItem(at: errors) }
            let path = surface == "x11" ? "/usr/bin/xclip" : "/usr/bin/wl-paste"
            let arguments = surface == "x11" ? ["-selection", "clipboard", "-target", mime, "-out"] : ["--type", mime, "--no-newline"]
            let child: Process
            do { child = try launch(path, arguments, output: output, errorOutput: step == .marker ? errors : nil) }
            catch { if let lifecycleStep { try recordLifecycle(lifecycleStep, .threw) }; try readOutcome(step, .launchFailure); throw error }
            let until = Date().addingTimeInterval(20)
            while child.isRunning {
                if Date() > until { if let lifecycleStep { try recordLifecycle(lifecycleStep, .timeout) }; try readOutcome(step, .timeout); throw Failure.timeout }
                Thread.sleep(forTimeInterval: 0.01)
            }
            if child.terminationStatus != 0 {
                if let lifecycleStep { try recordLifecycle(lifecycleStep, .readerNonzero) }
                try readOutcome(step, .readerNonzero)
                if step == .marker {
                    let handle = try FileHandle(forReadingFrom: errors)
                    defer { try? handle.close() }
                    let text = String(decoding: try handle.read(upToCount: 4096) ?? Data(), as: UTF8.self).lowercased()
                    privacy.markerReaderMessage = text.contains("no suitable type") || (text.contains("target") && text.contains("not available")) ? .targetUnavailable
                        : text.contains("no selection") ? .noSelection
                        : text.contains("failed to connect") || text.contains("can't open display") ? .displayUnavailable : .other
                }
                try savePrivacy()
                throw Failure.command
            }
            let data: Data
            do { data = try Data(contentsOf: output) }
            catch { if let lifecycleStep { try recordLifecycle(lifecycleStep, .threw) }; try readOutcome(step, .dataReadFailure); throw error }
            if let lifecycleStep, let expected { try recordLifecycle(lifecycleStep, data == expected ? .exactMatch : .mismatch) }
            if step == .marker {
                privacy.markerExactChecked = true
                privacy.markerExact = data == Data("secret".utf8)
                privacy.markerEmpty = data.isEmpty
            }
            try readOutcome(step, .readerZero)
            return data
        }
    }
    func close() async throws {
        var failed = false
        do { try await closeReaders() } catch { failed = true }
        if let directory = ProcessInfo.processInfo.environment["CATFLAP_NATIVE_EVIDENCE_DIR"] {
            let target = URL(fileURLWithPath: directory)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let stages = ["started", "gtk", "clipboard-text", "clipboard-url", "clipboard-png", "clipboard-jpeg", "secret", "ordering", "permission", "prompts", "handler", "uri", "drained", "fallback-window", "fallback-ordinary", "fallback-protected-refusal", "fallback-stale-and-successor", "fallback-close-only-prepare", "fallback-close-only-pending", "fallback-close-only-preserved", "fallback-close-only-released"]
            let stage = (try? String(contentsOf: root.appendingPathComponent("native-stage"), encoding: .utf8)) ?? "started"
            let raw = (try? String(contentsOf: root.appendingPathComponent("child-output"), encoding: .utf8)) ?? ""
            var protocolEvents: [[String: Int]] = []
            for line in raw.split(separator: "\n") {
                var event = 0, serial = 0
                if line.contains("wl_data_device"), line.contains(".set_selection(") { event = 1
                    if let comma = line.lastIndex(of: ",") { serial = Int(line[line.index(after: comma)...].drop(while: { $0 == " " }).prefix(while: { $0.isNumber })) ?? -1 }
                } else if line.contains("wl_keyboard"), line.contains(".enter(") { event = 2 }
                else if line.contains("wl_pointer"), line.contains(".button(") { event = 3 }
                else if line.contains("wl_data_source"), line.contains(".offer(") { event = 4 }
                else if line.contains("wl_data_source"), line.contains(".send(") { event = 5 }
                else if line.contains("wl_data_source"), line.contains(".cancelled(") { event = 6 }
                else if line.contains("wl_data_source"), line.contains(".destroy(") { event = 7 }
                else if line.contains("wl_data_device"), line.contains(".selection(") { event = 8 }
                if [2, 3].contains(event), let bracket = line.firstIndex(of: "(") {
                    serial = Int(line[line.index(after: bracket)...].prefix(while: { $0.isNumber })) ?? -1
                }
                if event != 0 { protocolEvents.append(["event": event, "serial": serial]) }
            }
            let pattern = try NSRegularExpression(pattern: "(FollowAdapterTests|FollowNativeSession|LinuxClipboardPublisherNativeTests|LinuxClipboardPublisherTests)\\.swift:[0-9]+:[0-9]+")
            let sites = pattern.matches(in: raw, range: NSRange(raw.startIndex..., in: raw)).compactMap { Range($0.range, in: raw).map { String(raw[$0]) } }
            let signals = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?.filter { $0.lastPathComponent.hasPrefix("signal-") && $0.pathExtension == "json" }.compactMap { try? JSONSerialization.jsonObject(with: Data(contentsOf: $0)) } ?? []
            let secrecy = (try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("secrecy-diagnostic.json")))) ?? [:]
            let publication = (try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("publisher-diagnostic.json")))) ?? [:]
            let finalization = (try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("gdk-finalization.json")))) ?? [:]
            let lifecycle = (try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("lifecycle-diagnostic.json")))) ?? [:]
            let kwinErrors = (try? String(contentsOf: root.appendingPathComponent("kwin-errors"), encoding: .utf8)) ?? ""
            let kwinCategories = ["Permission denied", "Operation not permitted", "Bad file descriptor", "No such file", "platform plugin", "offscreen", "Wayland server", "QSocketNotifier", "QEventLoop", "QCoreApplication", "terminate called", "std::", "Cannot", "could not", "couldn't", "assert", "Assertion", "D-Bus", "SIG", "socket", "QApplication"].filter { kwinErrors.contains($0) }
            let receipt: [String: Any] = ["kwin_startup_categories": kwinCategories, "kwin_error_bytes": kwinErrors.utf8.count, "gdk_protocol": protocolEvents, "publisher_diagnostic": publication, "surface": surface, "child_issue_sites": Array(Set(sites)).sorted(), "forced_pids": forcedPIDs, "stop_states": stopStates, "inherited_signal_masks": signals, "secrecy_diagnostic": secrecy, "child_pid": childPID ?? 0, "child_status": childStatus ?? -1,
                "child_arguments": ["--testing-library", "swift-testing", "--filter", childFilter],
                "process_start_private_home_xdg_bus_display": true, "parent_environment_changed": false,
                "stage": stages.contains(stage) ? stage : "unknown", "cleanup_failed": failed,
                "lifecycle_diagnostic": lifecycle, "gdk_finalization": finalization, "gtk_owner_joined": FileManager.default.fileExists(atPath: root.appendingPathComponent("gtk-owner-joined").path),
                "owned_pids": children.map { $0.processIdentifier }, "all_children_exited": children.allSatisfy { !isLive(metadata($0.processIdentifier)) },
                "home": environment["HOME"]!, "xdg_config": environment["XDG_CONFIG_HOME"]!, "xdg_data": environment["XDG_DATA_HOME"]!]
            try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: target.appendingPathComponent(root.lastPathComponent + ".json"))
        }
        try FileManager.default.removeItem(at: root)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        if failed { throw Failure.cleanup }
    }
}
