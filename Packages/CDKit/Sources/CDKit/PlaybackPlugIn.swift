import Darwin
import Foundation
import OSLog
import PlaybackSourceABI
import Security

/// Why the app refused a provider plug-in. The UI shows only the short description; the detail is logged.
public struct PlaybackPlugInError: LocalizedError, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case missing
        case untrusted
        case unloadable
        case incompatible
    }

    public let reason: Reason
    public let detail: String

    init(_ reason: Reason, _ detail: String) {
        self.reason = reason
        self.detail = detail
    }

    public var errorDescription: String? {
        switch reason {
        case .missing: "The CD playback plug-in is missing."
        case .untrusted: "The CD playback plug-in is not signed with this app."
        case .unloadable, .incompatible: "The CD playback plug-in cannot be loaded."
        }
    }
}

public enum PlaybackPlugIns {
    static let cdAudioBundleName = "CDAudioProvider.bundle"
    private static let cache = LoadedProviderCache()

    /// The CD Audio provider in the app's Contents/PlugIns, loaded and verified on first use.
    /// There is no built-in fallback: a missing or refused plug-in refuses playback.
    public static func bundledCDProvider() throws -> any PlaybackSourceProvider {
        try cache.provider {
            try PlaybackPlugInLoader(
                hostBundleURL: Bundle.main.bundleURL, plugInsURL: Bundle.main.builtInPlugInsURL
            ).load(cdAudioBundleName)
        }
    }

    /// A provider linked into a tool or test; it crosses the same C boundary as a loaded plug-in.
    public static func linkedProvider(_ entry: CDPSourceProviderEntryV1) throws -> any PlaybackSourceProvider {
        try CPlaybackSourceProvider(descriptor: entry())
    }
}

/// Only successful loads are kept, so a refusal is reported again on the next Play.
private final class LoadedProviderCache: @unchecked Sendable {
    private let lock = NSLock()
    private var loaded: (any PlaybackSourceProvider)?

    func provider(_ load: () throws -> any PlaybackSourceProvider) throws -> any PlaybackSourceProvider {
        try lock.withLock {
            if let loaded { return loaded }
            let provider = try load()
            loaded = provider
            return provider
        }
    }
}

/// Loads a provider bundle from the app's own PlugIns directory after checking that the app's
/// signature seals it. Library validation is disabled for the app, so this check is what limits
/// loading to code shipped and signed with the app.
struct PlaybackPlugInLoader {
    typealias SignatureCheck = (_ plugIn: URL, _ host: URL) throws -> Void

    let hostBundleURL: URL
    let plugInsURL: URL?
    var checkSignature: SignatureCheck = Self.checkSealedSignature
    private static let logger = Logger(subsystem: "io.github.ylau674.CDPlayer", category: "PlugIns")

    func load(_ bundleName: String) throws -> CPlaybackSourceProvider {
        do {
            let provider = try resolve(bundleName)
            Self.logger.info("Loaded playback provider \(provider.identifier, privacy: .public)")
            return provider
        } catch let error as PlaybackPlugInError {
            Self.logger.error("Refused playback plug-in \(bundleName, privacy: .public): \(error.detail, privacy: .public)")
            throw error
        }
    }

