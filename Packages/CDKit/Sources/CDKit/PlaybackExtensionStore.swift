import Darwin
import Foundation
import OSLog
import PlaybackSourceABI
import Security

public struct PlaybackExtensionManifest: Codable, Equatable, Sendable {
    public static let schemaVersion: UInt32 = 1
    public static let currentPlaybackSourceABIVersion = UInt32(CDP_SOURCE_ABI_VERSION_V1)

    public let schemaVersion: UInt32
    public let identifier: String
    public let displayName: String
    public let version: String
    public let playbackSourceABIVersion: UInt32
    public let executable: String
    public let notices: [String]

    public init(
        identifier: String, displayName: String, version: String,
        playbackSourceABIVersion: UInt32 = currentPlaybackSourceABIVersion,
        executable: String = "Contents/MacOS/SACDPlaybackExtension",
        notices: [String] = ["Contents/Notices/HDCD-AUTHORS", "Contents/Notices/HDCD-LICENSE"]
    ) {
        schemaVersion = Self.schemaVersion
        self.identifier = identifier
        self.displayName = displayName
        self.version = version
        self.playbackSourceABIVersion = playbackSourceABIVersion
        self.executable = executable
        self.notices = notices
    }
}

public struct PlaybackExtensionRecord: Equatable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let version: String?
    public let packageURL: URL
    public let isEnabled: Bool
    public let error: String?

    public init(
        id: String, displayName: String, version: String?, packageURL: URL,
        isEnabled: Bool, error: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.version = version
        self.packageURL = packageURL
        self.isEnabled = isEnabled
        self.error = error
    }
}

/// A verified package awaiting installation. Installing it requires the user's
/// confirmation when it is an ad-hoc development build or replaces an installed
/// package.
public struct PlaybackExtensionInstallReview: Equatable, Identifiable, Sendable {
    public let sourceURL: URL
    public let manifest: PlaybackExtensionManifest
    public let signature: PlaybackExtensionSignature
    /// The installed package this one replaces, which may itself be invalid.
    public let replacing: PlaybackExtensionRecord?

    public var id: String { "\(sourceURL.path)|\(manifest.identifier)|\(manifest.version)" }

    public var requiresDevelopmentApproval: Bool {
        if case .adHoc = signature { return true }
        return false
    }

    public var requiresConfirmation: Bool { requiresDevelopmentApproval || replacing != nil }
}

public enum PlaybackExtensionStoreError: LocalizedError, Equatable, Sendable {
    case invalidPackage(String)
    case incompatible(String)
    case untrusted(String)
    case duplicateIdentifier(String)
    case missing(String)
    case ioFailure(String)
    case developmentApprovalRequired
    case developmentPackageChanged
    case restartRequired

    public var errorDescription: String? {
        switch self {
        case .invalidPackage: "The extension package is invalid."
        case .incompatible: "The extension is not compatible with this version of CD Player."
        case .untrusted: "The extension's signature is not trusted by this build of CD Player."
        case .duplicateIdentifier: "An extension with this identifier is already installed."
        case .missing: "The extension package could not be found."
        case .ioFailure: "The extension could not be installed or removed."
        case .developmentApprovalRequired: "Approve this local development build before installing it."
        case .developmentPackageChanged: "The development extension changed. Remove it and install it again."
        case .restartRequired: "Restart CD Player to apply extension changes."
        }
    }

    var detail: String {
        switch self {
        case .invalidPackage(let detail), .incompatible(let detail), .untrusted(let detail),
             .duplicateIdentifier(let detail), .missing(let detail), .ioFailure(let detail):
            detail
        case .developmentApprovalRequired, .developmentPackageChanged, .restartRequired:
            errorDescription ?? "The extension is not available."
        }
    }
}

public enum PlaybackExtensionSignature: Equatable, Sendable {
    case team(String)
    case adHoc(codeDirectoryHash: String)
}

/// Installs signed first-party extension packages outside the app bundle. A package
/// is either a single archive file or, for development, a bundle directory; both are
/// installed as a bundle directory. Filesystem, signature and dynamic-loader work runs
/// on a private serial queue.
public final class PlaybackExtensionStore: @unchecked Sendable {
    public typealias SignatureCheck = @Sendable (_ package: URL, _ host: URL) throws -> PlaybackExtensionSignature

