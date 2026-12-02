import Foundation
import PlaybackSourceABI

public struct SACDSessionPlaybackHost: PlaybackHostServices {
    private let session: SACDDiscSession
    private let media: PlaybackMediaFacts

    public init(session: SACDDiscSession, media: PlaybackMediaFacts) {
        self.session = session
        self.media = media
    }

    public var isCancelled: Bool { Task.isCancelled }

    public func validateMedia(_ current: PlaybackMediaFacts) throws {
        guard current == media, current.kind == .confirmedSACD else {
            throw PlaybackSourceContractError.mediaChanged
        }
    }

    public func readSectors(
        format: PlaybackSectorFormat, firstSector: UInt64, sectorCount: UInt32
    ) throws -> Data {
        try readSectors(
            format: format,
            firstSector: firstSector,
            sectorCount: sectorCount,
            context: PlaybackReadContext()
        )
    }

    public func readSectors(
        format: PlaybackSectorFormat, firstSector: UInt64, sectorCount: UInt32,
        context: PlaybackReadContext
    ) throws -> Data {
        guard !Task.isCancelled else { throw PlaybackSourceContractError.cancelled }
        try validateMedia(media)
        try context.checkCancellation()
        guard format == .cookedData2048,
              (1...UInt32(OpticalDataSectorBlock.maxSectorsPerRead)).contains(sectorCount),
              UInt64(sectorCount) <= session.discSectorCount,
              firstSector <= session.discSectorCount - UInt64(sectorCount) else {
            throw PlaybackSourceContractError.invalidRead("The SACD data-sector request is outside the disc.")
        }
        do {
            let block = try session.readForProducer(
                from: firstSector, count: Int(sectorCount), context: context.producer
            )
            guard !Task.isCancelled else { throw PlaybackSourceContractError.cancelled }
            try context.checkCancellation()
            return block.data
        } catch let error as CDReadError {
            throw PlaybackSourceContractError.readFailure(PlaybackReadFailure(error))
        } catch is CancellationError {
            throw PlaybackSourceContractError.cancelled
        } catch {
            throw PlaybackSourceContractError.failed(
                code: Int32(CDP_ERROR_INTERNAL.rawValue), message: error.localizedDescription
            )
        }
    }
}