    private func resolve(_ bundleName: String) throws -> CPlaybackSourceProvider {
        guard let plugInsURL else { throw PlaybackPlugInError(.missing, "The app has no PlugIns directory.") }
        let directory = plugInsURL.resolvingSymlinksInPath().standardizedFileURL
        let bundleURL = directory.appendingPathComponent(bundleName).resolvingSymlinksInPath().standardizedFileURL
        guard bundleURL.deletingLastPathComponent().path == directory.path else {
            throw PlaybackPlugInError(.untrusted, "\(bundleName) resolves outside the PlugIns directory.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundleURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw PlaybackPlugInError(.missing, "\(bundleURL.path) does not exist.")
        }
        guard let executable = Bundle(url: bundleURL)?.executableURL?.resolvingSymlinksInPath().standardizedFileURL,
              FileManager.default.fileExists(atPath: executable.path) else {
            throw PlaybackPlugInError(.missing, "\(bundleName) has no executable.")
        }
        guard executable.path.hasPrefix(bundleURL.path + "/") else {
            throw PlaybackPlugInError(.untrusted, "\(bundleName)'s executable resolves outside the bundle.")
        }
        try checkSignature(bundleURL, hostBundleURL)

        guard let handle = dlopen(executable.path, RTLD_NOW | RTLD_LOCAL) else {
            throw PlaybackPlugInError(.unloadable, dlerror().map { String(cString: $0) } ?? "dlopen failed.")
        }
        guard let symbol = dlsym(handle, CDP_SOURCE_PROVIDER_ENTRY_SYMBOL_V1) else {
            dlclose(handle)
            throw PlaybackPlugInError(.incompatible, "\(bundleName) does not export \(CDP_SOURCE_PROVIDER_ENTRY_SYMBOL_V1).")
        }
        let entry = unsafeBitCast(symbol, to: CDPSourceProviderEntryV1.self)
        do {
            // A loaded provider stays mapped for the life of the process; its sources may outlive any owner.
            return try CPlaybackSourceProvider(descriptor: entry())
        } catch {
            dlclose(handle)
            throw error
        }
    }

    /// The plug-in must be validly signed, sealed into the host's own signature, and share the
    /// host's team (both ad hoc in a local build), so a replaced or added bundle is refused.
    static func checkSealedSignature(plugIn: URL, host: URL) throws {
        let plugInCode = try staticCode(plugIn)
        let hostCode = try staticCode(host)
        try validate(plugInCode, flags: SecCSFlags(rawValue: kSecCSStrictValidate), what: "The plug-in signature")
        try validate(
            hostCode, flags: SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode),
            what: "The app's seal over its plug-ins"
        )
        guard try teamIdentifier(plugInCode) == teamIdentifier(hostCode) else {
            throw PlaybackPlugInError(.untrusted, "The plug-in and the app are signed by different teams.")
        }
    }

    private static func staticCode(_ url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else {
            throw PlaybackPlugInError(.untrusted, "\(url.lastPathComponent) has no readable signature (\(status)).")
        }
        return code
    }

    private static func validate(_ code: SecStaticCode, flags: SecCSFlags, what: String) throws {
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, nil, &error)
        guard status == errSecSuccess else {
            let reason = error?.takeRetainedValue().localizedDescription ?? "status \(status)"
            throw PlaybackPlugInError(.untrusted, "\(what) is invalid: \(reason)")
        }
    }

    private static func teamIdentifier(_ code: SecStaticCode) throws -> String? {
        var information: CFDictionary?
        let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        guard status == errSecSuccess, let information = information as? [String: Any] else {
            throw PlaybackPlugInError(.untrusted, "The signing information is unreadable (\(status)).")
        }
        return information[kSecCodeInfoTeamIdentifier as String] as? String
    }
}

/// A provider behind the C ABI, whether loaded from PlugIns or linked into a tool.
final class CPlaybackSourceProvider: PlaybackSourceProvider, @unchecked Sendable {
    let identifier: String
    // Every callback is checked non-nil before the provider is accepted.
    private let table: CDPSourceProviderV1
    private let selectedOutputRateHz: UInt32

    init(descriptor: UnsafePointer<CDPSourceProviderV1>?, selectedOutputRateHz: UInt32 = 0) throws {
        guard let descriptor, cdp_source_provider_has_compatible_abi_v1(descriptor) else {
            throw PlaybackPlugInError(.incompatible, "The provider's ABI version or descriptor size is not 1.2.")
        }
        let table = descriptor.pointee
        guard table.match != nil, table.open != nil, table.get_source_info != nil, table.prepare != nil,
              table.read != nil, table.seek != nil, table.stop != nil, table.close != nil else {
            throw PlaybackPlugInError(.incompatible, "The provider is missing a required callback.")
        }
        guard let name = table.identifier.map({ String(cString: $0) }), !name.isEmpty else {
            throw PlaybackPlugInError(.incompatible, "The provider has no identifier.")
        }
        identifier = name
        self.table = table
        self.selectedOutputRateHz = selectedOutputRateHz
    }

    func match(_ media: PlaybackMediaFacts) -> PlaybackProviderMatch {
        var facts = CDPMediaFactsV1(media)
        var result = CDPProviderMatchV1()
        result.struct_size = UInt32(MemoryLayout<CDPProviderMatchV1>.size)
        var error = CDPErrorV1()
        guard table.match!(table.context, &facts, &result, &error) == 0,
              let disposition = PlaybackProviderMatchDisposition(rawValue: result.disposition) else {
            return PlaybackProviderMatch(disposition: .noMatch)
        }
        return PlaybackProviderMatch(
            disposition: disposition, capabilities: PlaybackSourceCapabilities(rawValue: result.capabilities)
        )
    }

