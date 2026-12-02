import Foundation
import PlaybackSourceABI
import Testing
@testable import CDKit

private final class FakePlaybackHost: PlaybackHostServices, @unchecked Sendable {
    private let lock = NSLock()
    private var mediaID: UUID
    private var generation: UInt64
    private var cancelled = false

    init(mediaID: UUID, generation: UInt64) {
        self.mediaID = mediaID
        self.generation = generation
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func replaceMedia(mediaID: UUID? = nil, generation: UInt64) {
        lock.withLock {
            if let mediaID { self.mediaID = mediaID }
            self.generation = generation
        }
    }

    func cancel() { lock.withLock { cancelled = true } }

    func readSectors(
        format: PlaybackSectorFormat, firstSector: UInt64, sectorCount: UInt32
    ) throws -> Data {
        guard !isCancelled else { throw PlaybackSourceContractError.cancelled }
        guard sectorCount > 0 else {
            throw PlaybackSourceContractError.invalidRead("Sector count must be positive.")
        }
        let bytesPerSector = format == .cdAudio2352 ? 2_352 : 2_048
        return Data(repeating: 0, count: Int(sectorCount) * bytesPerSector)
    }

    func validateMedia(_ media: PlaybackMediaFacts) throws {
        if isCancelled { throw PlaybackSourceContractError.cancelled }
        guard lock.withLock({ self.mediaID == media.mediaID && generation == media.generation }) else {
            throw PlaybackSourceContractError.mediaChanged
        }
    }
}

private final class FakePlaybackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCloseCount = 0

    var closeCount: Int { lock.withLock { recordedCloseCount } }

    func recordClose() { lock.withLock { recordedCloseCount += 1 } }
}

private final class FakePlaybackSource: PlaybackSource, @unchecked Sendable {
    let format = PlaybackPCMFormat.compactDisc
    let timeline: PlaybackTimeline
    let capabilities: PlaybackSourceCapabilities = [.seek]

    private let media: PlaybackMediaFacts
    private let host: any PlaybackHostServices
    private let probe: FakePlaybackProbe
    private(set) var closed = false
    private var cursor: UInt64 = 0
    private var isPrepared = false

    init(media: PlaybackMediaFacts, host: any PlaybackHostServices, probe: FakePlaybackProbe) throws {
        self.media = media
        self.host = host
        self.probe = probe
        timeline = try PlaybackTimeline(tracks: [
            PlaybackTrack(number: 1, startFrame: 0, frameCount: 6)
        ])
    }

    func prepare(at position: PlaybackPosition) throws {
        guard !closed else { throw PlaybackSourceContractError.failed(code: 1, message: "Source is closed.") }
        try host.validateMedia(media)
        try timeline.validate(position)
        cursor = position.timelineFrame
        isPrepared = true
    }

    func read(maxFrames: UInt32, context: PlaybackReadContext) throws -> PlaybackPCMBlock {
        guard isPrepared, !closed else {
            throw PlaybackSourceContractError.failed(code: 2, message: "Source is not prepared.")
        }
        try host.validateMedia(media)
        guard maxFrames > 0 else {
            throw PlaybackSourceContractError.invalidRead("The requested frame count must be positive.")
        }
        let remaining = timeline.totalFrames - cursor
        let framesRead = min(UInt64(maxFrames), remaining)
        let block = PlaybackPCMBlock(
            data: Data(repeating: 0x34, count: Int(framesRead) * Int(format.bytesPerFrame)),
            frameCount: UInt32(framesRead),
            isEndOfStream: framesRead == remaining
        )
        try block.validate(maxFrames: maxFrames, remainingFrames: remaining, format: format)
        cursor += framesRead
        return block
    }

    func seek(to position: PlaybackPosition) throws {
        guard capabilities.contains(.seek) else { throw PlaybackSourceContractError.invalidPosition }
        try host.validateMedia(media)
        try timeline.validate(position)
        cursor = position.timelineFrame
    }

    func stop() throws { isPrepared = false }

    func close() throws {
        guard !closed else { throw PlaybackSourceContractError.failed(code: 3, message: "Source was closed twice.") }
        closed = true
        probe.recordClose()
    }
}