    public static let packageExtension = "cdplayerext"
    public static let sacdStereoIdentifier = "io.github.ylau674.CDPlayer.sacd-stereo"
    public static let defaultManifestPath = "Contents/Resources/manifest.json"

    private static let enabledIdentifiersKey = "PlaybackExtensions.EnabledIdentifiers"
    private static let restartRequiredKey = "PlaybackExtensions.RestartRequired"
    private static let developmentHashesKey = "PlaybackExtensions.ApprovedDevelopmentHashes"
    private static let logger = Logger(subsystem: "io.github.ylau674.CDPlayer", category: "Extensions")
    private static let manifestLimit = 64 * 1024
    private static let maximumNotices = 32

    private struct VerifiedPackage {
        let manifest: PlaybackExtensionManifest
        let executableURL: URL
        let signature: PlaybackExtensionSignature
    }

    private final class LoadedLibrary {
        let handle: UnsafeMutableRawPointer
        let descriptor: UnsafePointer<CDPSourceProviderV1>
        let manifest: PlaybackExtensionManifest

        init(handle: UnsafeMutableRawPointer, descriptor: UnsafePointer<CDPSourceProviderV1>, manifest: PlaybackExtensionManifest) {
            self.handle = handle
            self.descriptor = descriptor
            self.manifest = manifest
        }
    }

    private let queue = DispatchQueue(label: "io.github.ylau674.CDPlayer.Extensions", qos: .utility)
    private let hostBundleURL: URL
    private let directoryURL: URL
    private let defaults: UserDefaults
    private let archiveLimits: PlaybackExtensionArchive.Limits
    private let signatureCheck: SignatureCheck
    public let allowsAdHocDevelopmentExtensions: Bool
    private var loadedLibraries: [String: LoadedLibrary] = [:]

    public convenience init(
        hostBundleURL: URL = Bundle.main.bundleURL,
        directoryURL: URL? = nil,
        defaults: UserDefaults = .standard,
        allowAdHocDevelopmentExtensions: Bool = false
    ) {
        self.init(
            hostBundleURL: hostBundleURL,
            directoryURL: directoryURL,
            defaults: defaults,
            allowAdHocDevelopmentExtensions: allowAdHocDevelopmentExtensions,
            signatureCheck: { try Self.checkSignature(package: $0, host: $1) }
        )
    }

    public convenience init(
        hostBundleURL: URL,
        directoryURL: URL?,
        defaults: UserDefaults,
        allowAdHocDevelopmentExtensions: Bool = false,
        signatureCheck: @escaping SignatureCheck
    ) {
        self.init(
            hostBundleURL: hostBundleURL,
            directoryURL: directoryURL,
            defaults: defaults,
            allowAdHocDevelopmentExtensions: allowAdHocDevelopmentExtensions,
            archiveLimits: PlaybackExtensionArchive.Limits(),
            signatureCheck: signatureCheck
        )
    }

    init(
        hostBundleURL: URL,
        directoryURL: URL?,
        defaults: UserDefaults,
        allowAdHocDevelopmentExtensions: Bool,
        archiveLimits: PlaybackExtensionArchive.Limits,
        signatureCheck: @escaping SignatureCheck
    ) {
        self.hostBundleURL = hostBundleURL.standardizedFileURL
        self.directoryURL = (directoryURL ?? Self.defaultDirectoryURL()).standardizedFileURL
        self.defaults = defaults
        self.archiveLimits = archiveLimits
        self.signatureCheck = signatureCheck
        #if DEBUG
        allowsAdHocDevelopmentExtensions = allowAdHocDevelopmentExtensions
        #else
        allowsAdHocDevelopmentExtensions = false
        #endif
    }

    public static func defaultDirectoryURL(fileManager: FileManager = .default) -> URL {
        let supportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return supportURL
            .appendingPathComponent("CDPlayer", isDirectory: true)
            .appendingPathComponent("Extensions", isDirectory: true)
    }

    public func installedExtensions() async throws -> [PlaybackExtensionRecord] {
        try await onQueue { try self.installedExtensionsSynchronously() }
    }

    /// Installs a new package; an already installed identifier is refused.
    @discardableResult
    public func install(
        from packageURL: URL, approvingAdHocDevelopment: Bool = false
    ) async throws -> PlaybackExtensionRecord {
        try await onQueue {
            try self.installSynchronously(
                from: packageURL, approvingAdHocDevelopment: approvingAdHocDevelopment, review: nil
            )
        }
    }