    func open(_ media: PlaybackMediaFacts, using host: any PlaybackHostServices) throws -> any PlaybackSource {
        let bridge = CHostBridge(host: host, media: media, selectedOutputRateHz: selectedOutputRateHz)
        var facts = CDPMediaFactsV1(media)
        var handle: UnsafeMutableRawPointer?
        var error = CDPErrorV1()
        let status = table.open!(table.context, &facts, bridge.services, &handle, &error)
        guard status == 0 else { throw PlaybackSourceContractError(cStatus: status, error: error) }
        guard let handle else {
            throw PlaybackSourceContractError.failed(
                code: Int32(CDP_ERROR_INTERNAL.rawValue), message: "The provider opened no source."
            )
        }
        return try CPlaybackSource(
            table: table, handle: handle, bridge: bridge, capabilities: match(media).capabilities
        )
    }
}

/// A source behind the C ABI. The lock serializes every call into the provider, including the
/// final close from deinit, so the provider never sees concurrent calls for one handle.
final class CPlaybackSource: PlaybackSource, @unchecked Sendable {
    let format: PlaybackPCMFormat
    let timeline: PlaybackTimeline
    let capabilities: PlaybackSourceCapabilities
    private let table: CDPSourceProviderV1
    private let bridge: CHostBridge
    private let lock = NSLock()
    private var handle: UnsafeMutableRawPointer?
    // Reused across reads; the producer may request far more frames than one read returns.
    private var buffer = UnsafeMutableRawBufferPointer(start: nil, count: 0)
    private static let logger = Logger(subsystem: "io.github.ylau674.CDPlayer", category: "Playback")

    init(
        table: CDPSourceProviderV1, handle: UnsafeMutableRawPointer, bridge: CHostBridge,
        capabilities: PlaybackSourceCapabilities
    ) throws {
        do {
            (format, timeline) = try Self.sourceInfo(table: table, handle: handle)
        } catch {
            var closeError = CDPErrorV1()
            if table.close!(handle, &closeError) != 0 { _ = Unmanaged.passRetained(bridge) }
            throw error
        }
        self.table = table
        self.handle = handle
        self.bridge = bridge
        self.capabilities = capabilities
    }

    deinit {
        if handle != nil {
            do { try close() } catch {
                Self.logger.error("Playback source close failed: \(String(describing: error), privacy: .public)")
            }
        }
        buffer.deallocate()
    }

    private static func sourceInfo(
        table: CDPSourceProviderV1, handle: UnsafeMutableRawPointer
    ) throws -> (PlaybackPCMFormat, PlaybackTimeline) {
        var info = CDPSourceInfoV1()
        info.struct_size = UInt32(MemoryLayout<CDPSourceInfoV1>.size)
        var error = CDPErrorV1()
        let status = table.get_source_info!(handle, &info, &error)
        guard status == 0 else { throw PlaybackSourceContractError(cStatus: status, error: error) }
        guard info.format.struct_size >= MemoryLayout<CDPPCMFormatV1>.size,
              let encoding = PlaybackSampleEncoding(rawValue: info.format.sample_encoding),
              let order = PlaybackChannelOrder(rawValue: info.format.channel_order),
              let alignment = PlaybackValidBitsAlignment(rawValue: info.format.valid_bits_alignment),
              let byteOrder = PlaybackByteOrder(rawValue: info.format.byte_order) else {
            throw PlaybackSourceContractError.invalidFormat("The source format is not recognised.")
        }
        let format = PlaybackPCMFormat(
            sampleRateHz: info.format.sample_rate_hz, channelOrder: order, encoding: encoding,
            containerBits: info.format.container_bits, validBits: info.format.valid_bits,
            validBitsAlignment: alignment, byteOrder: byteOrder
        )
        try format.validate()
        guard info.track_count == 0 || info.tracks != nil else {
            throw PlaybackSourceContractError.invalidTimeline("The source returned no track entries.")
        }
        let entries = UnsafeBufferPointer(start: info.tracks, count: Int(info.track_count))
        let timeline = try PlaybackTimeline(tracks: entries.map {
            PlaybackTrack(number: $0.track_number, startFrame: $0.start_frame, frameCount: $0.frame_count)
        })
        guard timeline.totalFrames == info.total_frames else {
            throw PlaybackSourceContractError.invalidTimeline("The source's total frames do not match its tracks.")
        }
        return (format, timeline)
    }

