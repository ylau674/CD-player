import Foundation
import PlaybackSourceABI

public enum PlaybackMediaKind: UInt32, Equatable, Sendable {
    case unknown
    case audioCD
    case dataCD
    case dvdOrBluRay
    case confirmedSACD = 4
}

public struct PlaybackMediaFacts: Equatable, Sendable {
    /// Changes whenever the host detects media replacement, even in the same drive.
    public let mediaID: UUID
    public let generation: UInt64
    public let kind: PlaybackMediaKind
    public let audioTrackCount: UInt32
    public let sectorCount: UInt64?
    public let isMounted: Bool?
    public let isEjectable: Bool

    public init(
        mediaID: UUID, generation: UInt64, kind: PlaybackMediaKind, audioTrackCount: UInt32 = 0,
        sectorCount: UInt64? = nil, isMounted: Bool? = nil, isEjectable: Bool = false
    ) {
        self.mediaID = mediaID
        self.generation = generation
        self.kind = kind
        self.audioTrackCount = audioTrackCount
        self.sectorCount = sectorCount
        self.isMounted = isMounted
        self.isEjectable = isEjectable
    }
}

public struct PlaybackSourceCapabilities: OptionSet, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let seek = Self(rawValue: UInt64(CDP_CAPABILITY_SEEK))
    public static let toleratesLongReadStalls = Self(rawValue: UInt64(CDP_CAPABILITY_TOLERATES_LONG_READ_STALLS))
}

public enum PlaybackProviderMatchDisposition: UInt32, Equatable, Sendable {
    case noMatch
    case possible
    case supported
}

public struct PlaybackProviderMatch: Equatable, Sendable {
    public let disposition: PlaybackProviderMatchDisposition
    public let capabilities: PlaybackSourceCapabilities

    public init(
        disposition: PlaybackProviderMatchDisposition,
        capabilities: PlaybackSourceCapabilities = []
    ) {
        self.disposition = disposition
        self.capabilities = capabilities
    }
}

public enum PlaybackChannelOrder: UInt32, Equatable, Sendable {
    case stereoInterleavedLeftRight = 1
}

public enum PlaybackSampleEncoding: UInt32, Equatable, Sendable {
    case signedInteger = 1
}

public enum PlaybackValidBitsAlignment: UInt32, Equatable, Sendable {
    case leastSignificant = 1
    case mostSignificant = 2
}

public enum PlaybackByteOrder: UInt32, Equatable, Sendable {
    case littleEndian = 1
}

public struct PlaybackPCMFormat: Equatable, Sendable {
    public let sampleRateHz: UInt32
    public let channelOrder: PlaybackChannelOrder
    public let encoding: PlaybackSampleEncoding
    public let containerBits: UInt16
    public let validBits: UInt16
    public let validBitsAlignment: PlaybackValidBitsAlignment
    public let byteOrder: PlaybackByteOrder

    public init(
        sampleRateHz: UInt32,
        channelOrder: PlaybackChannelOrder = .stereoInterleavedLeftRight,
        encoding: PlaybackSampleEncoding = .signedInteger,
        containerBits: UInt16,
        validBits: UInt16,
        validBitsAlignment: PlaybackValidBitsAlignment,
        byteOrder: PlaybackByteOrder = .littleEndian
    ) {
        self.sampleRateHz = sampleRateHz
        self.channelOrder = channelOrder
        self.encoding = encoding
        self.containerBits = containerBits
        self.validBits = validBits
        self.validBitsAlignment = validBitsAlignment
        self.byteOrder = byteOrder
    }

    public static let compactDisc = Self(
        sampleRateHz: 44_100, containerBits: 16, validBits: 16, validBitsAlignment: .leastSignificant
    )

    public static func sacdPCM(sampleRateHz: UInt32) -> Self {
        Self(
            sampleRateHz: sampleRateHz, containerBits: 32, validBits: 24,
            validBitsAlignment: .mostSignificant
        )
    }

    public var bytesPerFrame: UInt32 { UInt32(containerBits / 8) * 2 }

    public func validate() throws {
        guard sampleRateHz > 0 else { throw PlaybackSourceContractError.invalidFormat("Sample rate must be nonzero.") }
        guard channelOrder == .stereoInterleavedLeftRight,
              encoding == .signedInteger,
              byteOrder == .littleEndian else {
            throw PlaybackSourceContractError.invalidFormat("Only little-endian interleaved stereo signed PCM is supported.")
        }
        let isCD = containerBits == 16 && validBits == 16 && validBitsAlignment == .leastSignificant
        let isWidePCM = containerBits == 32 && validBits == 24 && validBitsAlignment == .mostSignificant
        guard isCD || isWidePCM else {
            throw PlaybackSourceContractError.invalidFormat("PCM must be 16-bit or left-aligned 24-bit in a 32-bit container.")
        }
    }
}

public struct PlaybackTrack: Equatable, Sendable {
    public let number: UInt32
    public let startFrame: UInt64
    public let frameCount: UInt64

    public init(number: UInt32, startFrame: UInt64, frameCount: UInt64) {
        self.number = number
        self.startFrame = startFrame
        self.frameCount = frameCount
    }

