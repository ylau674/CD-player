import CDAudioCore
import Dispatch
import Foundation
import OSLog

public struct OpticalDataSectorBlock: Equatable, Sendable {
    public static let sectorBytes = Int(CD_DATA_SECTOR_BYTES)
    public static let maxSectorsPerRead = Int(CD_MAX_DATA_READ_SECTORS)

    public let firstSector: UInt64
    public let data: Data
    public var sectorCount: Int { data.count / Self.sectorBytes }

    public init(firstSector: UInt64, data: Data) {
        self.firstSector = firstSector
        self.data = data
    }
}

public protocol OpticalDataSectorSource: AnyObject {
    var sectorCount: UInt64 { get }
    var minimumSpeed: UInt16 { get }
    func read(from firstSector: UInt64, count: Int) throws -> OpticalDataSectorBlock
    func speed() throws -> UInt16
    func setSpeed(_ kilobytesPerSecond: UInt16) throws
    func close()
}

public protocol SACDDiscOpener: Sendable {
    func open(_ media: OpticalMedia, driveID: UInt64) throws -> any OpticalDataSectorSource
}

public struct RawSACDDiscOpener: SACDDiscOpener {
    public init() {}

    public func open(_ media: OpticalMedia, driveID: UInt64) throws -> any OpticalDataSectorSource {
        let sectorCount = try OpticalRegistry.verifySACDReadable(media, driveID: driveID)
        guard let bsdName = media.bsdName,
              case .possibleSACD(let kind) = media.contents else {
            throw CDReadError(.failed, "The selected optical disc is not ready for reading.")
        }
        return try RawOpticalDataSectorSource(bsdName: bsdName, sectorCount: sectorCount, kind: kind)
    }
}

private final class RawOpticalDataSectorSource: OpticalDataSectorSource {
    static let maxSectorsPerRead = Int(CD_MAX_DATA_READ_SECTORS)

    let sectorCount: UInt64
    let minimumSpeed: UInt16
    private var descriptor: Int32 = -1
    private let kind: CDDataDiscKind

    init(bsdName: String, sectorCount: UInt64, kind: OpticalDiscKind) throws {
        guard Self.isWholeDiscName(bsdName), sectorCount > 0 else {
            throw CDReadError(.failed, "The optical data-disc request is invalid.")
        }
        let dataKind: CDDataDiscKind
        switch kind {
        case .dvd: dataKind = CD_DATA_DISC_DVD
        case .bluRay: dataKind = CD_DATA_DISC_BLU_RAY
        }
        let minimumSpeed = cd_disc_data_min_speed(dataKind)
        guard minimumSpeed > 0 else {
            throw CDReadError(.failed, "The optical data-disc speed type is invalid.")
        }
        var opened: Int32 = -1
        var error = CDError()
        guard cd_disc_open(bsdName, &opened, &error) == 0 else { throw CDReadError(error) }
        self.sectorCount = sectorCount
        self.minimumSpeed = minimumSpeed
        self.kind = dataKind
        descriptor = opened
    }

    deinit { cd_disc_close(descriptor) }

    func read(from firstSector: UInt64, count: Int) throws -> OpticalDataSectorBlock {
        guard descriptor >= 0 else {
            throw CDReadError(.failed, "The optical data-disc session is closed.")
        }
        guard (1...Self.maxSectorsPerRead).contains(count),
              UInt64(count) <= sectorCount,
              firstSector <= sectorCount - UInt64(count) else {
            throw CDReadError(.failed, "The data-sector request is outside the optical disc.")
        }

        let byteCount = count * OpticalDataSectorBlock.sectorBytes
        var data = Data(count: byteCount)
        var error = CDError()
        let status = data.withUnsafeMutableBytes { bytes in
            cd_disc_read_data(
                descriptor,
                firstSector,
                UInt32(count),
                bytes.bindMemory(to: UInt8.self).baseAddress,
                bytes.count,
                &error
            )
        }
        guard status == 0 else { throw CDReadError(error) }
        return OpticalDataSectorBlock(firstSector: firstSector, data: data)
    }

    func speed() throws -> UInt16 {
        guard descriptor >= 0 else {
            throw CDReadError(.failed, "The optical data-disc session is closed.")
        }
        var value: UInt16 = 0
        var error = CDError()
        guard cd_disc_get_data_speed(descriptor, kind, &value, &error) == 0 else {
            throw CDReadError(error)
        }
        return value
    }

