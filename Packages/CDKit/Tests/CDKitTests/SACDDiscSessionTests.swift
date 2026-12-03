import Foundation
import Testing
@testable import CDKit

// Host-side coverage only: the bounded Master TOC probe, read-only data-sector session, provider
// routing and EXTENSION REQUIRED. Area parsing and PCM conversion belong to the optional extension.

private let testSectorBytes = 2_048

private func sector(_ signature: String) -> Data {
    var bytes = [UInt8](repeating: 0, count: testSectorBytes)
    bytes.replaceSubrange(0 ..< signature.utf8.count, with: signature.utf8)
    return Data(bytes)
}

private func media(sectorCount: UInt64 = 1_000) -> OpticalMedia {
    OpticalMedia(
        id: 20,
        bsdName: "disk4",
        contents: .possibleSACD(.dvd),
        isMounted: false,
        isEjectable: true,
        sizeBytes: sectorCount * UInt64(testSectorBytes)
    )
}

private func sectorMap(
    master: Data = sector("SACDMTOC"),
    backupMaster: Data = sector("INVALID!"),
    audio: [Data] = [Data(repeating: 0x69, count: testSectorBytes)]
) -> [UInt64: Data] {
    var sectors: [UInt64: Data] = [
        510: master,
        520: backupMaster,
        530: sector("INVALID!"),
    ]
    for (offset, data) in audio.enumerated() {
        sectors[549 + UInt64(offset)] = data
    }
    return sectors
}

private final class FakeOpticalDataSectorSource: OpticalDataSectorSource, @unchecked Sendable {
    struct Read: Equatable {
        let firstSector: UInt64
        let count: Int
    }

    let sectorCount: UInt64
    let minimumSpeed: UInt16
    private let lock = NSLock()
    private let sectors: [UInt64: Data]
    private let unreadableSectors: Set<UInt64>
    private var readGate: TestGate?
    private var requestedReads: [Read] = []
    private var speedValue: UInt16 = 5_400
    private var requestedSpeeds: [UInt16] = []
    private var closed = false

    init(
        sectors: [UInt64: Data],
        sectorCount: UInt64 = 1_000,
        minimumSpeed: UInt16 = 1_350,
        unreadableSectors: Set<UInt64> = [],
        readGate: TestGate? = nil
    ) {
        self.sectors = sectors
        self.sectorCount = sectorCount
        self.minimumSpeed = minimumSpeed
        self.unreadableSectors = unreadableSectors
        self.readGate = readGate
    }

    var reads: [Read] { lock.withLock { requestedReads } }
    var speedRequests: [UInt16] { lock.withLock { requestedSpeeds } }
    var reportedSpeed: UInt16 { lock.withLock { speedValue } }
    var isClosed: Bool { lock.withLock { closed } }

    func setReadGate(_ gate: TestGate?) {
        lock.withLock { readGate = gate }
    }

    func read(from firstSector: UInt64, count: Int) throws -> OpticalDataSectorBlock {
        let gate = lock.withLock {
            requestedReads.append(Read(firstSector: firstSector, count: count))
            return readGate
        }
        try gate?.wait()
        guard count > 0, UInt64(count) <= sectorCount,
              firstSector <= sectorCount - UInt64(count) else {
            throw CDReadError(.failed, "The data-sector request is outside the optical disc.")
        }
        var data = Data()
        for offset in 0 ..< count {
            let sectorNumber = firstSector + UInt64(offset)
            guard !unreadableSectors.contains(sectorNumber) else {
                throw CDReadError(.mediaError, "The synthetic sector is unreadable.")
            }
            guard let sectorData = sectors[sectorNumber] else {
                throw CDReadError(.mediaError, "The synthetic sector is missing.")
            }
            data.append(sectorData)
        }
        return OpticalDataSectorBlock(firstSector: firstSector, data: data)
    }

    func speed() throws -> UInt16 {
        lock.withLock { speedValue }
    }

    func setSpeed(_ kilobytesPerSecond: UInt16) throws {
        lock.withLock {
            requestedSpeeds.append(kilobytesPerSecond)
            speedValue = kilobytesPerSecond
        }
    }

    func close() {
        lock.withLock { closed = true }
    }
}

private final class FakeSACDDiscOpener: SACDDiscOpener, @unchecked Sendable {
    struct Open: Equatable {
        let mediaID: UInt64
        let driveID: UInt64
        let onMainThread: Bool
    }