    public var endFrame: UInt64? {
        let (endFrame, overflow) = startFrame.addingReportingOverflow(frameCount)
        return overflow ? nil : endFrame
    }
}

public struct PlaybackTimeline: Equatable, Sendable {
    public let tracks: [PlaybackTrack]
    public let totalFrames: UInt64

    public init(tracks: [PlaybackTrack]) throws {
        guard !tracks.isEmpty else { throw PlaybackSourceContractError.invalidTimeline("Timeline must contain at least one track.") }
        var nextFrame: UInt64 = 0
        var previousNumber: UInt32 = 0
        for track in tracks {
            guard track.number > previousNumber,
                  track.frameCount > 0,
                  track.startFrame == nextFrame,
                  let endFrame = track.endFrame else {
                throw PlaybackSourceContractError.invalidTimeline("Tracks must be numbered, nonempty, ordered and contiguous from frame zero.")
            }
            nextFrame = endFrame
            previousNumber = track.number
        }
        self.tracks = tracks
        totalFrames = nextFrame
    }

    public func validate(_ position: PlaybackPosition) throws {
        guard position.timelineFrame <= totalFrames else {
            throw PlaybackSourceContractError.invalidPosition
        }
    }
}

public struct PlaybackPosition: Equatable, Sendable {
    public let timelineFrame: UInt64

    public init(timelineFrame: UInt64) { self.timelineFrame = timelineFrame }
}

public enum PlaybackSectorFormat: UInt32, Equatable, Sendable {
    case cdAudio2352 = 1
    case cookedData2048 = 2
}

/// Host-owned producer state for one source read. It is valid only during that read, and the
/// source passes it unchanged to host reads made for it.
public struct PlaybackReadContext: Sendable {
    public let bufferedFrames: UInt64
    public let isBuffering: Bool
    public let beginsPlayback: Bool
    let producer: PCMReadContext

    public init(bufferedFrames: UInt64 = 0, isBuffering: Bool = true, beginsPlayback: Bool = false) {
        self.init(PCMReadContext(
            bufferedFrames: Int(clamping: bufferedFrames), buffering: isBuffering, beginsPlayback: beginsPlayback
        ))
    }

    init(_ producer: PCMReadContext) {
        bufferedFrames = UInt64(max(0, producer.bufferedFrames))
        isBuffering = producer.buffering
        beginsPlayback = producer.beginsPlayback
        self.producer = producer
    }

    public func checkCancellation() throws {
        try producer.checkCancellation()
    }
}

public enum PlaybackCDAudio {
    /// The most sectors one recovered CD audio read may request.
    public static let maximumSectorsPerRead = 33
    public static let maximumTracks = 99
}

public struct PlaybackCDTrackEntry: Equatable, Sendable {
    public let number: UInt32
    public let session: UInt32
    public let startSector: UInt64
    public let sectorCount: UInt64
    public let isAudio: Bool
    public let hasPreEmphasis: Bool
    public let isFourChannel: Bool

    public init(
        number: UInt32, session: UInt32, startSector: UInt64, sectorCount: UInt64,
        isAudio: Bool, hasPreEmphasis: Bool = false, isFourChannel: Bool = false
    ) {
        self.number = number
        self.session = session
        self.startSector = startSector
        self.sectorCount = sectorCount
        self.isAudio = isAudio
        self.hasPreEmphasis = hasPreEmphasis
        self.isFourChannel = isFourChannel
    }
}

/// The track table the host verified against the disc itself, in increasing track order.
public struct PlaybackCDTableOfContents: Equatable, Sendable {
    public let tracks: [PlaybackCDTrackEntry]
    public let leadOutSector: UInt64

    public init(tracks: [PlaybackCDTrackEntry], leadOutSector: UInt64) {
        self.tracks = tracks
        self.leadOutSector = leadOutSector
    }
}

/// Recovered CD audio: interleaved stereo Int16 samples for whole sectors.
public struct PlaybackCDAudioBlock: Equatable, Sendable {
    public let samples: [Int16]
    /// Sectors newly concealed by this read.
    public let concealedSectors: UInt64
    public let isUnverified: Bool

    public init(samples: [Int16], concealedSectors: UInt64 = 0, isUnverified: Bool = false) {
        self.samples = samples
        self.concealedSectors = concealedSectors
        self.isUnverified = isUnverified
    }
}

public protocol PlaybackHostServices: Sendable {
    /// Read-only sector access. Calls run on the source's producer/session executor.
    func readSectors(
        format: PlaybackSectorFormat, firstSector: UInt64, sectorCount: UInt32
    ) throws -> Data
    func readSectors(
        format: PlaybackSectorFormat, firstSector: UInt64, sectorCount: UInt32,
        context: PlaybackReadContext
    ) throws -> Data
    func validateMedia(_ media: PlaybackMediaFacts) throws
    var isCancelled: Bool { get }
    /// The verified CD table of contents, available after open.
    func compactDiscTableOfContents() throws -> PlaybackCDTableOfContents
    /// Reads whole sectors inside one audio track through the host's read recovery. The host
    /// keeps retry policy, drive speed and sector bounds.
    func readCompactDiscAudio(
        trackNumber: UInt32, firstSector: UInt64, sectorCount: UInt32, context: PlaybackReadContext
    ) throws -> PlaybackCDAudioBlock
}