    func prepare(at position: PlaybackPosition) throws {
        try call { handle, error in table.prepare!(handle, position.timelineFrame, error) }
    }

    func seek(to position: PlaybackPosition) throws {
        try call { handle, error in table.seek!(handle, position.timelineFrame, error) }
    }

    func stop() throws {
        try call { handle, error in table.stop!(handle, error) }
    }

    func close() throws {
        try lock.withLock {
            guard let handle else { return }
            self.handle = nil
            var error = CDPErrorV1()
            let status = table.close!(handle, &error)
            guard status == 0 else {
                // The provider may still hold the host context, so it must outlive this source.
                _ = Unmanaged.passRetained(bridge)
                throw PlaybackSourceContractError(cStatus: status, error: error)
            }
        }
    }

    func read(maxFrames: UInt32, context: PlaybackReadContext) throws -> PlaybackPCMBlock {
        try lock.withLock {
            guard let handle else { throw Self.closedError }
            let bytesPerFrame = Int(format.bytesPerFrame)
            let capacity = Int(maxFrames) * bytesPerFrame
            if buffer.count < capacity {
                buffer.deallocate()
                buffer = .allocate(byteCount: capacity, alignment: 16)
            }
            var request = CDPReadRequestV1(context)
            var result = CDPReadResultV1()
            result.struct_size = UInt32(MemoryLayout<CDPReadResultV1>.size)
            var error = CDPErrorV1()
            let destination = buffer.baseAddress
            let status = withUnsafePointer(to: &request) { request in
                bridge.beginRead(request, context: context)
                defer { bridge.endRead() }
                return table.read!(handle, request, maxFrames, destination, capacity, &result, &error)
            }
            guard status == 0 else { throw PlaybackSourceContractError(cStatus: status, error: error) }
            guard result.frames_read <= maxFrames else {
                throw PlaybackSourceContractError.invalidRead("The source returned more frames than requested.")
            }
            let disposition = CDPReadDispositionV1(rawValue: result.disposition)
            guard disposition == CDP_READ_PROGRESS || disposition == CDP_READ_END_OF_STREAM else {
                throw PlaybackSourceContractError.invalidRead("The source returned an unknown read disposition.")
            }
            let byteCount = Int(result.frames_read) * bytesPerFrame
            let data = byteCount == 0 ? Data() : Data(bytes: destination!, count: byteCount)
            return PlaybackPCMBlock(
                data: data, frameCount: result.frames_read, isEndOfStream: disposition == CDP_READ_END_OF_STREAM,
                trackNumber: result.track_number, concealedUnits: result.concealed_units,
                isUnverified: result.flags & UInt32(CDP_READ_RESULT_UNVERIFIED) != 0
            )
        }
    }

    private static let closedError = PlaybackSourceContractError.invalidRead("The playback source is closed.")

    private func call(
        _ body: (UnsafeMutableRawPointer, UnsafeMutablePointer<CDPErrorV1>) -> Int32
    ) throws {
        try lock.withLock {
            guard let handle else { throw Self.closedError }
            var error = CDPErrorV1()
            let status = body(handle, &error)
            guard status == 0 else { throw PlaybackSourceContractError(cStatus: status, error: error) }
        }
    }
}

/// The C host services for one open source. It owns the callback table the provider holds, and
/// must outlive the source handle.
final class CHostBridge: @unchecked Sendable {
    let host: any PlaybackHostServices
    let media: PlaybackMediaFacts
    let services: UnsafeMutablePointer<CDPHostServicesV1>
    // The read being served; the lock lets is_cancelled run on another thread during it.
    private let lock = NSLock()
    private var activeRequest: UnsafePointer<CDPReadRequestV1>?
    private var activeContext: PlaybackReadContext?

    init(host: any PlaybackHostServices, media: PlaybackMediaFacts, selectedOutputRateHz: UInt32) {
        self.host = host
        self.media = media
        services = .allocate(capacity: 1)
        services.initialize(to: Self.makeServices())
        services.pointee.context = Unmanaged.passUnretained(self).toOpaque()
        services.pointee.selected_output_rate_hz = selectedOutputRateHz
    }

    deinit {
        services.deinitialize(count: 1)
        services.deallocate()
    }