    /// Verifies a package without installing it and reports what it would replace.
    public func review(from packageURL: URL) async throws -> PlaybackExtensionInstallReview {
        try await onQueue { try self.reviewSynchronously(from: packageURL) }
    }

    /// Installs a reviewed package, replacing the installed one it named. Call this
    /// only after the user confirms a review that requires confirmation. The package
    /// must still have the reviewed manifest and signature.
    @discardableResult
    public func install(_ review: PlaybackExtensionInstallReview) async throws -> PlaybackExtensionRecord {
        try await onQueue {
            try self.installSynchronously(
                from: review.sourceURL, approvingAdHocDevelopment: false, review: review
            )
        }
    }

    public func setEnabled(_ enabled: Bool, for identifier: String) async throws {
        try await onQueue { try self.setEnabledSynchronously(enabled, for: identifier) }
    }

    public func remove(packageURL: URL) async throws {
        try await onQueue { try self.removeSynchronously(packageURL: packageURL) }
    }

    public func restartIsRequired() async throws -> Bool {
        try await onQueue { self.defaults.bool(forKey: Self.restartRequiredKey) }
    }

    public func markLaunchComplete() async throws {
        try await onQueue { self.defaults.set(false, forKey: Self.restartRequiredKey) }
    }

    public func sacdProvider(outputRateHz: UInt64) async throws -> (any PlaybackSourceProvider)? {
        try await onQueue {
            guard outputRateHz == 44_100 || outputRateHz == 88_200 else {
                throw PlaybackExtensionStoreError.incompatible("Unsupported SACD PCM rate \(outputRateHz).")
            }
            guard !self.defaults.bool(forKey: Self.restartRequiredKey) else {
                throw PlaybackExtensionStoreError.restartRequired
            }
            let library = try self.loadEnabledLibrary(identifier: Self.sacdStereoIdentifier)
            guard let library else { return nil }
            return try CPlaybackSourceProvider(
                descriptor: library.descriptor,
                selectedOutputRateHz: UInt32(outputRateHz)
            )
        }
    }