private struct FakePlaybackProvider: PlaybackSourceProvider {
    let probe: FakePlaybackProbe

    var identifier: String { "io.github.ylau674.CDPlayer.test-source" }

    func match(_ media: PlaybackMediaFacts) -> PlaybackProviderMatch {
        PlaybackProviderMatch(
            disposition: media.kind == .audioCD ? .supported : .noMatch,
            capabilities: media.kind == .audioCD ? [.seek] : []
        )
    }

    func open(_ media: PlaybackMediaFacts, using host: any PlaybackHostServices) throws -> any PlaybackSource {
        try host.validateMedia(media)
        return try FakePlaybackSource(media: media, host: host, probe: probe)
    }
}

private func sampleMedia(generation: UInt64 = 1, kind: PlaybackMediaKind = .audioCD) -> PlaybackMediaFacts {
    PlaybackMediaFacts(
        mediaID: UUID(), generation: generation, kind: kind, audioTrackCount: 1,
        isMounted: false, isEjectable: true
    )
}

@Test func playbackSourceABIVersionAndDescriptorSizeAreChecked() {
    #expect(CDP_SOURCE_ABI_VERSION_V1 == 0x0001_0002)
    #expect(!cdp_source_provider_has_compatible_abi_v1(nil))

    var descriptor = CDPSourceProviderV1()
    descriptor.struct_size = UInt32(MemoryLayout<CDPSourceProviderV1>.size)
    descriptor.abi_version = UInt32(CDP_SOURCE_ABI_VERSION_V1)
    #expect(cdp_source_provider_has_compatible_abi_v1(&descriptor))

    descriptor.abi_version += 1
    #expect(!cdp_source_provider_has_compatible_abi_v1(&descriptor))
    descriptor.abi_version = UInt32(CDP_SOURCE_ABI_VERSION_V1)
    descriptor.struct_size = 0
    #expect(!cdp_source_provider_has_compatible_abi_v1(&descriptor))
}

@Test func playbackSourceABI12CarriesConfirmedSACDFactsAndSelectedRate() {
    let media = PlaybackMediaFacts(
        mediaID: UUID(), generation: 3, kind: .confirmedSACD,
        sectorCount: 123_456, isMounted: false, isEjectable: true
    )
    let facts = CDPMediaFactsV1(media)
    #expect(facts.kind == UInt32(CDP_MEDIA_CONFIRMED_SACD.rawValue))
    #expect(facts.sector_count == 123_456)

    let bridge = CHostBridge(
        host: FakePlaybackHost(mediaID: media.mediaID, generation: media.generation),
        media: media,
        selectedOutputRateHz: 88_200
    )
    #expect(bridge.services.pointee.selected_output_rate_hz == 88_200)
}

@Test func playbackPCMFormatsDescribeCDAndLeftAlignedSACD() throws {
    try PlaybackPCMFormat.compactDisc.validate()
    #expect(PlaybackPCMFormat.compactDisc.sampleRateHz == 44_100)
    #expect(PlaybackPCMFormat.compactDisc.bytesPerFrame == 4)

    for rate: UInt32 in [44_100, 88_200] {
        let sacd = PlaybackPCMFormat.sacdPCM(sampleRateHz: rate)
        try sacd.validate()
        #expect(sacd.containerBits == 32)
        #expect(sacd.validBits == 24)
        #expect(sacd.validBitsAlignment == .mostSignificant)
        #expect(sacd.bytesPerFrame == 8)
    }
}

@Test func playbackPCMFormatRejectsUnsupportedSampleRepresentations() {
    let invalidFormats = [
        PlaybackPCMFormat(sampleRateHz: 0, containerBits: 16, validBits: 16, validBitsAlignment: .leastSignificant),
        PlaybackPCMFormat(sampleRateHz: 44_100, containerBits: 32, validBits: 24, validBitsAlignment: .leastSignificant),
        PlaybackPCMFormat(sampleRateHz: 44_100, containerBits: 16, validBits: 12, validBitsAlignment: .leastSignificant)
    ]
    for format in invalidFormats {
        #expect(throws: PlaybackSourceContractError.self) { try format.validate() }
    }
}