    private let lock = NSLock()
    private let source: FakeOpticalDataSectorSource
    private var requests: [Open] = []

    init(source: FakeOpticalDataSectorSource) {
        self.source = source
    }

    var opens: [Open] { lock.withLock { requests } }

    func open(_ media: OpticalMedia, driveID: UInt64) throws -> any OpticalDataSectorSource {
        lock.withLock {
            requests.append(Open(mediaID: media.id, driveID: driveID, onMainThread: Thread.isMainThread))
        }
        return source
    }
}

/// Stands in for the private extension: one second of silence, reading the first audio sector
/// through the host on each read so host bounds and the unreadable-range record are exercised.
private struct FakeSACDProvider: PlaybackSourceProvider {
    let identifier = "test.sacd"
    let outputRateHz: UInt64
    var refusesDisc = false

    func match(_ media: PlaybackMediaFacts) -> PlaybackProviderMatch {
        media.kind == .confirmedSACD
            ? PlaybackProviderMatch(disposition: .supported, capabilities: [.seek, .toleratesLongReadStalls])
            : PlaybackProviderMatch(disposition: .noMatch)
    }

    func open(_ media: PlaybackMediaFacts, using host: any PlaybackHostServices) throws -> any PlaybackSource {
        try host.validateMedia(media)
        if refusesDisc { throw PlaybackSourceContractError.unsupportedMedia }
        return try FakeSACDSource(rateHz: UInt32(outputRateHz), host: host)
    }
}

private final class FakeSACDSource: PlaybackSource, @unchecked Sendable {
    let format: PlaybackPCMFormat
    let timeline: PlaybackTimeline
    let capabilities: PlaybackSourceCapabilities = [.seek, .toleratesLongReadStalls]
    private let host: any PlaybackHostServices
    private let lock = NSLock()
    private var position: UInt64 = 0

    init(rateHz: UInt32, host: any PlaybackHostServices) throws {
        format = .sacdPCM(sampleRateHz: rateHz)
        timeline = try PlaybackTimeline(tracks: [PlaybackTrack(number: 1, startFrame: 0, frameCount: UInt64(rateHz))])
        self.host = host
    }

    func prepare(at position: PlaybackPosition) throws { try seek(to: position) }

    func seek(to position: PlaybackPosition) throws {
        try timeline.validate(position)
        lock.withLock { self.position = position.timelineFrame }
    }

    func read(maxFrames: UInt32, context: PlaybackReadContext) throws -> PlaybackPCMBlock {
        var concealed: UInt64 = 0
        do {
            _ = try host.readSectors(format: .cookedData2048, firstSector: 549, sectorCount: 1, context: context)
        } catch PlaybackSourceContractError.readFailure(let failure) where failure.kind == .mediumError {
            concealed = 1
        }
        return lock.withLock {
            let frames = UInt32(min(UInt64(maxFrames), timeline.totalFrames - position))
            position += UInt64(frames)
            return PlaybackPCMBlock(
                data: Data(count: Int(frames) * Int(format.bytesPerFrame)), frameCount: frames,
                isEndOfStream: position == timeline.totalFrames, trackNumber: 1, concealedUnits: concealed
            )
        }
    }

    func stop() throws {}
    func close() throws {}
}

private func sacdTestOutput(supportsSourceRate: Bool) -> AudioOutputDevice {
    AudioOutputDevice(
        uid: "test-built-in", deviceID: 1, name: "Test built-in output", transport: .builtIn,
        sampleRate: 48_000, hogOwner: -1, supportsSourceRate: supportsSourceRate,
        hasStereoOutput: true, isDefaultOutput: true, terminalType: 1, usesSpeakers: true,
        restoreRate: 48_000
    )
}