    func beginRead(_ request: UnsafePointer<CDPReadRequestV1>, context: PlaybackReadContext) {
        lock.withLock {
            activeRequest = request
            activeContext = context
        }
    }

    func endRead() {
        lock.withLock {
            activeRequest = nil
            activeContext = nil
        }
    }

    private static func bridge(_ context: UnsafeMutableRawPointer?) -> CHostBridge {
        guard let context else { preconditionFailure("Host services require their context.") }
        return Unmanaged<CHostBridge>.fromOpaque(context).takeUnretainedValue()
    }

    private static func makeServices() -> CDPHostServicesV1 {
        var services = CDPHostServicesV1()
        services.struct_size = UInt32(MemoryLayout<CDPHostServicesV1>.size)
        services.abi_version = UInt32(CDP_SOURCE_ABI_VERSION_V1)
        services.read_sectors = { context, format, firstSector, sectorCount, destination, capacity, bytesRead, error in
            CHostBridge.bridge(context).readSectors(
                format: format, firstSector: firstSector, sectorCount: sectorCount,
                destination: destination, capacity: capacity, bytesRead: bytesRead, error: error
            )
        }
        services.is_cancelled = { context in CHostBridge.bridge(context).isCancelled }
        services.is_media_current = { context, mediaID, generation in
            CHostBridge.bridge(context).isMediaCurrent(mediaID, generation: generation)
        }
        services.get_cd_table_of_contents = { context, result, error in
            CHostBridge.bridge(context).tableOfContents(result, error: error)
        }
        services.read_cd_audio = { context, request, track, firstSector, sectorCount, destination, samples, result, error in
            CHostBridge.bridge(context).readCompactDiscAudio(
                request: request, trackNumber: track, firstSector: firstSector, sectorCount: sectorCount,
                destination: destination, destinationSamples: samples, result: result, error: error
            )
        }
        return services
    }

    private var isCancelled: Bool {
        host.isCancelled || lock.withLock { activeContext }?.producer.isCancelled() == true
    }

    private func isMediaCurrent(_ mediaID: UnsafePointer<UInt8>?, generation: UInt64) -> Bool {
        guard let mediaID, generation == media.generation else { return false }
        let matches = withUnsafeBytes(of: media.mediaID.uuid) { expected in
            expected.elementsEqual(UnsafeBufferPointer(start: mediaID, count: expected.count))
        }
        guard matches else { return false }
        do {
            try host.validateMedia(media)
            return true
        } catch {
            return false
        }
    }

    private func readSectors(
        format: UInt32, firstSector: UInt64, sectorCount: UInt32, destination: UnsafeMutableRawPointer?,
        capacity: Int, bytesRead: UnsafeMutablePointer<Int>?, error: UnsafeMutablePointer<CDPErrorV1>?
    ) -> Int32 {
        report(error) {
            guard let sectorFormat = PlaybackSectorFormat(rawValue: format) else {
                throw PlaybackSourceContractError.invalidRead("The sector format is not recognised.")
            }
            let data = try host.readSectors(format: sectorFormat, firstSector: firstSector, sectorCount: sectorCount)
            guard let destination, data.count <= capacity else {
                throw PlaybackSourceContractError.invalidRead("The sector destination is too small.")
            }
            data.copyBytes(to: destination.assumingMemoryBound(to: UInt8.self), count: data.count)
            bytesRead?.pointee = data.count
        }
    }

    private func tableOfContents(
        _ result: UnsafeMutablePointer<CDPCDTableOfContentsV1>?, error: UnsafeMutablePointer<CDPErrorV1>?
    ) -> Int32 {
        report(error) {
            guard let result, result.pointee.struct_size >= MemoryLayout<CDPCDTableOfContentsV1>.size else {
                throw PlaybackSourceContractError.invalidRead("The table of contents request is malformed.")
            }
            let table = try host.compactDiscTableOfContents()
            guard table.tracks.count <= PlaybackCDAudio.maximumTracks else {
                throw PlaybackSourceContractError.invalidTimeline("The CD table of contents has too many tracks.")
            }
            result.pointee.track_count = UInt32(table.tracks.count)
            result.pointee.lead_out_sector = table.leadOutSector
            withUnsafeMutableBytes(of: &result.pointee.tracks) { bytes in
                let entries = bytes.bindMemory(to: CDPCDTrackEntryV1.self)
                for (index, track) in table.tracks.enumerated() { entries[index] = CDPCDTrackEntryV1(track) }
            }
        }
    }