@Test func playbackTimelineMustBeContiguousNonemptyAndOverflowSafe() throws {
    let timeline = try PlaybackTimeline(tracks: [
        PlaybackTrack(number: 2, startFrame: 0, frameCount: 4),
        PlaybackTrack(number: 3, startFrame: 4, frameCount: 5)
    ])
    #expect(timeline.totalFrames == 9)
    try timeline.validate(PlaybackPosition(timelineFrame: 9))
    #expect(throws: PlaybackSourceContractError.self) {
        try timeline.validate(PlaybackPosition(timelineFrame: 10))
    }

    let invalidTimelines = [
        [PlaybackTrack(number: 1, startFrame: 1, frameCount: 2)],
        [PlaybackTrack(number: 1, startFrame: 0, frameCount: 0)],
        [PlaybackTrack(number: 1, startFrame: 0, frameCount: 2), PlaybackTrack(number: 2, startFrame: 3, frameCount: 1)],
        [
            PlaybackTrack(number: 1, startFrame: 0, frameCount: UInt64.max),
            PlaybackTrack(number: 2, startFrame: UInt64.max, frameCount: 1)
        ],
        [PlaybackTrack(number: 2, startFrame: 0, frameCount: 1), PlaybackTrack(number: 1, startFrame: 1, frameCount: 1)]
    ]
    for tracks in invalidTimelines {
        #expect(throws: PlaybackSourceContractError.self) { try PlaybackTimeline(tracks: tracks) }
    }
    #expect(throws: PlaybackSourceContractError.self) { try PlaybackTimeline(tracks: []) }
}

@Test func playbackReadContractAllowsShortProgressButRequiresExactEOF() throws {
    let format = PlaybackPCMFormat.compactDisc
    try PlaybackPCMBlock(data: Data(repeating: 0, count: 4), frameCount: 1, isEndOfStream: false)
        .validate(maxFrames: 3, remainingFrames: 5, format: format)
    try PlaybackPCMBlock(data: Data(repeating: 0, count: 8), frameCount: 2, isEndOfStream: true)
        .validate(maxFrames: 3, remainingFrames: 2, format: format)
    try PlaybackPCMBlock(data: Data(), frameCount: 0, isEndOfStream: true)
        .validate(maxFrames: 3, remainingFrames: 0, format: format)

    let invalidReads = [
        (PlaybackPCMBlock(data: Data(repeating: 0, count: 8), frameCount: 2, isEndOfStream: false), UInt32(1), UInt64(2)),
        (PlaybackPCMBlock(data: Data(repeating: 0, count: 3), frameCount: 1, isEndOfStream: false), UInt32(1), UInt64(2)),
        (PlaybackPCMBlock(data: Data(), frameCount: 0, isEndOfStream: true), UInt32(1), UInt64(2)),
        (PlaybackPCMBlock(data: Data(repeating: 0, count: 4), frameCount: 1, isEndOfStream: true), UInt32(1), UInt64(2)),
        (PlaybackPCMBlock(data: Data(), frameCount: 0, isEndOfStream: true), UInt32(0), UInt64(0))
    ]
    for (block, maxFrames, remainingFrames) in invalidReads {
        #expect(throws: PlaybackSourceContractError.self) {
            try block.validate(maxFrames: maxFrames, remainingFrames: remainingFrames, format: format)
        }
    }
}

@Test func fakeProviderSupportsMatchSeekBoundedReadsAndRepeatedStartStop() throws {
    let media = sampleMedia()
    let host = FakePlaybackHost(mediaID: media.mediaID, generation: 1)
    let probe = FakePlaybackProbe()
    let provider = FakePlaybackProvider(probe: probe)
    #expect(provider.match(media).disposition == .supported)
    #expect(provider.match(sampleMedia(kind: .dataCD)).disposition == .noMatch)

    let source = try provider.open(media, using: host)
    try source.prepare(at: PlaybackPosition(timelineFrame: 1))
    let first = try source.read(maxFrames: 2, context: PlaybackReadContext())
    #expect(first.frameCount == 2)
    #expect(first.data.count == 8)
    #expect(!first.isEndOfStream)
    try source.seek(to: PlaybackPosition(timelineFrame: 5))
    let last = try source.read(maxFrames: 2, context: PlaybackReadContext())
    #expect(last.frameCount == 1)
    #expect(last.isEndOfStream)
    try source.stop()
    try source.stop()
    try source.prepare(at: PlaybackPosition(timelineFrame: 0))
    #expect(try source.read(maxFrames: 1, context: PlaybackReadContext()).frameCount == 1)
    try source.stop()
    try source.close()
    #expect(probe.closeCount == 1)
}