extension PlaybackHostServices {
    public func readSectors(
        format: PlaybackSectorFormat, firstSector: UInt64, sectorCount: UInt32,
        context: PlaybackReadContext
    ) throws -> Data {
        try context.checkCancellation()
        return try readSectors(format: format, firstSector: firstSector, sectorCount: sectorCount)
    }

    public func compactDiscTableOfContents() throws -> PlaybackCDTableOfContents {
        throw PlaybackSourceContractError.unsupportedHostService
    }

    public func readCompactDiscAudio(
        trackNumber: UInt32, firstSector: UInt64, sectorCount: UInt32, context: PlaybackReadContext
    ) throws -> PlaybackCDAudioBlock {
        throw PlaybackSourceContractError.unsupportedHostService
    }
}

/// A typed host read failure. Refusals and removal are final; sources must not retry them.
public struct PlaybackReadFailure: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case accessRefused
        case mediaGone
        case mediumError
        case failed
    }

    public let kind: Kind
    public let message: String
    public let systemCode: Int32

    public init(kind: Kind, message: String, systemCode: Int32 = 0) {
        self.kind = kind
        self.message = message
        self.systemCode = systemCode
    }
}

public enum PlaybackSourceContractError: Error, Equatable, Sendable {
    case invalidFormat(String)
    case invalidTimeline(String)
    case invalidPosition
    case invalidRead(String)
    case mediaChanged
    case cancelled
    case unsupportedMedia
    case unsupportedHostService
    case readFailure(PlaybackReadFailure)
    case failed(code: Int32, message: String)
}

extension PlaybackSourceContractError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidFormat(let message), .invalidTimeline(let message), .invalidRead(let message),
             .failed(_, let message):
            message
        case .readFailure(let failure): failure.message
        case .invalidPosition: "The PCM frame request is outside the disc."
        case .mediaChanged: "The disc changed during playback."
        case .cancelled: "The read was cancelled."
        case .unsupportedMedia: "CD Player cannot play this disc's audio format."
        case .unsupportedHostService: "The playback source needs a service this version of CD Player does not provide."
        }
    }
}

public struct PlaybackPCMBlock: Equatable, Sendable {
    public let data: Data
    public let frameCount: UInt32
    public let isEndOfStream: Bool
    /// The timeline track of the returned frames, or 0 when unknown.
    public let trackNumber: UInt32
    /// Source units newly concealed by this read, for example CD sectors.
    public let concealedUnits: UInt64
    public let isUnverified: Bool

    public init(
        data: Data, frameCount: UInt32, isEndOfStream: Bool, trackNumber: UInt32 = 0,
        concealedUnits: UInt64 = 0, isUnverified: Bool = false
    ) {
        self.data = data
        self.frameCount = frameCount
        self.isEndOfStream = isEndOfStream
        self.trackNumber = trackNumber
        self.concealedUnits = concealedUnits
        self.isUnverified = isUnverified
    }

    public func validate(maxFrames: UInt32, remainingFrames: UInt64, format: PlaybackPCMFormat) throws {
        try format.validate()
        guard maxFrames > 0 else {
            throw PlaybackSourceContractError.invalidRead("The requested frame count must be positive.")
        }
        guard frameCount <= maxFrames else {
            throw PlaybackSourceContractError.invalidRead("The source returned more frames than requested.")
        }
        let byteCount = UInt64(frameCount) * UInt64(format.bytesPerFrame)
        guard byteCount == UInt64(data.count) else {
            throw PlaybackSourceContractError.invalidRead("The PCM byte count does not match the returned frame count.")
        }
        guard UInt64(frameCount) <= remainingFrames else {
            throw PlaybackSourceContractError.invalidRead("The source returned frames beyond the timeline.")
        }
        guard isEndOfStream == (UInt64(frameCount) == remainingFrames) else {
            throw PlaybackSourceContractError.invalidRead("End of stream must coincide with the end of the timeline.")
        }
    }
}

/// Provider and source calls are serialized on the host's source executor. Implementations must not
/// access optical devices directly; sector I/O is supplied by the host after user-initiated Play.
public protocol PlaybackSourceProvider: Sendable {
    var identifier: String { get }
    func match(_ media: PlaybackMediaFacts) -> PlaybackProviderMatch
    func open(_ media: PlaybackMediaFacts, using host: any PlaybackHostServices) throws -> any PlaybackSource
}

public protocol PlaybackSource: Sendable {
    var format: PlaybackPCMFormat { get }
    var timeline: PlaybackTimeline { get }
    var capabilities: PlaybackSourceCapabilities { get }
    func prepare(at position: PlaybackPosition) throws
    func read(maxFrames: UInt32, context: PlaybackReadContext) throws -> PlaybackPCMBlock
    func seek(to position: PlaybackPosition) throws
    func stop() throws
    func close() throws
}