    private func readCompactDiscAudio(
        request: UnsafePointer<CDPReadRequestV1>?, trackNumber: UInt32, firstSector: UInt64, sectorCount: UInt32,
        destination: UnsafeMutablePointer<Int16>?, destinationSamples: Int,
        result: UnsafeMutablePointer<CDPCDAudioReadResultV1>?, error: UnsafeMutablePointer<CDPErrorV1>?
    ) -> Int32 {
        report(error) {
            let context = lock.withLock { request != nil && request == activeRequest ? activeContext : nil }
            guard let context else {
                throw PlaybackSourceContractError.invalidRead("The CD audio read does not belong to the current source read.")
            }
            let samplesPerSector = Int(PlaybackCDAudio.samplesPerSector)
            guard let destination, let result,
                  result.pointee.struct_size >= MemoryLayout<CDPCDAudioReadResultV1>.size,
                  destinationSamples >= Int(sectorCount) * samplesPerSector else {
                throw PlaybackSourceContractError.invalidRead("The CD audio destination is too small.")
            }
            let block = try host.readCompactDiscAudio(
                trackNumber: trackNumber, firstSector: firstSector, sectorCount: sectorCount, context: context
            )
            guard block.samples.count == Int(sectorCount) * samplesPerSector else {
                throw PlaybackSourceContractError.invalidRead("The host returned a CD audio block of the wrong size.")
            }
            block.samples.withUnsafeBufferPointer { samples in
                guard let base = samples.baseAddress else { return }
                destination.update(from: base, count: samples.count)
            }
            result.pointee.flags = block.isUnverified ? UInt32(CDP_CD_AUDIO_UNVERIFIED) : 0
            result.pointee.concealed_sectors = block.concealedSectors
        }
    }

    private func report(_ destination: UnsafeMutablePointer<CDPErrorV1>?, _ body: () throws -> Void) -> Int32 {
        do {
            try body()
            return Int32(CDP_ERROR_NONE.rawValue)
        } catch {
            let failure = CDPErrorV1(error)
            destination?.pointee = failure
            return failure.code
        }
    }
}

extension PlaybackCDAudio {
    static let samplesPerSector = 1_176
}

extension CDPMediaFactsV1 {
    init(_ media: PlaybackMediaFacts) {
        self.init()
        struct_size = UInt32(MemoryLayout<CDPMediaFactsV1>.size)
        kind = media.kind.rawValue
        var flags: UInt32 = 0
        if let isMounted = media.isMounted {
            flags |= UInt32(CDP_MEDIA_FLAG_MOUNT_STATE_KNOWN)
            if isMounted { flags |= UInt32(CDP_MEDIA_FLAG_MOUNTED) }
        }
        if media.isEjectable { flags |= UInt32(CDP_MEDIA_FLAG_EJECTABLE) }
        self.flags = flags
        audio_track_count = media.audioTrackCount
        media_id = media.mediaID.uuid
        generation = media.generation
        sector_count = media.sectorCount ?? 0
    }
}

extension CDPReadRequestV1 {
    init(_ context: PlaybackReadContext) {
        self.init()
        struct_size = UInt32(MemoryLayout<CDPReadRequestV1>.size)
        var flags: UInt32 = 0
        if context.isBuffering { flags |= UInt32(CDP_READ_FLAG_BUFFERING) }
        if context.beginsPlayback { flags |= UInt32(CDP_READ_FLAG_BEGINS_PLAYBACK) }
        self.flags = flags
        buffered_frames = context.bufferedFrames
    }
}

extension CDPCDTrackEntryV1 {
    init(_ track: PlaybackCDTrackEntry) {
        self.init()
        track_number = track.number
        session = track.session
        var flags: UInt32 = 0
        if track.isAudio { flags |= UInt32(CDP_CD_TRACK_AUDIO) }
        if track.hasPreEmphasis { flags |= UInt32(CDP_CD_TRACK_PRE_EMPHASIS) }
        if track.isFourChannel { flags |= UInt32(CDP_CD_TRACK_FOUR_CHANNEL) }
        self.flags = flags
        start_sector = track.startSector
        sector_count = track.sectorCount
    }
}