@Test(arguments: [UInt64(88_200), 44_100])
@MainActor func playerOpensSACDOnlyOnPlayAndKeepsTimelineAfterStop(rate: UInt64) async throws {
    let source = FakeOpticalDataSectorSource(sectors: sectorMap())
    let opener = FakeSACDDiscOpener(source: source)
    let candidate = media()
    let service = FakeOpticalService([opticalDrive(media: candidate)])
    let sacdEngine = FakeEngine(playbackSampleRate: Double(rate))
    let outputRates = FakeOutputRateControl(discoveredOutputs: [sacdTestOutput(supportsSourceRate: true)])
    if rate == 44_100 {
        await outputRates.scriptDiscoveries([
            [sacdTestOutput(supportsSourceRate: false)],
            [sacdTestOutput(supportsSourceRate: true)]
        ])
    }
    var requestedProviderRates: [UInt64] = []
    let player = PlayerModel.offline(
        engine: FakeEngine(),
        automaticallyMonitor: false,
        opticalService: service,
        sacdDiscOpener: opener,
        makeSACDEngine: { source in
            #expect(source.format.sampleRateHz == rate)
            return sacdEngine
        },
        makeSACDProvider: { outputRate in
            requestedProviderRates.append(outputRate)
            return FakeSACDProvider(outputRateHz: outputRate)
        },
        outputRateControl: outputRates
    )
    player.startOpticalMonitoring()

    #expect(player.disc == nil)
    #expect(player.controlsEnabled)
    #expect(!player.navigationEnabled)
    #expect(player.statusText == "POSSIBLE SACD")
    #expect(opener.opens.isEmpty)
    #expect(source.reads.isEmpty)

    await player.togglePlayback()

    let timeline = try #require(player.disc)
    #expect(opener.opens == [.init(mediaID: candidate.id, driveID: 1, onMainThread: false)])
    #expect(requestedProviderRates == (rate == 44_100 ? [44_100] : [44_100, rate]))
    #expect(player.sourceFormat == AudioSourceFormat.sacdPCM(sampleRate: rate))
    #expect(player.navigationEnabled)
    #expect(player.formatText == "SACD DSD64 to \(timeline.format.description)")
    #expect(player.statusText == "BUFFERING")
    #expect(await sacdEngine.starts == [0])

    await player.togglePlayback()
    #expect(player.state == .paused)
    #expect(player.statusText == "SACD PAUSED")
    #expect(player.output?.sampleRate == Double(rate))
    #expect(await sacdEngine.pauses == 1)
    #expect(await sacdEngine.stops == 0)
    await player.stopOrEject()
    #expect(player.state == .ready)
    #expect(player.disc == timeline)
    #expect(player.sacdDiscSession == nil)
    #expect(player.sourceText.contains("SACD 1 stereo track"))
    #expect(source.isClosed)
    #expect(await sacdEngine.stops >= 1)
    try await player.shutdown()
}

@Test @MainActor func unreadableSACDRangesSurviveStopUntilTheDiscLeavesTheDrive() async throws {
    let sectorSource = FakeOpticalDataSectorSource(sectors: sectorMap(), unreadableSectors: [549])
    let candidate = media()
    let service = FakeOpticalService([opticalDrive(media: candidate)])
    var sources: [any PlaybackSource] = []
    let player = PlayerModel.offline(
        engine: FakeEngine(),
        automaticallyMonitor: false,
        opticalService: service,
        sacdDiscOpener: FakeSACDDiscOpener(source: sectorSource),
        makeSACDEngine: { source in
            sources.append(source)
            return FakeEngine()
        },
        makeSACDProvider: { FakeSACDProvider(outputRateHz: $0) },
        outputRateControl: FakeOutputRateControl(discoveredOutputs: [sacdTestOutput(supportsSourceRate: true)])
    )
    player.startOpticalMonitoring()
    func playFirstFrames() async throws -> PCM24ReadResult {
        await player.togglePlayback()
        let source = try #require(sources.last)
        return try PlaybackContractPCMSource(source: source).read24(
            at: 0, maxFrames: 588, context: PCMReadContext()
        )
    }
    func failedReads() -> Int { sectorSource.reads.filter { $0.firstSector == 549 }.count }

    let first = try await playFirstFrames()
    #expect(first.concealedSectors == 1)
    #expect(failedReads() == 1)
    await player.stopOrEject()
    #expect(player.sacdDiscSession == nil)

    let afterStop = try await playFirstFrames()
    #expect(sources.count == 2)
    #expect(afterStop.concealedSectors == 1)
    #expect(failedReads() == 1)
    await player.stopOrEject()

    service.emit([opticalDrive()])
    service.emit([opticalDrive(media: candidate)])
    let afterReinsertion = try await playFirstFrames()
    #expect(sources.count == 3)
    #expect(afterReinsertion.concealedSectors == 1)
    #expect(failedReads() == 2)
    try await player.shutdown()
}