@Test func fakeProviderClosesAfterPrepareFailureAndRejectsStaleOrCancelledMedia() throws {
    let media = sampleMedia()
    let host = FakePlaybackHost(mediaID: media.mediaID, generation: 1)
    let probe = FakePlaybackProbe()
    let provider = FakePlaybackProvider(probe: probe)

    let source = try provider.open(media, using: host)
    #expect(throws: PlaybackSourceContractError.self) {
        try source.prepare(at: PlaybackPosition(timelineFrame: 7))
    }
    try source.close()
    #expect(probe.closeCount == 1)

    let activeHost = FakePlaybackHost(mediaID: media.mediaID, generation: 1)
    let staleSource = try provider.open(media, using: activeHost)
    activeHost.replaceMedia(mediaID: UUID(), generation: 2)
    #expect(throws: PlaybackSourceContractError.mediaChanged) {
        try staleSource.prepare(at: PlaybackPosition(timelineFrame: 0))
    }
    try staleSource.close()

    let cancelledHost = FakePlaybackHost(mediaID: media.mediaID, generation: 1)
    let cancelledSource = try provider.open(media, using: cancelledHost)
    try cancelledSource.prepare(at: PlaybackPosition(timelineFrame: 0))
    cancelledHost.cancel()
    #expect(throws: PlaybackSourceContractError.cancelled) { try cancelledSource.read(maxFrames: 1, context: PlaybackReadContext()) }
    try cancelledSource.close()
}

@Test func hostSectorAccessIsReadOnlyTypedAndHonorsCancellation() throws {
    let media = sampleMedia()
    let host = FakePlaybackHost(mediaID: media.mediaID, generation: media.generation)
    #expect(try host.readSectors(format: .cdAudio2352, firstSector: 10, sectorCount: 2).count == 4_704)
    #expect(try host.readSectors(format: .cookedData2048, firstSector: 20, sectorCount: 2).count == 4_096)
    #expect(throws: PlaybackSourceContractError.self) {
        try host.readSectors(format: .cookedData2048, firstSector: 20, sectorCount: 0)
    }
    host.cancel()
    #expect(throws: PlaybackSourceContractError.cancelled) {
        try host.readSectors(format: .cookedData2048, firstSector: 20, sectorCount: 1)
    }
}

@Test func playbackSourceABIV1_2CarriesCDAudioRecoveryStatusWithFixedLayouts() {
    #expect(CDP_SOURCE_ABI_MINOR_V1 == 2)
    #expect(CDP_CD_AUDIO_MAX_SECTORS_PER_READ == UInt32(PlaybackCDAudio.maximumSectorsPerRead))
    #expect(CDP_CD_TOC_MAX_TRACKS == UInt32(PlaybackCDAudio.maximumTracks))
    #expect(MemoryLayout<CDPReadRequestV1>.size == 16)
    #expect(MemoryLayout<CDPCDTrackEntryV1>.size == 32)
    #expect(MemoryLayout<CDPCDTableOfContentsV1>.size == 16 + 99 * 32)
    #expect(MemoryLayout<CDPCDAudioReadResultV1>.size == 16)
    #expect(MemoryLayout<CDPReadResultV1>.size == 32)
    #expect(CDP_ERROR_ACCESS_REFUSED.rawValue == 8)
    #expect(CDP_ERROR_UNSUPPORTED_SERVICE.rawValue == 11)
    #expect(Int32(CDP_ERROR_INTERNAL.rawValue) == DiscSessionPlaybackHost.internalErrorCode)
}
