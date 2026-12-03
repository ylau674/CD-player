import AppleArchive
import Darwin
import Foundation
import System

/// Expands a single-file `.cdplayerext` package: a compressed Apple Archive of the
/// signed bundle's contents, as written by `aa archive -d Bundle`. Only directories
/// and regular files under `Contents/` are created, with modes 0755 or 0644.
/// Links, devices, owners, flags, ACLs and extended attributes are never applied,
/// so the later signature check sees exactly the archived bytes.
enum PlaybackExtensionArchive {
    struct Limits: Sendable {
        var archiveBytes: Int64 = 64 << 20
        var expandedBytes: UInt64 = 256 << 20
        var entries = 1_024
        var pathBytes = 1_024
    }

    private static let chunkBytes = 1 << 20
    private static var pathKey: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("PAT") }
    private static var dataKey: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("DAT") }
    private static var modeKey: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("MOD") }

    /// Creates `directoryURL`, which must not exist, and expands the archive into it.
    /// The caller removes the directory if this throws.
    static func extract(_ archiveURL: URL, into directoryURL: URL, limits: Limits = Limits()) throws {
        let archiveDescriptor = open(archiveURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard archiveDescriptor >= 0 else {
            throw invalid("The extension archive could not be opened.")
        }
        var status = stat()
        guard fstat(archiveDescriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            close(archiveDescriptor)
            throw invalid("The extension archive is not a regular file.")
        }
        guard status.st_size <= limits.archiveBytes else {
            close(archiveDescriptor)
            throw invalid("The extension archive exceeds the size limit.")
        }
        guard let file = ArchiveByteStream.fileStream(
            fd: FileDescriptor(rawValue: archiveDescriptor), automaticClose: true
        ) else {
            close(archiveDescriptor)
            throw invalid("The extension archive could not be opened.")
        }
        defer { try? file.close() }
        guard let decompressed = ArchiveByteStream.decompressionStream(readingFrom: file),
              let decoder = ArchiveStream.decodeStream(readingFrom: decompressed) else {
            throw invalid("The extension archive is damaged or not an Apple Archive.")
        }
        defer {
            try? decoder.close()
            try? decompressed.close()
        }

        guard mkdir(directoryURL.path, 0o755) == 0 else {
            throw PlaybackExtensionStoreError.ioFailure(String(cString: strerror(errno)))
        }
        let root = open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else {
            throw PlaybackExtensionStoreError.ioFailure(String(cString: strerror(errno)))
        }
        defer { close(root) }

        var entries = 0
        var expandedBytes: UInt64 = 0
        do {
            while let header = try decoder.readHeader() {
                entries += 1
                guard entries <= limits.entries else {
                    throw invalid("The extension archive has too many entries.")
                }
                let path = try entryPath(of: header, limits: limits)
                switch header.entryType {
                case .directory?:
                    if !path.isEmpty { close(try openDirectory(path[...], in: root)) }
                case .regularFile?:
                    guard path.count > 1, let name = path.last else {
                        throw invalid("The extension archive contains a path outside its bundle.")
                    }
                    let size = blobSize(of: header)
                    let total = expandedBytes.addingReportingOverflow(size)
                    guard !total.overflow, total.partialValue <= limits.expandedBytes else {
                        throw invalid("The extension archive expands beyond the size limit.")
                    }
                    expandedBytes = total.partialValue
                    let parent = try openDirectory(path.dropLast(), in: root)
                    defer { close(parent) }
                    try writeFile(
                        named: name, in: parent, size: size,
                        executable: mode(of: header) & 0o111 != 0, from: decoder
                    )
                default:
                    throw invalid("The extension archive may contain only files and directories.")
                }
            }
        } catch let error as PlaybackExtensionStoreError {
            throw error
        } catch {
            throw invalid("The extension archive is damaged or not an Apple Archive.")
        }
    }

    private static func invalid(_ detail: String) -> PlaybackExtensionStoreError {
        .invalidPackage(detail)
    }

    private static func entryPath(of header: ArchiveHeader, limits: Limits) throws -> [String] {
        guard let field = header.field(forKey: pathKey) else { return [] }
        guard case .string(_, let value) = field,
              value.utf8.count <= limits.pathBytes, !value.utf8.contains(0) else {
            throw invalid("The extension archive contains an invalid path.")
        }
        if value.isEmpty { return [] }
        let components = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.first == "Contents",
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw invalid("The extension archive contains a path outside its bundle.")
        }
        return components
    }

    private static func blobSize(of header: ArchiveHeader) -> UInt64 {
        if case .blob(_, let size, _)? = header.field(forKey: dataKey) { return size }
        return 0
    }

    private static func mode(of header: ArchiveHeader) -> UInt64 {
        if case .uint(_, let value)? = header.field(forKey: modeKey) { return value }
        return 0
    }

    /// Opens, creating where needed, each directory below `root` without following links.
    private static func openDirectory(_ components: ArraySlice<String>, in root: Int32) throws -> Int32 {
        var current = dup(root)
        guard current >= 0 else {
            throw PlaybackExtensionStoreError.ioFailure(String(cString: strerror(errno)))
        }
        for component in components {
            if mkdirat(current, component, 0o755) != 0, errno != EEXIST {
                close(current)
                throw PlaybackExtensionStoreError.ioFailure(String(cString: strerror(errno)))
            }
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(current)
            guard next >= 0 else {
                throw invalid("The extension archive contains a conflicting path.")
            }
            current = next
        }
        return current
    }

    private static func writeFile(
        named name: String, in parent: Int32, size: UInt64, executable: Bool, from decoder: ArchiveStream
    ) throws {
        let mode: mode_t = executable ? 0o755 : 0o644
        let output = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard output >= 0 else {
            throw invalid("The extension archive contains a duplicate or conflicting path.")
        }
        defer { close(output) }
        if size > 0 {
            let buffer = UnsafeMutableRawBufferPointer.allocate(
                byteCount: Int(min(size, UInt64(chunkBytes))), alignment: 1
            )
            defer { buffer.deallocate() }
            var remaining = size
            while remaining > 0 {
                let count = Int(min(remaining, UInt64(buffer.count)))
                let chunk = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<count])
                try decoder.readBlob(key: dataKey, into: chunk)
                try writeAll(UnsafeRawBufferPointer(chunk), to: output)
                remaining -= UInt64(count)
            }
        }
        guard fchmod(output, mode) == 0 else {
            throw PlaybackExtensionStoreError.ioFailure(String(cString: strerror(errno)))
        }
    }

    private static func writeAll(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) throws {
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let written = write(descriptor, base + offset, bytes.count - offset)
            if written < 0, errno == EINTR { continue }
            guard written > 0 else {
                throw PlaybackExtensionStoreError.ioFailure(String(cString: strerror(errno)))
            }
            offset += written
        }
    }
}