    func setSpeed(_ kilobytesPerSecond: UInt16) throws {
        guard descriptor >= 0 else {
            throw CDReadError(.failed, "The optical data-disc session is closed.")
        }
        var error = CDError()
        guard cd_disc_set_data_speed(descriptor, kind, kilobytesPerSecond, &error) == 0 else {
            throw CDReadError(error)
        }
    }

    func close() {
        cd_disc_close(descriptor)
        descriptor = -1
    }

    private static func isWholeDiscName(_ name: String) -> Bool {
        guard name.hasPrefix("disk") else { return false }
        let digits = name.dropFirst(4).utf8
        return (1...4).contains(digits.count) && digits.allSatisfy { (48...57).contains($0) }
    }
}

public enum SACDMediaProbeError: LocalizedError, Equatable, Sendable {
    case notSACD

    public var errorDescription: String? {
        switch self {
        case .notSACD: "The disc does not contain a readable SACD Master TOC."
        }
    }
}

public struct SACDDiscSessionCloseReport: Equatable, Sendable {
    public let speedChangeAttempted: Bool
    public let originalSpeed: UInt16?
    public let restoredSpeed: UInt16?
    public let speedRestored: Bool
    public let speedRestoreError: String?

    init(
        speedChangeAttempted: Bool = false,
        originalSpeed: UInt16? = nil,
        restoredSpeed: UInt16? = nil,
        speedRestored: Bool = true,
        speedRestoreError: String? = nil
    ) {
        self.speedChangeAttempted = speedChangeAttempted
        self.originalSpeed = originalSpeed
        self.restoredSpeed = restoredSpeed
        self.speedRestored = speedRestored
        self.speedRestoreError = speedRestoreError
    }
}

/// Sector ranges of one loaded disc that failed with a medium error. The player keeps it across disc
/// sessions, so Play after Stop does not wait on the drive again for the same damaged area.
final class SACDUnreadableSectors: @unchecked Sendable {
    let mediaID: UInt64
    private let lock = NSLock()
    private var knownRanges: [Range<UInt64>] = []

    init(mediaID: UInt64) {
        self.mediaID = mediaID
    }

    var ranges: [Range<UInt64>] { lock.withLock { knownRanges } }

    func overlaps(_ range: Range<UInt64>) -> Bool {
        lock.withLock { knownRanges.contains { $0.overlaps(range) } }
    }

    func insert(_ range: Range<UInt64>) {
        lock.withLock {
            guard !knownRanges.contains(where: { $0.overlaps(range) }) else { return }
            knownRanges.append(range)
        }
    }
}

