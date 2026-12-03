import Foundation
import CDAudioCore
import CDAudioProvider
import Dispatch
import PlaybackSourceABI
import Testing
@testable import CDKit

/// The CD provider the app loads from Contents/PlugIns, linked so tests cross the same C ABI.
@Sendable func linkedCDProvider() throws -> any PlaybackSourceProvider {
    try PlaybackPlugIns.linkedProvider(cdplayer_source_provider_v1)
}

extension DiscPCMSource {
    init(session: DiscSession, readPacing: DiscReadPacingPolicy = .steady) throws {
        try self.init(session: session, readPacing: readPacing, provider: linkedCDProvider)
    }
}

@Test func cdProviderUsesMetadataOnlyMatching() throws {
    let module = try linkedCDProvider()
    #expect(module.identifier == "io.github.ylau674.CDPlayer.cd-audio")
    let audioCD = PlaybackMediaFacts(
        mediaID: UUID(), generation: 1, kind: .audioCD, audioTrackCount: 2, isMounted: false, isEjectable: true
    )
    let dataCD = PlaybackMediaFacts(
        mediaID: UUID(), generation: 1, kind: .dataCD, isMounted: false, isEjectable: true
    )
    let opticalDisc = PlaybackMediaFacts(
        mediaID: UUID(), generation: 1, kind: .dvdOrBluRay, isMounted: false, isEjectable: true
    )
    let emptyAudioCD = PlaybackMediaFacts(
        mediaID: UUID(), generation: 1, kind: .audioCD, audioTrackCount: 0, isMounted: false, isEjectable: true
    )

    #expect(module.match(audioCD).disposition == .possible)
    #expect(module.match(audioCD).capabilities.contains(.seek))
    #expect(module.match(dataCD).disposition == .noMatch)
    #expect(module.match(opticalDisc).disposition == .noMatch)
    #expect(module.match(emptyAudioCD).disposition == .noMatch)
}

private func moduleSession(
    _ data: Data = tocFixture(), facts: PlaybackMediaFacts? = nil
) async throws -> (DiscSession, FakeCDSectorSource) {
    let table = try CDTableOfContents(data: data)
    let media = OpticalMedia(
        id: 10, bsdName: "disk4", contents: .audioCD(table), isMounted: false, isEjectable: true,
        playbackFacts: facts
    )
    let opener = FakeDiscOpener(tableOfContents: data)
    let session = try await DiscSession.open(media, driveID: 1, tableOfContents: table, opener: opener)
    return (session, try #require(opener.discs.first))
}

private func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result { try body() })
        }
    }
}

/// The pre-M11.3 session reader, kept as an oracle for the contract path.
private struct LegacyDiscPCMSource {
    let session: DiscSession

    func read(at frame: UInt64, maxFrames: Int, context: PCMReadContext) throws -> PCMReadResult {
        let frameCount = session.disc.totalFrames
        guard maxFrames > 0, frame <= frameCount else {
            throw CDReadError(.failed, "The PCM frame request is outside the disc.")
        }
        if frame == frameCount { return PCMReadResult(samples: []) }
        guard let track = session.disc.track(at: frame),
              let position = session.disc.sectorPosition(at: frame) else {
            throw CDReadError(.failed, "The PCM frame has no audio sector.")
        }
        let offset = Int(position.frame)
        let framesPerSector = Int(track.framesPerSector)
        let channels = Int(session.disc.format.channels)
        let limit = min(maxFrames, 33 * framesPerSector - offset)
        let frames = Int(min(UInt64(limit), track.endFrame - frame))
        let sectors = (offset + frames + framesPerSector - 1) / framesPerSector
        let block = try session.readForProducer(
            from: position.sector, count: sectors, track: track, context: context
        )
        return PCMReadResult(
            samples: Array(block.samples[offset * channels..<(offset + frames) * channels]),
            trackNumber: UInt32(track.number),
            concealedSectors: block.concealedSectors, unverified: block.unverified
        )
    }
}