@Test @MainActor func playerReportsADiscTheExtensionRefusesReadably() async throws {
    let source = FakeOpticalDataSectorSource(sectors: sectorMap())
    let engine = FakeEngine()
    let player = PlayerModel.offline(
        engine: engine,
        automaticallyMonitor: false,
        opticalService: FakeOpticalService([opticalDrive(media: media())]),
        sacdDiscOpener: FakeSACDDiscOpener(source: source),
        makeSACDProvider: { FakeSACDProvider(outputRateHz: $0, refusesDisc: true) },
        outputRateControl: FakeOutputRateControl(discoveredOutputs: [sacdTestOutput(supportsSourceRate: true)])
    )
    player.startOpticalMonitoring()

    await player.togglePlayback()

    #expect(player.state == .failed)
    #expect(player.statusText == "[ERR] Disc error")
    #expect(player.errorDetail == "CD Player cannot play this disc's audio format.")
    #expect(await engine.starts.isEmpty)
    #expect(source.isClosed)
    try await player.shutdown()
}

@Test @MainActor func confirmedSACDWithoutProviderRequiresExtensionAndNeverStartsPlayback() async throws {
    let source = FakeOpticalDataSectorSource(sectors: sectorMap())
    let engine = FakeEngine()
    let service = FakeOpticalService([opticalDrive(media: media())])
    let player = PlayerModel.offline(
        engine: engine,
        automaticallyMonitor: false,
        opticalService: service,
        sacdDiscOpener: FakeSACDDiscOpener(source: source)
    )
    player.startOpticalMonitoring()

    #expect(player.statusText == "POSSIBLE SACD")
    #expect(source.reads.isEmpty)
    #expect(player.controlsEnabled)

    await player.togglePlayback()

    #expect(player.state == .ready)
    #expect(player.disc == nil)
    #expect(player.statusText == "EXTENSION REQUIRED")
    #expect(player.statusAccessibilityLabel == "Confirmed SACD; install the SACD extension to play")
    #expect(!player.controlsEnabled)
    #expect(!player.navigationEnabled)
    #expect(await engine.starts.isEmpty)
    #expect(source.isClosed)
    try await player.shutdown()
}

@Test @MainActor func possibleSACDProbeRejectsOrdinaryDataMedia() async throws {
    let source = FakeOpticalDataSectorSource(
        sectors: sectorMap(master: sector("INVALID!"), backupMaster: sector("INVALID!"))
    )
    let service = FakeOpticalService([opticalDrive(media: media())])
    let player = PlayerModel.offline(
        engine: FakeEngine(),
        automaticallyMonitor: false,
        opticalService: service,
        sacdDiscOpener: FakeSACDDiscOpener(source: source)
    )
    player.startOpticalMonitoring()

    await player.togglePlayback()

    #expect(player.state == .ready)
    #expect(player.statusText == "NOT AUDIO CD")
    #expect(!player.controlsEnabled)
    #expect(source.isClosed)
    try await player.shutdown()
}

@Test @MainActor func opensOnSessionExecutorAndFallsBackToTheBackupMasterTOC() async throws {
    let source = FakeOpticalDataSectorSource(
        sectors: sectorMap(master: sector("INVALID!"), backupMaster: sector("SACDMTOC"))
    )
    let opener = FakeSACDDiscOpener(source: source)

    let session = try await SACDDiscSession.open(media(), driveID: 7, opener: opener)

    #expect(opener.opens == [.init(mediaID: 20, driveID: 7, onMainThread: false)])
    #expect(await session.isOpen)
    #expect(await session.isConfirmedSACD)
    #expect(source.reads == [
        .init(firstSector: 510, count: 1),
        .init(firstSector: 520, count: 1)
    ])

    let block = try await session.read(from: 549, count: 1)
    #expect(block.data == Data(repeating: 0x69, count: testSectorBytes))
    await session.close()
    #expect(source.isClosed)
}