/// Read-only access to one confirmed SACD. The host checks only the bounded Master TOC signature;
/// the playback module owns area parsing and subsequent source reads.
public actor SACDDiscSession {
    public nonisolated let driveID: UInt64
    public nonisolated let mediaID: UInt64
    public nonisolated let discSectorCount: UInt64

    private let queue = DispatchSerialQueue(
        label: "io.github.ylau674.CDPlayer.sacd-disc-session",
        qos: .userInitiated
    )
    private var source: (any OpticalDataSectorSource)?
    private var savedSpeed: UInt16?
    private var speedPreparation: Result<Void, any Error>?
    private let unreadableSectors: SACDUnreadableSectors
    public private(set) var isConfirmedSACD = false
    public private(set) var minimumSpeed: UInt16?
    private static let masterTOCSectors: [UInt64] = [510, 520, 530]
    private static let logger = Logger(subsystem: "io.github.ylau674.CDPlayer", category: "Disc")

    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    public var isOpen: Bool { source != nil }

    private init(
        driveID: UInt64, mediaID: UInt64, discSectorCount: UInt64, unreadableSectors: SACDUnreadableSectors
    ) {
        self.driveID = driveID
        self.mediaID = mediaID
        self.discSectorCount = discSectorCount
        self.unreadableSectors = unreadableSectors
    }

    /// Unreadable ranges found by this session are forgotten when it closes.
    public static func open(
        _ media: OpticalMedia,
        driveID: UInt64,
        opener: any SACDDiscOpener
    ) async throws -> SACDDiscSession {
        try await open(
            media, driveID: driveID, opener: opener,
            unreadableSectors: SACDUnreadableSectors(mediaID: media.id)
        )
    }

    static func open(
        _ media: OpticalMedia,
        driveID: UInt64,
        opener: any SACDDiscOpener,
        unreadableSectors: SACDUnreadableSectors
    ) async throws -> SACDDiscSession {
        try Task.checkCancellation()
        guard unreadableSectors.mediaID == media.id else {
            throw CDReadError(.failed, "The unreadable-sector record belongs to a different disc.")
        }
        guard case .possibleSACD = media.contents,
              let sizeBytes = media.sizeBytes,
              sizeBytes > 0,
              sizeBytes % UInt64(OpticalDataSectorBlock.sectorBytes) == 0 else {
            throw CDReadError(.failed, "The selected disc is not a readable SACD candidate.")
        }
        let sectorCount = sizeBytes / UInt64(OpticalDataSectorBlock.sectorBytes)
        let session = SACDDiscSession(
            driveID: driveID, mediaID: media.id, discSectorCount: sectorCount,
            unreadableSectors: unreadableSectors
        )
        try await session.connect(media, opener: opener)
        return session
    }

    private func connect(_ media: OpticalMedia, opener: any SACDDiscOpener) async throws {
        try Task.checkCancellation()
        let source = try opener.open(media, driveID: driveID)
        do {
            guard source.sectorCount == discSectorCount else {
                throw CDReadError(.gone, "The optical disc size changed before it could be read.")
            }
            guard source.minimumSpeed > 0 else {
                throw CDReadError(.failed, "The drive did not report a valid minimum data-disc speed.")
            }
            try await verifyMasterTOC(from: source)
            try Task.checkCancellation()
            self.source = source
            minimumSpeed = source.minimumSpeed
            isConfirmedSACD = true
            Self.logger.info("Opened SACD candidate \(self.mediaID) in drive \(self.driveID) for read-only access")
            let knownRanges = unreadableSectors.ranges
            if !knownRanges.isEmpty {
                let description = knownRanges.map { "\($0.lowerBound)..<\($0.upperBound)" }.joined(separator: ", ")
                Self.logger.info("Skipping SACD sectors already found unreadable on this disc: \(description, privacy: .public)")
            }
        } catch {
            source.close()
            throw error
        }
    }

    public func speed() throws -> UInt16 {
        guard let source else {
            throw CDReadError(.failed, "The SACD disc session is closed.")
        }
        return try source.speed()
    }

    /// Saves the initial speed before changing it so closing the session can restore it.
    public func setSpeed(_ kilobytesPerSecond: UInt16) throws {
        guard let source else {
            throw CDReadError(.failed, "The SACD disc session is closed.")
        }
        let original = try savedSpeed ?? source.speed()
        guard original > 0 else {
            throw CDReadError(.failed, "The drive reported an unknown speed; leaving it unchanged.")
        }
        if savedSpeed == nil {
            savedSpeed = original
            do {
                try source.setSpeed(kilobytesPerSecond)
            } catch let error as CDReadError where error.kind == .refused || error.kind == .gone {
                savedSpeed = nil
                throw error
            }
        } else {
            try source.setSpeed(kilobytesPerSecond)
        }
    }

    public func read(from firstSector: UInt64, count: Int) async throws -> OpticalDataSectorBlock {
        try Task.checkCancellation()
        guard let source else {
            throw CDReadError(.failed, "The SACD disc session is closed.")
        }
        guard (1...Int(CD_MAX_DATA_READ_SECTORS)).contains(count),
              UInt64(count) <= discSectorCount,
              firstSector <= discSectorCount - UInt64(count) else {
            throw CDReadError(.failed, "The data-sector request is outside the optical disc.")
        }
        let block = try source.read(from: firstSector, count: count)
        try Task.checkCancellation()
        guard block.firstSector == firstSector,
              block.data.count == count * OpticalDataSectorBlock.sectorBytes,
              count > 0 else {
            throw CDReadError(.failed, "The drive returned an invalid data-sector block.")
        }
        return block
    }

    /// Only the dedicated PCM producer may wait here. Reads serialize with speed changes and close
    /// on the session's executor; cancellation is checked before and after the blocking drive call.
    nonisolated func readForProducer(
        from firstSector: UInt64, count: Int, context: PCMReadContext
    ) throws -> OpticalDataSectorBlock {
        try queue.sync {
            try self.assumeIsolated { session in
                try context.checkCancellation()
                try session.prepareForPlayback()
                try context.checkCancellation()
                guard let source = session.source else {
                    throw CDReadError(.failed, "The SACD disc session is closed.")
                }
                guard (1...Int(CD_MAX_DATA_READ_SECTORS)).contains(count),
                      UInt64(count) <= session.discSectorCount,
                      firstSector <= session.discSectorCount - UInt64(count) else {
                    throw CDReadError(.failed, "The data-sector request is outside the optical disc.")
                }
                let requestedRange = firstSector..<(firstSector + UInt64(count))
                if session.unreadableSectors.overlaps(requestedRange) {
                    throw CDReadError(.mediaError, "The requested SACD sectors were unreadable earlier on this disc.")
                }
                let block: OpticalDataSectorBlock
                do {
                    block = try source.read(from: firstSector, count: count)
                } catch let error as CDReadError where error.kind == .mediaError {
                    session.unreadableSectors.insert(requestedRange)
                    Self.logger.warning(
                        "Cached unreadable SACD sectors \(requestedRange.lowerBound)..<\(requestedRange.upperBound)"
                    )
                    throw error
                }
                try context.checkCancellation()
                guard block.firstSector == firstSector,
                      block.data.count == count * OpticalDataSectorBlock.sectorBytes else {
                    throw CDReadError(.failed, "The drive returned an invalid data-sector block.")
                }
                return block
            }
        }
    }

    private func prepareForPlayback() throws {
        guard let source else {
            throw CDReadError(.failed, "The SACD disc session is closed.")
        }
        if let speedPreparation { return try speedPreparation.get() }
        do {
            try setSpeed(source.minimumSpeed)
            let reported = try speed()
            if reported == source.minimumSpeed {
                Self.logger.info("Requested minimum data-disc speed \(source.minimumSpeed) kB/s; reported \(reported) kB/s")
            } else {
                Self.logger.warning("Requested minimum data-disc speed \(source.minimumSpeed) kB/s; reported \(reported) kB/s")
            }
            speedPreparation = .success(())
        } catch let error as CDReadError where error.kind == .failed || error.kind == .mediaError {
            Self.logger.warning("Best-effort data-disc slowdown unavailable; continuing without a speed guarantee: \(error.message, privacy: .public)")
            speedPreparation = .success(())
        } catch {
            Self.logger.error("Data-disc speed setup failed; refusing PCM reads: \(error.localizedDescription, privacy: .public)")
            speedPreparation = .failure(error)
            throw error
        }
    }

    @discardableResult
    public func close() -> SACDDiscSessionCloseReport {
        guard let source else { return SACDDiscSessionCloseReport() }
        let speedToRestore = savedSpeed
        var report = SACDDiscSessionCloseReport(
            speedChangeAttempted: speedToRestore != nil,
            originalSpeed: speedToRestore,
            speedRestored: speedToRestore == nil
        )
        if let speedToRestore {
            do {
                try source.setSpeed(speedToRestore)
                let reported = try source.speed()
                if reported == speedToRestore {
                    report = SACDDiscSessionCloseReport(
                        speedChangeAttempted: true,
                        originalSpeed: speedToRestore,
                        restoredSpeed: reported
                    )
                    Self.logger.info("Restored reported data-disc speed to \(reported) kB/s")
                } else {
                    let message = "The drive reported \(reported) kB/s after restoration."
                    report = SACDDiscSessionCloseReport(
                        speedChangeAttempted: true,
                        originalSpeed: speedToRestore,
                        restoredSpeed: reported,
                        speedRestored: false,
                        speedRestoreError: message
                    )
                    Self.logger.error("Data-disc speed restoration requested \(speedToRestore) kB/s but reports \(reported) kB/s")
                }
            } catch {
                report = SACDDiscSessionCloseReport(
                    speedChangeAttempted: true,
                    originalSpeed: speedToRestore,
                    speedRestored: false,
                    speedRestoreError: error.localizedDescription
                )
                Self.logger.error("Cannot restore data-disc speed before close: \(error.localizedDescription, privacy: .public)")
            }
        }
        source.close()
        self.source = nil
        savedSpeed = nil
        speedPreparation = nil
        isConfirmedSACD = false
        minimumSpeed = nil
        Self.logger.info("Closed SACD candidate \(self.mediaID) in drive \(self.driveID)")
        return report
    }

    private func verifyMasterTOC(from source: any OpticalDataSectorSource) async throws {
        let signature = Data("SACDMTOC".utf8)
        var readableCopies = 0
        var lastReadError: (any Error)?
        for sector in Self.masterTOCSectors {
            try Task.checkCancellation()
            do {
                let block = try source.read(from: sector, count: 1)
                guard block.firstSector == sector,
                      block.data.count == OpticalDataSectorBlock.sectorBytes else {
                    throw CDReadError(.failed, "The drive returned an invalid data-sector block.")
                }
                readableCopies += 1
                if block.data.starts(with: signature) { return }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastReadError = error
            }
        }
        guard readableCopies > 0 else {
            if let lastReadError { throw lastReadError }
            throw CDReadError(.failed, "The SACD Master TOC could not be read.")
        }
        if let lastReadError { throw lastReadError }
        throw SACDMediaProbeError.notSACD
    }
}
