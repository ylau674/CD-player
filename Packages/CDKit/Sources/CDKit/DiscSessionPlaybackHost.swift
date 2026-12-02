import CDAudioCore
import Foundation
import OSLog
import PlaybackSourceABI

/// Host services for the CD provider plug-in. Read recovery, retry policy, drive speed and the
/// raw device stay in the session; the provider receives only verified facts and recovered audio.
struct DiscSessionPlaybackHost: PlaybackHostServices {
    static let internalErrorCode = Int32(CDP_ERROR_INTERNAL.rawValue)
    let session: DiscSession

    func readSectors(
        format: PlaybackSectorFormat, firstSector: UInt64, sectorCount: UInt32
    ) throws -> Data {
        throw PlaybackSourceContractError.unsupportedHostService
    }

    func validateMedia(_ media: PlaybackMediaFacts) throws {
        guard media == session.playbackFacts else { throw PlaybackSourceContractError.mediaChanged }
    }

    // Per-read cancellation travels in the read context.
    var isCancelled: Bool { false }

    func compactDiscTableOfContents() throws -> PlaybackCDTableOfContents {
        session.tableOfContents.playbackTableOfContents
    }

    func readCompactDiscAudio(
        trackNumber: UInt32, firstSector: UInt64, sectorCount: UInt32, context: PlaybackReadContext
    ) throws -> PlaybackCDAudioBlock {
        guard (1...UInt32(PlaybackCDAudio.maximumSectorsPerRead)).contains(sectorCount) else {
            throw PlaybackSourceContractError.invalidRead("The CD audio read must cover 1 to 33 sectors.")
        }
        guard let track = session.disc.tracks.first(where: { $0.number == Int(trackNumber) }),
              firstSector >= track.firstSector,
              firstSector - track.firstSector + UInt64(sectorCount) <= track.sectorCount else {
            throw PlaybackSourceContractError.invalidRead("The CD audio read is outside its track.")
        }
        do {
            let result = try session.readForProducer(
                from: firstSector, count: Int(sectorCount), track: track, context: context.producer
            )
            return PlaybackCDAudioBlock(
                samples: result.samples, concealedSectors: result.concealedSectors, isUnverified: result.unverified
            )
        } catch let error as CDReadError {
            throw PlaybackSourceContractError.readFailure(PlaybackReadFailure(error))
        } catch is CancellationError {
            throw PlaybackSourceContractError.cancelled
        } catch {
            throw PlaybackSourceContractError.failed(
                code: Self.internalErrorCode, message: error.localizedDescription
            )
        }
    }
}

extension PlaybackReadFailure {
    init(_ error: CDReadError) {
        let kind: Kind
        switch error.kind {
        case .refused: kind = .accessRefused
        case .gone: kind = .mediaGone
        case .mediaError: kind = .mediumError
        case .failed: kind = .failed
        }
        self.init(kind: kind, message: error.message, systemCode: error.systemError)
    }
}

/// Presents a contract source to the shared C producer, which keeps buffering, pacing and HDCD.
/// Only the producer thread reads; the lock covers the whole call so source calls stay serialized.
final class PlaybackSourcePCMAdapter: @unchecked Sendable {
    let source: any PlaybackSource
    let frameCount: UInt64
    private let lock = NSLock()
    private var isPrepared = false
    // nil after a failed read, so the next read re-seeks before trusting the source position.
    private var cursor: UInt64?
    private static let logger = Logger(subsystem: "io.github.ylau674.CDPlayer", category: "Playback")

    init(source: any PlaybackSource) {
        self.source = source
        frameCount = source.timeline.totalFrames
    }

    deinit {
        do { try source.stop() } catch {
            Self.logger.error("Playback source stop failed: \(String(describing: error), privacy: .public)")
        }
        do { try source.close() } catch {
            Self.logger.error("Playback source close failed: \(String(describing: error), privacy: .public)")
        }
    }

