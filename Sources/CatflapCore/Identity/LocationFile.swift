import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// The carrier is untrusted. Bound allocation and refuse symlinks, pipes and devices. The
/// exported file contains only ciphertext; even it is private and never replaces a file.
enum LocationFile {
    static let limit = 64 * 1024

    static func read(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RelayMigrationError.file }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size > 0, info.st_size <= limit else { throw RelayMigrationError.file }
        var bytes = Data()
        do {
            while bytes.count <= limit, let part = try handle.read(upToCount: limit + 1 - bytes.count), !part.isEmpty {
                bytes.append(part)
            }
        } catch { throw RelayMigrationError.file }
        guard bytes.count == info.st_size else { throw RelayMigrationError.file }
        return bytes
    }

    static func publish(_ bytes: Data, to url: URL) throws {
        guard bytes.count <= limit else { throw RelayMigrationError.file }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".location-" + UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RelayMigrationError.file }
        defer { _ = unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            try handle.close()
        } catch { throw RelayMigrationError.file }
        // Publish a complete file atomically without overwriting an existing name or symlink.
        guard link(temporary.path, url.path) == 0 else { throw RelayMigrationError.file }
    }
}