private enum ReadOutcome: Equatable {
    case samples([Int16], track: UInt32, concealed: UInt64, unverified: Bool)
    case failure(code: Int32, message: String, systemStatus: Int32)

    init(_ body: () throws -> PCMReadResult) {
        do {
            let result = try body()
            self = .samples(
                result.samples, track: result.trackNumber, concealed: result.concealedSectors,
                unverified: result.unverified
            )
        } catch {
            let cError = CDError(sourceError: error)
            self = .failure(
                code: cError.code, message: decodeCString(cError.message), systemStatus: cError.systemStatus
            )
        }
    }
}

private func mixedModuleDisc() -> Data {
    tocFixture([
        TOCSessionFixture(tracks: [
            TOCTrackFixture(number: 1, sector: 0, control: 4),
            TOCTrackFixture(number: 2, sector: 3),
            TOCTrackFixture(number: 3, sector: 6),
            TOCTrackFixture(number: 4, sector: 9, control: 4)
        ], leadOut: 11),
        TOCSessionFixture(number: 2, tracks: [
            TOCTrackFixture(number: 5, sector: 20), TOCTrackFixture(number: 6, sector: 23)
        ], leadOut: 27)
    ])
}

@Test(arguments: [DiscRetryPolicy.singlePass, .retry])
func contractCDSourceMatchesTheSessionReaderBitForBit(policy: DiscRetryPolicy) async throws {
    let (legacySession, legacyDisc) = try await moduleSession(mixedModuleDisc())
    let (session, disc) = try await moduleSession(mixedModuleDisc())
    for fake in [legacyDisc, disc] {
        fake.flaggedBytes = [
            FakeCDSectorSource.AudioByte(sector: 4, offset: 10),
            FakeCDSectorSource.AudioByte(sector: 21, offset: 100)
        ]
        fake.unreadableSectors = [25: CDReadError(.mediaError, "The drive could not read sector 25.", systemError: EIO)]
    }
    await legacySession.setRetryPolicy(policy)
    await session.setRetryPolicy(policy)
    let legacy = LegacyDiscPCMSource(session: legacySession)
    let source = try DiscPCMSource(session: session)
    let total = session.disc.totalFrames
    #expect(source.frameCount == total)
    let requests: [(UInt64, Int, PCMReadContext)] = [
        (0, 4_000, PCMReadContext(bufferedFrames: 0, buffering: true, beginsPlayback: true)),
        (1_763, 50, PCMReadContext(bufferedFrames: 132_300, buffering: false)),
        (2_000, 3_000, PCMReadContext()),
        (100, 1, PCMReadContext(bufferedFrames: 588, buffering: false)),
        (5_292, 588, PCMReadContext()),
        (6_000, 9_999, PCMReadContext()),
        (total - 1, 10, PCMReadContext()),
        (total, 1, PCMReadContext()),
        (0, 0, PCMReadContext()),
        (total + 1, 1, PCMReadContext())
    ]
    for (frame, maxFrames, context) in requests {
        let expected = try await offMain { ReadOutcome { try legacy.read(at: frame, maxFrames: maxFrames, context: context) } }
        let actual = try await offMain { ReadOutcome { try source.read(at: frame, maxFrames: maxFrames, context: context) } }
        #expect(actual == expected, "Read at \(frame), max \(maxFrames)")
    }
    #expect(disc.reads == legacyDisc.reads)
    #expect(await session.sectorsClearedByRetry == legacySession.sectorsClearedByRetry)

    legacyDisc.remove()
    disc.remove()
    let expected = try await offMain { ReadOutcome { try legacy.read(at: 0, maxFrames: 588, context: PCMReadContext()) } }
    let actual = try await offMain { ReadOutcome { try source.read(at: 0, maxFrames: 588, context: PCMReadContext()) } }
    #expect(actual == expected)
    if case .failure(let code, _, _) = actual { #expect(code == Int32(CD_DISC_GONE.rawValue)) } else {
        Issue.record("A removed disc must fail its read.")
    }
    await legacySession.close()
    await session.close()
    let closed = try await offMain { ReadOutcome { try source.read(at: 0, maxFrames: 1, context: PCMReadContext()) } }
    let legacyClosed = try await offMain { ReadOutcome { try legacy.read(at: 0, maxFrames: 1, context: PCMReadContext()) } }
    #expect(closed == legacyClosed)
}