    private func onQueue<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try operation())
                } catch {
                    let detail = (error as? PlaybackExtensionStoreError)?.detail ?? error.localizedDescription
                    Self.logger.error("Extension operation failed: \(detail, privacy: .public)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func installedExtensionsSynchronously() throws -> [PlaybackExtensionRecord] {
        guard FileManager.default.fileExists(atPath: directoryURL.path) else { return [] }
        try validateExtensionDirectory(createIfMissing: false)
        let enabled = Set(defaults.stringArray(forKey: Self.enabledIdentifiersKey) ?? [])
        let urls = try FileManager.default.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == Self.packageExtension }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var records: [PlaybackExtensionRecord] = []
        var identifiers = Set<String>()
        for url in urls {
            do {
                let package = try verifyPackage(at: url)
                guard identifiers.insert(package.manifest.identifier).inserted else {
                    throw PlaybackExtensionStoreError.duplicateIdentifier(package.manifest.identifier)
                }
                records.append(PlaybackExtensionRecord(
                    id: package.manifest.identifier, displayName: package.manifest.displayName,
                    version: package.manifest.version, packageURL: url,
                    isEnabled: enabled.contains(package.manifest.identifier)
                ))
            } catch {
                records.append(PlaybackExtensionRecord(
                    id: url.lastPathComponent, displayName: url.deletingPathExtension().lastPathComponent,
                    version: nil, packageURL: url, isEnabled: false,
                    error: (error as? PlaybackExtensionStoreError)?.detail ?? error.localizedDescription
                ))
            }
        }
        return records
    }

    private func reviewSynchronously(from sourceURL: URL) throws -> PlaybackExtensionInstallReview {
        try validateExtensionDirectory(createIfMissing: true)
        let source = sourceURL.standardizedFileURL
        let package: VerifiedPackage
        switch try packageSource(at: source) {
        case .directory:
            package = try verifyPackage(at: source, requireDevelopmentApproval: false)
        case .archive:
            let staging = makeStagingURL()
            defer { try? FileManager.default.removeItem(at: staging) }
            package = try stagePackage(from: source, kind: .archive, at: staging)
        }
        return PlaybackExtensionInstallReview(
            sourceURL: source, manifest: package.manifest, signature: package.signature,
            replacing: try installedPackage(replacedBy: package.manifest.identifier)
        )
    }

    private func installSynchronously(
        from sourceURL: URL, approvingAdHocDevelopment: Bool, review: PlaybackExtensionInstallReview?
    ) throws -> PlaybackExtensionRecord {
        try validateExtensionDirectory(createIfMissing: true)
        let source = sourceURL.standardizedFileURL
        let kind = try packageSource(at: source)
        let staging = makeStagingURL()
        defer { try? FileManager.default.removeItem(at: staging) }
        let package = try stagePackage(from: source, kind: kind, at: staging)
        if let review {
            guard package.manifest == review.manifest, package.signature == review.signature else {
                throw PlaybackExtensionStoreError.untrusted("The package changed after it was reviewed.")
            }
        } else if case .adHoc = package.signature, !approvingAdHocDevelopment {
            throw PlaybackExtensionStoreError.developmentApprovalRequired
        }
        let identifier = package.manifest.identifier
        let replacing = try installedPackage(replacedBy: identifier)
        if replacing != nil, review?.replacing == nil {
            throw PlaybackExtensionStoreError.duplicateIdentifier(identifier)
        }
        let destination = packageURL(for: identifier)
        var status = stat()
        let destinationExists = lstat(destination.path, &status) == 0
        // Whatever the volume resolves the destination to must be the package checked
        // above; never swap out something the user was not asked about.
        if destinationExists, replacing == nil {
            throw PlaybackExtensionStoreError.duplicateIdentifier(identifier)
        }
        do {
            if !destinationExists {
                try FileManager.default.moveItem(at: staging, to: destination)
            } else if status.st_mode & S_IFMT == S_IFDIR {
                // Swapping leaves the replaced package at the staging path for removal.
                guard renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw PlaybackExtensionStoreError.ioFailure(String(cString: strerror(errno)))
                }
            } else {
                try FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: staging, to: destination)
            }
        } catch let error as PlaybackExtensionStoreError {
            throw error
        } catch {
            throw PlaybackExtensionStoreError.ioFailure(error.localizedDescription)
        }
        if case .adHoc(let hash) = package.signature {
            setDevelopmentHash(hash, for: identifier)
        } else {
            setDevelopmentHash(nil, for: identifier)
        }
        setEnabledIdentifier(identifier, enabled: true)
        defaults.set(true, forKey: Self.restartRequiredKey)
        Self.logger.info(
            "\(replacing == nil ? "Installed" : "Replaced", privacy: .public) extension \(identifier, privacy: .public)"
        )
        return PlaybackExtensionRecord(
            id: identifier, displayName: package.manifest.displayName,
            version: package.manifest.version, packageURL: destination, isEnabled: true
        )
    }

    private enum PackageSource {
        case directory
        case archive
    }

    private func packageSource(at url: URL) throws -> PackageSource {
        guard url.pathExtension == Self.packageExtension else {
            throw PlaybackExtensionStoreError.invalidPackage("Extension packages must end in .\(Self.packageExtension).")
        }
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            throw PlaybackExtensionStoreError.invalidPackage("The extension package could not be read.")
        }
        switch status.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .archive
        default:
            throw PlaybackExtensionStoreError.invalidPackage(
                "The extension package must be a package file or a regular directory bundle."
            )
        }
    }

    /// Copies or expands the source into `staging` and verifies the result there, so
    /// the installed bytes are the verified bytes.
    private func stagePackage(from source: URL, kind: PackageSource, at staging: URL) throws -> VerifiedPackage {
        switch kind {
        case .directory:
            let original = try verifyPackage(at: source, requireDevelopmentApproval: false)
            do {
                try FileManager.default.copyItem(at: source, to: staging)
            } catch {
                throw PlaybackExtensionStoreError.ioFailure(error.localizedDescription)
            }
            let copied = try verifyPackage(at: staging, requireDevelopmentApproval: false)
            guard copied.manifest == original.manifest, copied.signature == original.signature else {
                throw PlaybackExtensionStoreError.untrusted("The package changed while it was being copied.")
            }
            return copied
        case .archive:
            try PlaybackExtensionArchive.extract(source, into: staging, limits: archiveLimits)
            return try verifyPackage(at: staging, requireDevelopmentApproval: false)
        }
    }

    /// Returns the installed package that installing `identifier` would replace: one
    /// with exactly that identifier and name, or a damaged one with exactly that name.
    /// Anything else that matches ignoring case is refused, because the Extensions
    /// folder is normally on a case-insensitive volume, where such a name is the same
    /// path.
    private func installedPackage(replacedBy identifier: String) throws -> PlaybackExtensionRecord? {
        let name = packageURL(for: identifier).lastPathComponent
        let installed = try installedExtensionsSynchronously()
        let colliding = installed.filter {
            $0.packageURL.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame
                || ($0.error == nil && $0.id.caseInsensitiveCompare(identifier) == .orderedSame)
        }
        guard colliding.allSatisfy({
            $0.packageURL.lastPathComponent == name && ($0.error != nil || $0.id == identifier)
        }) else {
            throw PlaybackExtensionStoreError.duplicateIdentifier(identifier)
        }
        return colliding.first
    }

    private func packageURL(for identifier: String) -> URL {
        directoryURL.appendingPathComponent("\(identifier).\(Self.packageExtension)", isDirectory: true)
    }

    private func makeStagingURL() -> URL {
        directoryURL.appendingPathComponent(".install-\(UUID().uuidString).\(Self.packageExtension)", isDirectory: true)
    }

    private func setEnabledSynchronously(_ enabled: Bool, for identifier: String) throws {
        guard Self.isFirstPartyIdentifier(identifier) else {
            throw PlaybackExtensionStoreError.invalidPackage("The extension identifier is outside the first-party namespace.")
        }
        let packageURL = directoryURL.appendingPathComponent(
            "\(identifier).\(Self.packageExtension)", isDirectory: true
        )
        guard FileManager.default.fileExists(atPath: packageURL.path) else {
            throw PlaybackExtensionStoreError.missing(identifier)
        }
        _ = try verifyPackage(at: packageURL)
        let wasEnabled = Set(defaults.stringArray(forKey: Self.enabledIdentifiersKey) ?? []).contains(identifier)
        guard wasEnabled != enabled else { return }
        setEnabledIdentifier(identifier, enabled: enabled)
        defaults.set(true, forKey: Self.restartRequiredKey)
        Self.logger.info("\(enabled ? "Enabled" : "Disabled") extension \(identifier, privacy: .public)")
    }

    private func removeSynchronously(packageURL: URL) throws {
        try validateExtensionDirectory(createIfMissing: false)
        let candidate = packageURL.standardizedFileURL
        guard candidate.deletingLastPathComponent().path == directoryURL.path,
              candidate.pathExtension == Self.packageExtension else {
            throw PlaybackExtensionStoreError.invalidPackage("The selected package is outside the Extensions folder.")
        }
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw PlaybackExtensionStoreError.missing(candidate.lastPathComponent)
        }
        let candidateValues = try candidate.resourceValues(forKeys: [.isSymbolicLinkKey])
        let identifier = candidate.deletingPathExtension().lastPathComponent
        if candidateValues.isSymbolicLink == true {
            do {
                try FileManager.default.removeItem(at: candidate)
            } catch {
                throw PlaybackExtensionStoreError.ioFailure(error.localizedDescription)
            }
            if Self.isFirstPartyIdentifier(identifier) {
                setEnabledIdentifier(identifier, enabled: false)
                setDevelopmentHash(nil, for: identifier)
            }
            defaults.set(true, forKey: Self.restartRequiredKey)
            Self.logger.info("Removed invalid extension link \(candidate.lastPathComponent, privacy: .public)")
            return
        }
        let resolvedPackage = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedPackage == candidate else {
            throw PlaybackExtensionStoreError.invalidPackage("The selected package is a symbolic link.")
        }
        do {
            try FileManager.default.removeItem(at: candidate)
        } catch {
            throw PlaybackExtensionStoreError.ioFailure(error.localizedDescription)
        }
        if Self.isFirstPartyIdentifier(identifier) {
            setEnabledIdentifier(identifier, enabled: false)
            setDevelopmentHash(nil, for: identifier)
        }
        defaults.set(true, forKey: Self.restartRequiredKey)
        Self.logger.info("Removed extension package \(candidate.lastPathComponent, privacy: .public)")
    }

    private func loadEnabledLibrary(identifier: String) throws -> LoadedLibrary? {
        guard Set(defaults.stringArray(forKey: Self.enabledIdentifiersKey) ?? []).contains(identifier) else {
            return nil
        }
        if let loaded = loadedLibraries[identifier] { return loaded }
        let packageURL = directoryURL.appendingPathComponent(
            "\(identifier).\(Self.packageExtension)", isDirectory: true
        )
        let package = try verifyPackage(at: packageURL)
        guard package.manifest.identifier == identifier else {
            throw PlaybackExtensionStoreError.invalidPackage("The manifest identifier does not match the package.")
        }
        guard package.manifest.playbackSourceABIVersion == PlaybackExtensionManifest.currentPlaybackSourceABIVersion else {
            throw PlaybackExtensionStoreError.incompatible("The playback-source ABI version is not supported.")
        }
        guard let handle = dlopen(package.executableURL.path, RTLD_NOW | RTLD_LOCAL) else {
            throw PlaybackExtensionStoreError.incompatible(
                dlerror().map { String(cString: $0) } ?? "The extension executable could not be loaded."
            )
        }
        guard let symbol = dlsym(handle, CDP_SOURCE_PROVIDER_ENTRY_SYMBOL_V1) else {
            throw PlaybackExtensionStoreError.incompatible("The extension does not export the required provider entry point.")
        }
        let entry = unsafeBitCast(symbol, to: CDPSourceProviderEntryV1.self)
        guard let descriptor = entry() else {
            throw PlaybackExtensionStoreError.incompatible("The extension returned no provider descriptor.")
        }
        do {
            let checked = try CPlaybackSourceProvider(descriptor: descriptor)
            guard checked.identifier == identifier else {
                throw PlaybackExtensionStoreError.invalidPackage("The provider identifier does not match the manifest.")
            }
        } catch {
            dlclose(handle)
            if let error = error as? PlaybackExtensionStoreError { throw error }
            throw PlaybackExtensionStoreError.incompatible(error.localizedDescription)
        }
        let loaded = LoadedLibrary(handle: handle, descriptor: descriptor, manifest: package.manifest)
        loadedLibraries[identifier] = loaded
        Self.logger.info("Loaded extension \(identifier, privacy: .public)")
        return loaded
    }

    private func verifyPackage(
        at url: URL, requireDevelopmentApproval: Bool = true
    ) throws -> VerifiedPackage {
        let packageURL = url.standardizedFileURL
        guard packageURL.pathExtension == Self.packageExtension else {
            throw PlaybackExtensionStoreError.invalidPackage("Extension packages must end in .\(Self.packageExtension).")
        }
        let rootValues = try packageURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
            throw PlaybackExtensionStoreError.invalidPackage("The extension package must be a regular directory bundle.")
        }
        let root = packageURL.resolvingSymlinksInPath().standardizedFileURL
        guard root == packageURL else {
            throw PlaybackExtensionStoreError.invalidPackage("The extension package cannot be a symbolic link.")
        }

        let manifestURL = try safeResource(Self.defaultManifestPath, root: root, expectedPrefix: "Contents/Resources/")
        let manifestData: Data
        do {
            let values = try manifestURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw PlaybackExtensionStoreError.invalidPackage("The manifest is not a regular file.")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: manifestURL.path)
            guard let size = attributes[.size] as? NSNumber, size.intValue <= Self.manifestLimit else {
                throw PlaybackExtensionStoreError.invalidPackage("The manifest exceeds the size limit.")
            }
            manifestData = try Data(contentsOf: manifestURL, options: [.mappedIfSafe])
        } catch let error as PlaybackExtensionStoreError {
            throw error
        } catch {
            throw PlaybackExtensionStoreError.invalidPackage(error.localizedDescription)
        }
        let manifest = try decodeManifest(manifestData)
        try validate(manifest)

        let infoURL = root.appendingPathComponent("Contents/Info.plist")
        let infoData: Data
        do {
            let values = try infoURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw PlaybackExtensionStoreError.invalidPackage("The bundle has no safe Info.plist.")
            }
            infoData = try Data(contentsOf: infoURL)
        } catch let error as PlaybackExtensionStoreError {
            throw error
        } catch {
            throw PlaybackExtensionStoreError.invalidPackage("The bundle Info.plist could not be read.")
        }
        guard let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == manifest.identifier,
              info["CFBundlePackageType"] as? String == "BNDL",
              info["CFBundleExecutable"] as? String == URL(fileURLWithPath: manifest.executable).lastPathComponent else {
            throw PlaybackExtensionStoreError.invalidPackage("The bundle metadata does not match its manifest.")
        }
        let executableURL = try safeResource(
            manifest.executable, root: root, expectedPrefix: "Contents/MacOS/"
        )
        let executableValues = try executableURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard executableValues.isRegularFile == true, executableValues.isSymbolicLink != true,
              FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw PlaybackExtensionStoreError.invalidPackage("The extension executable is missing or not executable.")
        }
        for notice in manifest.notices {
            let noticeURL = try safeResource(notice, root: root, expectedPrefix: "Contents/Notices/")
            let noticeValues = try noticeURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard noticeValues.isRegularFile == true, noticeValues.isSymbolicLink != true else {
                throw PlaybackExtensionStoreError.invalidPackage("An extension notice is missing or unsafe.")
            }
        }
        let signature = try signatureCheck(packageURL, hostBundleURL)
        if case .adHoc(let hash) = signature {
            guard allowsAdHocDevelopmentExtensions else {
                throw PlaybackExtensionStoreError.untrusted("Ad-hoc extensions require an opted-in Debug build.")
            }
            guard !hash.isEmpty else {
                throw PlaybackExtensionStoreError.untrusted("The development extension has no code-directory hash.")
            }
            if requireDevelopmentApproval {
                let approved = defaults.dictionary(forKey: Self.developmentHashesKey) as? [String: String] ?? [:]
                guard approved[manifest.identifier] == hash else {
                    throw PlaybackExtensionStoreError.developmentPackageChanged
                }
            }
        }
        return VerifiedPackage(manifest: manifest, executableURL: executableURL, signature: signature)
    }

    private func decodeManifest(_ data: Data) throws -> PlaybackExtensionManifest {
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw PlaybackExtensionStoreError.invalidPackage("The manifest must be a JSON object.")
            }
            let expectedKeys: Set<String> = [
                "schemaVersion", "identifier", "displayName", "version",
                "playbackSourceABIVersion", "executable", "notices"
            ]
            guard Set(object.keys) == expectedKeys else {
                throw PlaybackExtensionStoreError.invalidPackage("The manifest has missing or unknown fields.")
            }
            return try JSONDecoder().decode(PlaybackExtensionManifest.self, from: data)
        } catch let error as PlaybackExtensionStoreError {
            throw error
        } catch {
            throw PlaybackExtensionStoreError.invalidPackage("The manifest JSON is malformed.")
        }
    }

    private func validate(_ manifest: PlaybackExtensionManifest) throws {
        guard manifest.schemaVersion == PlaybackExtensionManifest.schemaVersion else {
            throw PlaybackExtensionStoreError.incompatible("The extension manifest schema is not supported.")
        }
        guard manifest.playbackSourceABIVersion == PlaybackExtensionManifest.currentPlaybackSourceABIVersion else {
            throw PlaybackExtensionStoreError.incompatible("The extension requires a different playback-source ABI.")
        }
        guard Self.isFirstPartyIdentifier(manifest.identifier) else {
            throw PlaybackExtensionStoreError.untrusted("The extension identifier is outside the first-party namespace.")
        }
        guard !manifest.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              manifest.displayName.count <= 80,
              Self.isSemanticVersion(manifest.version) else {
            throw PlaybackExtensionStoreError.invalidPackage("The extension name or version is invalid.")
        }
        guard manifest.executable.hasPrefix("Contents/MacOS/"),
              manifest.executable.dropFirst("Contents/MacOS/".count).contains("/") == false else {
            throw PlaybackExtensionStoreError.invalidPackage("The executable path must be inside Contents/MacOS.")
        }
        guard !manifest.notices.isEmpty, manifest.notices.count <= Self.maximumNotices,
              Set(manifest.notices).count == manifest.notices.count else {
            throw PlaybackExtensionStoreError.invalidPackage("The package must contain a bounded, unique notices list.")
        }
        for notice in manifest.notices {
            guard notice.hasPrefix("Contents/Notices/"),
                  !notice.dropFirst("Contents/Notices/".count).contains("/") else {
                throw PlaybackExtensionStoreError.invalidPackage("Notice paths must be files inside Contents/Notices.")
            }
        }
    }

    private func safeResource(_ relativePath: String, root: URL, expectedPrefix: String) throws -> URL {
        guard relativePath.hasPrefix(expectedPrefix),
              !relativePath.hasPrefix("/"),
              !relativePath.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw PlaybackExtensionStoreError.invalidPackage("A package resource path escapes its bundle.")
        }
        let url = root.appendingPathComponent(relativePath).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/"),
              url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root.path + "/") else {
            throw PlaybackExtensionStoreError.invalidPackage("A package resource resolves outside its bundle.")
        }
        return url
    }

    private func validateExtensionDirectory(createIfMissing: Bool) throws {
        if createIfMissing {
            do {
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            } catch {
                throw PlaybackExtensionStoreError.ioFailure(error.localizedDescription)
            }
        }
        let values: URLResourceValues
        do {
            values = try directoryURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch {
            throw PlaybackExtensionStoreError.ioFailure(error.localizedDescription)
        }
        guard values.isDirectory == true, values.isSymbolicLink != true,
              directoryURL.resolvingSymlinksInPath().standardizedFileURL == directoryURL else {
            throw PlaybackExtensionStoreError.ioFailure("The extension installation folder is not a safe directory.")
        }
    }

    private func setEnabledIdentifier(_ identifier: String, enabled: Bool) {
        var identifiers = Set(defaults.stringArray(forKey: Self.enabledIdentifiersKey) ?? [])
        if enabled { identifiers.insert(identifier) } else { identifiers.remove(identifier) }
        defaults.set(identifiers.sorted(), forKey: Self.enabledIdentifiersKey)
    }

    private func setDevelopmentHash(_ hash: String?, for identifier: String) {
        var hashes = defaults.dictionary(forKey: Self.developmentHashesKey) as? [String: String] ?? [:]
        hashes[identifier] = hash
        defaults.set(hashes, forKey: Self.developmentHashesKey)
    }

    private static func isFirstPartyIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix("io.github.ylau674.CDPlayer.") &&
            identifier.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil
    }

    private static func isSemanticVersion(_ version: String) -> Bool {
        version.range(of: #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[A-Za-z0-9.-]+)?$"#, options: .regularExpression) != nil
    }

    private struct SigningInformation {
        let teamIdentifier: String?
        let isAdHoc: Bool
        let codeDirectoryHash: String
    }

    private static func checkSignature(package: URL, host: URL) throws -> PlaybackExtensionSignature {
        let extensionSignature = try signingInformation(at: package)
        let hostSignature = try signingInformation(at: host)
        if extensionSignature.isAdHoc && hostSignature.isAdHoc,
           extensionSignature.teamIdentifier == nil, hostSignature.teamIdentifier == nil {
            return .adHoc(codeDirectoryHash: extensionSignature.codeDirectoryHash)
        }
        guard !extensionSignature.isAdHoc, !hostSignature.isAdHoc,
              let extensionTeam = extensionSignature.teamIdentifier, !extensionTeam.isEmpty,
              let hostTeam = hostSignature.teamIdentifier, !hostTeam.isEmpty,
              extensionTeam == hostTeam else {
            throw PlaybackExtensionStoreError.untrusted("The extension and app must have matching nonempty Team IDs.")
        }
        return .team(extensionTeam)
    }

    private static func signingInformation(at url: URL) throws -> SigningInformation {
        var code: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard createStatus == errSecSuccess, let code else {
            throw PlaybackExtensionStoreError.untrusted("\(url.lastPathComponent) has no readable code signature.")
        }
        var validationError: Unmanaged<CFError>?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        let validateStatus = SecStaticCodeCheckValidityWithErrors(code, flags, nil, &validationError)
        guard validateStatus == errSecSuccess else {
            throw PlaybackExtensionStoreError.untrusted(
                validationError?.takeRetainedValue().localizedDescription ?? "The code signature is invalid."
            )
        }
        var information: CFDictionary?
        let informationStatus = SecCodeCopySigningInformation(
            code, SecCSFlags(rawValue: kSecCSSigningInformation), &information
        )
        guard informationStatus == errSecSuccess,
              let values = information as? [String: Any],
              let signatureFlags = values[kSecCodeInfoFlags as String] as? NSNumber,
              let hash = values[kSecCodeInfoUnique as String] as? Data, !hash.isEmpty else {
            throw PlaybackExtensionStoreError.untrusted("The code-signing information is incomplete.")
        }
        return SigningInformation(
            teamIdentifier: values[kSecCodeInfoTeamIdentifier as String] as? String,
            isAdHoc: SecCodeSignatureFlags(rawValue: signatureFlags.uint32Value).contains(.adhoc),
            codeDirectoryHash: hash.map { String(format: "%02x", $0) }.joined()
        )
    }
}