    func read(at frame: UInt64, maxFrames: Int, context: PCMReadContext) throws -> PCMReadResult {
        try lock.withLock {
            let block = try readBlock(at: frame, maxFrames: maxFrames, context: context)
            guard source.format.validBits == 16 else {
                throw CDReadError(.failed, "The PCM source does not provide 16-bit samples.")
            }
            let samples = block.data.withUnsafeBytes { bytes in
                Array(bytes.bindMemory(to: Int16.self))
            }
            return Self.readResult(block, samples: samples)
        }
    }

    func read24(at frame: UInt64, maxFrames: Int, context: PCMReadContext) throws -> PCM24ReadResult {
        try lock.withLock {
            let block = try readBlock(at: frame, maxFrames: maxFrames, context: context)
            guard source.format.validBits == 24,
                  source.format.validBitsAlignment == .mostSignificant else {
                throw CDReadError(.failed, "The PCM source does not provide left-aligned 24-bit samples.")
            }
            let bytes = [UInt8](block.data)
            var samples: [Int32] = []
            samples.reserveCapacity(bytes.count / MemoryLayout<Int32>.size)
            for offset in stride(from: 0, to: bytes.count, by: 4) {
                let bits = UInt32(bytes[offset])
                    | UInt32(bytes[offset + 1]) << 8
                    | UInt32(bytes[offset + 2]) << 16
                    | UInt32(bytes[offset + 3]) << 24
                guard bits & 0xFF == 0 else {
                    throw CDReadError(.failed, "The PCM source returned invalid 24-bit samples.")
                }
                samples.append(Int32(bitPattern: bits) >> 8)
            }
            guard samples.allSatisfy({ (-8_388_608...8_388_607).contains($0) }) else {
                throw CDReadError(.failed, "The PCM source returned samples outside the 24-bit range.")
            }
            return PCM24ReadResult(
                samples: samples, trackNumber: block.trackNumber,
                concealedSectors: block.concealedUnits, unverified: block.isUnverified
            )
        }
    }

    private func readBlock(
        at frame: UInt64, maxFrames: Int, context: PCMReadContext
    ) throws -> PlaybackPCMBlock {
        guard maxFrames > 0, frame <= frameCount else {
            throw CDReadError(.failed, "The PCM frame request is outside the disc.")
        }
        if frame == frameCount {
            return PlaybackPCMBlock(data: Data(), frameCount: 0, isEndOfStream: true)
        }
        do {
            let requestedFrames = UInt32(clamping: maxFrames)
            if !isPrepared {
                try source.prepare(at: PlaybackPosition(timelineFrame: frame))
                isPrepared = true
                cursor = frame
            } else if cursor != frame {
                try source.seek(to: PlaybackPosition(timelineFrame: frame))
                cursor = frame
            }
            let block = try source.read(
                maxFrames: requestedFrames, context: PlaybackReadContext(context)
            )
            try block.validate(
                maxFrames: requestedFrames, remainingFrames: frameCount - frame, format: source.format
            )
            guard block.frameCount > 0 else {
                throw PlaybackSourceContractError.invalidRead(
                    "The source made no progress before the end of its timeline."
                )
            }
            cursor = frame + UInt64(block.frameCount)
            return block
        } catch {
            cursor = nil
            throw Self.producerError(error)
        }
    }

    private static func readResult(_ block: PlaybackPCMBlock, samples: [Int16]) -> PCMReadResult {
        PCMReadResult(
            samples: samples, trackNumber: block.trackNumber,
            concealedSectors: block.concealedUnits, unverified: block.isUnverified
        )
    }

    /// Keeps the producer's existing error codes and messages for each failure.
    static func producerError(_ error: any Error) -> any Error {
        guard let error = error as? PlaybackSourceContractError else { return error }
        switch error {
        case .readFailure(let failure):
            let kind: CDReadError.Kind
            switch failure.kind {
            case .accessRefused: kind = .refused
            case .mediaGone: kind = .gone
            case .mediumError: kind = .mediaError
            case .failed: kind = .failed
            }
            return CDReadError(kind, failure.message, systemError: failure.systemCode)
        case .cancelled:
            return CancellationError()
        case .failed(_, let message):
            return PlaybackSourceFailure(message: message)
        case .mediaChanged:
            return CDReadError(.gone, "The disc changed during playback.")
        case .invalidRead(let message), .invalidFormat(let message), .invalidTimeline(let message):
            return CDReadError(.failed, message)
        case .invalidPosition:
            return CDReadError(.failed, "The PCM frame request is outside the disc.")
        case .unsupportedMedia:
            return CDReadError(.failed, "The playback source does not support this disc.")
        case .unsupportedHostService:
            return CDReadError(.failed, "The playback source needs a host service this app does not provide.")
        }
    }
}