@Test func contractCDSourceForwardsProducerCancellation() async throws {
    let (session, disc) = try await moduleSession()
    let source = try DiscPCMSource(session: session)
    let context = PCMReadContext(isCancelled: { true })
    let outcome = try await offMain { ReadOutcome { try source.read(at: 0, maxFrames: 588, context: context) } }
    #expect(outcome == ReadOutcome { throw CancellationError() })
    #expect(disc.reads.isEmpty)
    await session.close()
}

@Test func cdProviderBuildsItsTimelineFromTheHostVerifiedTable() async throws {
    let facts = PlaybackMediaFacts(
        mediaID: UUID(), generation: 3, kind: .audioCD, audioTrackCount: 4, isMounted: false, isEjectable: true
    )
    let (session, disc) = try await moduleSession(mixedModuleDisc(), facts: facts)
    #expect(session.playbackFacts == facts)
    let host = DiscSessionPlaybackHost(session: session)
    let provider = try linkedCDProvider()
    let source = try provider.open(facts, using: host)
    #expect(source.format == .compactDisc)
    #expect(source.timeline.tracks == session.disc.tracks.map {
        PlaybackTrack(number: UInt32($0.number), startFrame: $0.startFrame, frameCount: $0.frameCount)
    })
    #expect(throws: PlaybackSourceContractError.invalidRead("The CD source is not prepared.")) {
        try source.read(maxFrames: 1, context: PlaybackReadContext())
    }
    #expect(throws: PlaybackSourceContractError.unsupportedHostService) {
        try host.readSectors(format: .cdAudio2352, firstSector: 0, sectorCount: 1)
    }
    let context = PlaybackReadContext()
    #expect(throws: PlaybackSourceContractError.self) {
        try host.readCompactDiscAudio(trackNumber: 2, firstSector: 3, sectorCount: 34, context: context)
    }
    #expect(throws: PlaybackSourceContractError.self) {
        try host.readCompactDiscAudio(trackNumber: 2, firstSector: 5, sectorCount: 2, context: context)
    }
    #expect(throws: PlaybackSourceContractError.self) {
        try host.readCompactDiscAudio(trackNumber: 1, firstSector: 0, sectorCount: 1, context: context)
    }
    #expect(disc.reads.isEmpty)

    let stale = PlaybackMediaFacts(
        mediaID: facts.mediaID, generation: 4, kind: .audioCD, audioTrackCount: 4, isMounted: false, isEjectable: true
    )
    #expect(throws: PlaybackSourceContractError.mediaChanged) { try provider.open(stale, using: host) }
    let dataCD = PlaybackMediaFacts(mediaID: facts.mediaID, generation: 3, kind: .dataCD)
    #expect(throws: PlaybackSourceContractError.unsupportedMedia) { try provider.open(dataCD, using: host) }
    try source.close()
    await session.close()
}

@Test @MainActor func aFourChannelDiscIsStillRefusedByTheProducerFormatCheck() async throws {
    let (session, disc) = try await moduleSession(tocFixture([
        TOCSessionFixture(tracks: [TOCTrackFixture(number: 1, sector: 0, control: 8)], leadOut: 750)
    ]))
    let source = try DiscPCMSource(session: session)
    do {
        let playback = try makePCMPlayback(source: source, bufferFrames: 4_096)
        var error = CDError()
        #expect(cd_playback_destroy(playback, &error) == 0)
        Issue.record("A four-channel disc must be refused.")
    } catch let error as AudioPlaybackError {
        #expect(error.code == Int32(CD_FORMAT_UNAVAILABLE.rawValue))
    }
    #expect(disc.reads.isEmpty)
    await session.close()
}