extension CDPErrorV1 {
    /// A Swift failure as it crosses to C, keeping the typed read failures, message and system code.
    init(_ error: any Error) {
        self.init()
        struct_size = UInt32(MemoryLayout<CDPErrorV1>.size)
        let (code, text, systemCode): (CDPErrorCodeV1, String, Int32)
        switch error as? PlaybackSourceContractError {
        case .invalidFormat(let message): (code, text, systemCode) = (CDP_ERROR_INVALID_FORMAT, message, 0)
        case .invalidTimeline(let message), .invalidRead(let message):
            (code, text, systemCode) = (CDP_ERROR_INVALID_ARGUMENT, message, 0)
        case .invalidPosition:
            (code, text, systemCode) = (CDP_ERROR_INVALID_ARGUMENT, "The PCM frame request is outside the disc.", 0)
        case .mediaChanged: (code, text, systemCode) = (CDP_ERROR_MEDIA_CHANGED, "The disc changed during playback.", 0)
        case .cancelled: (code, text, systemCode) = (CDP_ERROR_CANCELLED, "The read was cancelled.", 0)
        case .unsupportedMedia:
            (code, text, systemCode) = (CDP_ERROR_UNSUPPORTED_MEDIA, "The playback source does not support this disc.", 0)
        case .unsupportedHostService:
            (code, text, systemCode) = (CDP_ERROR_UNSUPPORTED_SERVICE, "The host does not provide this service.", 0)
        case .readFailure(let failure):
            switch failure.kind {
            case .accessRefused: code = CDP_ERROR_ACCESS_REFUSED
            case .mediaGone: code = CDP_ERROR_MEDIA_GONE
            case .mediumError: code = CDP_ERROR_MEDIUM_ERROR
            case .failed: code = CDP_ERROR_READ_FAILED
            }
            (text, systemCode) = (failure.message, failure.systemCode)
        case .failed(let failedCode, let message):
            self.code = failedCode
            setMessage(message)
            return
        case nil:
            if error is CancellationError {
                (code, text, systemCode) = (CDP_ERROR_CANCELLED, "The read was cancelled.", 0)
            } else {
                (code, text, systemCode) = (CDP_ERROR_INTERNAL, error.localizedDescription, 0)
            }
        }
        self.code = Int32(code.rawValue)
        system_code = systemCode
        setMessage(text)
    }

    var messageText: String { decodeCString(message) }

    private mutating func setMessage(_ text: String) {
        withUnsafeMutableBytes(of: &message) { bytes in
            bytes.initializeMemory(as: UInt8.self, repeating: 0)
            var length = 0
            // Truncate on a character boundary so the message stays valid UTF-8.
            for character in text {
                let utf8 = Array(String(character).utf8)
                guard length + utf8.count < bytes.count else { break }
                for byte in utf8 {
                    bytes[length] = byte
                    length += 1
                }
            }
        }
    }
}

extension PlaybackSourceContractError {
    /// A C failure as the host sees it; the inverse of `CDPErrorV1.init(_:)`.
    init(cStatus status: Int32, error: CDPErrorV1) {
        let reported = error.messageText
        let message = reported.isEmpty ? "The playback source failed with code \(status)." : reported
        let readFailure = { (kind: PlaybackReadFailure.Kind) in
            PlaybackSourceContractError.readFailure(
                PlaybackReadFailure(kind: kind, message: message, systemCode: error.system_code)
            )
        }
        switch UInt32(bitPattern: status) {
        case CDP_ERROR_INVALID_ARGUMENT.rawValue: self = .invalidRead(message)
        case CDP_ERROR_UNSUPPORTED_MEDIA.rawValue: self = .unsupportedMedia
        case CDP_ERROR_MEDIA_CHANGED.rawValue: self = .mediaChanged
        case CDP_ERROR_READ_FAILED.rawValue: self = readFailure(.failed)
        case CDP_ERROR_CANCELLED.rawValue: self = .cancelled
        case CDP_ERROR_INVALID_FORMAT.rawValue: self = .invalidFormat(message)
        case CDP_ERROR_ACCESS_REFUSED.rawValue: self = readFailure(.accessRefused)
        case CDP_ERROR_MEDIA_GONE.rawValue: self = readFailure(.mediaGone)
        case CDP_ERROR_MEDIUM_ERROR.rawValue: self = readFailure(.mediumError)
        case CDP_ERROR_UNSUPPORTED_SERVICE.rawValue: self = .unsupportedHostService
        default: self = .failed(code: status, message: message)
        }
    }
}