struct PlaybackSourceFailure: LocalizedError, Equatable, Sendable {
    let message: String
    var errorDescription: String? { message }
}

struct PlaybackContractPCMSource: PCMSource {
    let format: AudioSourceFormat
    let frameCount: UInt64
    let readPacing: CDReadPacing = CD_READ_STEADY
    let hdcdEligible = false
    let toleratesLongReadStalls: Bool
    private let adapter: PlaybackSourcePCMAdapter

    init(source: any PlaybackSource) throws {
        try source.format.validate()
        format = AudioSourceFormat(
            sampleRate: UInt64(source.format.sampleRateHz),
            bitsPerChannel: UInt32(source.format.validBits),
            channels: 2
        )
        frameCount = source.timeline.totalFrames
        toleratesLongReadStalls = source.capabilities.contains(.toleratesLongReadStalls)
        adapter = PlaybackSourcePCMAdapter(source: source)
    }

    func read(at frame: UInt64, maxFrames: Int) throws -> [Int16] {
        try read(at: frame, maxFrames: maxFrames, context: PCMReadContext()).samples
    }

    func read(at frame: UInt64, maxFrames: Int, context: PCMReadContext) throws -> PCMReadResult {
        try adapter.read(at: frame, maxFrames: maxFrames, context: context)
    }

    func read24(at frame: UInt64, maxFrames: Int, context: PCMReadContext) throws -> PCM24ReadResult {
        try adapter.read24(at: frame, maxFrames: maxFrames, context: context)
    }
}

/// The disc session's PCM, produced by the CD provider through the playback contract.
struct DiscPCMSource: PCMSource {
    static let maxSectorsPerRead = PlaybackCDAudio.maximumSectorsPerRead
    let format: AudioSourceFormat
    let frameCount: UInt64
    let readPacing: CDReadPacing
    var hdcdEligible: Bool { true }
    // nil when C must refuse the format itself, or when there is nothing to read.
    private let adapter: PlaybackSourcePCMAdapter?

    /// `provider` is resolved only for a disc C can play, so an unplayable disc keeps its format refusal.
    init(
        session: DiscSession, readPacing: DiscReadPacingPolicy,
        provider: () throws -> any PlaybackSourceProvider
    ) throws {
        format = session.disc.format
        frameCount = session.disc.totalFrames
        self.readPacing = readPacing.cValue
        guard format.isPlayable, frameCount > 0 else {
            adapter = nil
            return
        }
        let provider = try provider()
        let source: any PlaybackSource
        do {
            source = try provider.open(
                session.playbackFacts, using: DiscSessionPlaybackHost(session: session)
            )
        } catch {
            throw PlaybackSourcePCMAdapter.producerError(error)
        }
        adapter = PlaybackSourcePCMAdapter(source: source)
    }

    func read(at frame: UInt64, maxFrames: Int) throws -> [Int16] {
        try read(at: frame, maxFrames: maxFrames, context: PCMReadContext()).samples
    }

    func read(at frame: UInt64, maxFrames: Int, context: PCMReadContext) throws -> PCMReadResult {
        guard let adapter else {
            guard maxFrames > 0, frame <= frameCount else {
                throw CDReadError(.failed, "The PCM frame request is outside the disc.")
            }
            if frame == frameCount { return PCMReadResult(samples: []) }
            throw CDReadError(.failed, "The disc's audio format cannot be played.")
        }
        return try adapter.read(at: frame, maxFrames: maxFrames, context: context)
    }
}

private extension DiscReadPacingPolicy {
    var cValue: CDReadPacing {
        switch self {
        case .steady: CD_READ_STEADY
        case .burst: CD_READ_BURST
        }
    }
}