@Test @MainActor func invalidCandidateAndIncompleteDiscGeometryAreRejectedBeforeOpening() async throws {
    let source = FakeOpticalDataSectorSource(sectors: sectorMap())
    let opener = FakeSACDDiscOpener(source: source)
    let candidates = [
        OpticalMedia(
            id: 20,
            bsdName: "disk4",
            contents: .other("DVD-ROM"),
            isMounted: false,
            isEjectable: true,
            sizeBytes: 1_000 * UInt64(testSectorBytes)
        ),
        OpticalMedia(
            id: 20,
            bsdName: "disk4",
            contents: .possibleSACD(.dvd),
            isMounted: false,
            isEjectable: true,
            sizeBytes: UInt64(testSectorBytes * 1_000 - 1)
        )
    ]

    for candidate in candidates {
        do {
            _ = try await SACDDiscSession.open(candidate, driveID: 7, opener: opener)
            Issue.record("Invalid candidate geometry must be rejected.")
        } catch {
            #expect(error is CDReadError)
        }
    }
    #expect(opener.opens.isEmpty)
}

@Test @MainActor func aDiscSizeChangeOrSectorReadErrorIsReportedAndClosed() async throws {
    let changedSource = FakeOpticalDataSectorSource(sectors: sectorMap(), sectorCount: 999)
    do {
        _ = try await SACDDiscSession.open(
            media(), driveID: 7, opener: FakeSACDDiscOpener(source: changedSource)
        )
        Issue.record("A changed disc size must be rejected.")
    } catch {
        #expect((error as? CDReadError)?.message == "The optical disc size changed before it could be read.")
    }
    #expect(changedSource.isClosed)

    let source = FakeOpticalDataSectorSource(sectors: sectorMap(), unreadableSectors: [549])
    let session = try await SACDDiscSession.open(
        media(), driveID: 7, opener: FakeSACDDiscOpener(source: source)
    )
    do {
        _ = try await session.read(from: 549, count: 1)
        Issue.record("A data-sector error must be reported.")
    } catch {
        #expect((error as? CDReadError)?.kind == .mediaError)
    }
    await session.close()
    #expect(source.isClosed)
}

@Test @MainActor func producerReadsRememberUnreadableRangesForTheOpenDiscSession() async throws {
    let source = FakeOpticalDataSectorSource(sectors: sectorMap(), unreadableSectors: [549])
    let session = try await SACDDiscSession.open(
        media(), driveID: 7, opener: FakeSACDDiscOpener(source: source)
    )
    for _ in 0..<2 {
        do {
            _ = try session.readForProducer(from: 549, count: 1, context: PCMReadContext())
            Issue.record("An unreadable sector must fail.")
        } catch let error as CDReadError {
            #expect(error.kind == .mediaError)
        }
    }
    #expect(source.reads.filter { $0.firstSector == 549 } == [.init(firstSector: 549, count: 1)])
    await session.close()
}

@Test @MainActor func dataDiscSpeedChangesAreDeferredAndRestoredOnClose() async throws {
    let source = FakeOpticalDataSectorSource(sectors: sectorMap())
    let session = try await SACDDiscSession.open(
        media(), driveID: 7, opener: FakeSACDDiscOpener(source: source)
    )
    #expect(await session.minimumSpeed == 1_350)
    #expect(source.speedRequests.isEmpty)
    #expect(try await session.speed() == 5_400)

    try await session.setSpeed(1_350)
    try await session.setSpeed(2_700)
    #expect(try await session.speed() == 2_700)
    #expect(source.speedRequests == [1_350, 2_700])

    let report = await session.close()
    #expect(report.speedChangeAttempted)
    #expect(report.originalSpeed == 5_400)
    #expect(report.restoredSpeed == 5_400)
    #expect(report.speedRestored)
    #expect(source.speedRequests == [1_350, 2_700, 5_400])
    #expect(source.isClosed)
}

@Test @MainActor func cancellationAfterAReadStartsPropagatesAndCloseWaitsForThatRead() async throws {
    let source = FakeOpticalDataSectorSource(sectors: sectorMap())
    let session = try await SACDDiscSession.open(
        media(), driveID: 7, opener: FakeSACDDiscOpener(source: source)
    )
    let gate = TestGate()
    source.setReadGate(gate)
    defer { gate.release() }

    let reading = Task { try await session.read(from: 549, count: 1) }
    try await waitUntil { gate.hasEntered }
    let closing = Task { await session.close() }
    reading.cancel()
    #expect(!source.isClosed)
    gate.release()

    do {
        _ = try await reading.value
        Issue.record("Cancellation must be reported after the blocking read returns.")
    } catch is CancellationError {
        #expect(true)
    }
    let closeReport = await closing.value
    #expect(closeReport.speedRestored)
    #expect(source.isClosed)
}
