import AppleArchive
import Foundation
import PlaybackSourceABI
import System
import Testing

@testable import CDKit

private struct ExtensionFixture {
    let root: URL
    let host: URL
    let package: URL
    let defaults: UserDefaults
    let defaultsSuiteName: String

    init(manifest: PlaybackExtensionManifest? = nil) throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("extension-store-\(UUID().uuidString)", isDirectory: true)
        root = temporaryRoot.appendingPathComponent("Extensions", isDirectory: true)
        host = temporaryRoot.appendingPathComponent("CDPlayer.app", isDirectory: true)
        package = temporaryRoot.appendingPathComponent(
            "SACD.cdplayerext", isDirectory: true
        )
        defaultsSuiteName = "PlaybackExtensionStoreTests.\(UUID().uuidString)"
        guard let suiteDefaults = UserDefaults(suiteName: defaultsSuiteName) else {
            throw PlaybackExtensionStoreError.ioFailure("Could not create test preferences.")
        }
        defaults = suiteDefaults

        try Self.writeBundle(
            at: package,
            manifest: manifest
                ?? PlaybackExtensionManifest(
                    identifier: PlaybackExtensionStore.sacdStereoIdentifier,
                    displayName: "SACD Stereo",
                    version: "1.0.0"
                )
        )
    }

    static func writeBundle(at package: URL, manifest value: PlaybackExtensionManifest) throws {
        let resources = package.appendingPathComponent("Contents/Resources", isDirectory: true)
        let executableDirectory = package.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let notices = package.appendingPathComponent("Contents/Notices", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: executableDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: notices, withIntermediateDirectories: true)

        let manifestData = try JSONEncoder().encode(value)
        try manifestData.write(to: resources.appendingPathComponent("manifest.json"))
        try Data("test executable".utf8).write(
            to: executableDirectory.appendingPathComponent("SACDPlaybackExtension")
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executableDirectory.appendingPathComponent("SACDPlaybackExtension").path
        )
        try Data("authors".utf8).write(to: notices.appendingPathComponent("HDCD-AUTHORS"))
        try Data("license".utf8).write(to: notices.appendingPathComponent("HDCD-LICENSE"))
        let info: [String: Any] = [
            "CFBundleIdentifier": value.identifier,
            "CFBundlePackageType": "BNDL",
            "CFBundleExecutable": URL(fileURLWithPath: value.executable).lastPathComponent,
        ]
        let infoData = try PropertyListSerialization.data(
            fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: package.appendingPathComponent("Contents/Info.plist"))
    }

    func store(
        allowAdHocDevelopmentExtensions: Bool = false,
        signatureCheck: @escaping PlaybackExtensionStore.SignatureCheck = { _, _ in .team("TEAMID1234")
        }
    ) -> PlaybackExtensionStore {
        PlaybackExtensionStore(
            hostBundleURL: host,
            directoryURL: root,
            defaults: defaults,
            allowAdHocDevelopmentExtensions: allowAdHocDevelopmentExtensions,
            signatureCheck: signatureCheck
        )
    }

    func store(archiveLimits: PlaybackExtensionArchive.Limits) -> PlaybackExtensionStore {
        PlaybackExtensionStore(
            hostBundleURL: host, directoryURL: root, defaults: defaults,
            allowAdHocDevelopmentExtensions: false, archiveLimits: archiveLimits,
            signatureCheck: { _, _ in .team("TEAMID1234") }
        )
    }

    /// Archives a bundle of `version` into a single package file the way the
    /// extension packaging script does.
    func archivedPackage(version: String) throws -> URL {
        let temporaryRoot = root.deletingLastPathComponent()
        let bundle = temporaryRoot.appendingPathComponent("build-\(version).cdplayerext", isDirectory: true)
        try Self.writeBundle(
            at: bundle,
            manifest: PlaybackExtensionManifest(
                identifier: PlaybackExtensionStore.sacdStereoIdentifier,
                displayName: "SACD Stereo",
                version: version
            )
        )
        let archive = temporaryRoot.appendingPathComponent("SACD-\(version).cdplayerext")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/aa")
        process.arguments = ["archive", "-d", bundle.path, "-o", archive.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw PlaybackExtensionStoreError.ioFailure("aa archive failed.")
        }
        return archive
    }

    func remove() {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }
}

@Test func defaultExtensionPolicyRejectsAdHocEvenWithApproval() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store { _, _ in .adHoc(codeDirectoryHash: "approved-build") }
    await #expect(
        throws: PlaybackExtensionStoreError.untrusted(
            "This host has not enabled locally signed extensions."
        )
    ) {
        try await store.install(from: fixture.package, approvingAdHocDevelopment: true)
    }
}

@Test func developmentModeStillRefusesAnUnsignedExecutable() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = PlaybackExtensionStore(
        hostBundleURL: fixture.host, directoryURL: fixture.root, defaults: fixture.defaults,
        allowAdHocDevelopmentExtensions: true
    )
    do {
        _ = try await store.install(from: fixture.package, approvingAdHocDevelopment: true)
        Issue.record("An unsigned executable was accepted.")
    } catch let error as PlaybackExtensionStoreError {
        guard case .untrusted = error else {
            Issue.record("Expected a signature refusal, got \(error)")
            return
        }
    }
}

@Test func developmentInstallNeedsApprovalAndRemembersTheExactBuild() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store(allowAdHocDevelopmentExtensions: true) { _, _ in
        .adHoc(codeDirectoryHash: "approved-build")
    }
    await #expect(throws: PlaybackExtensionStoreError.developmentApprovalRequired) {
        try await store.install(from: fixture.package)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
    let installed = try await store.install(from: fixture.package, approvingAdHocDevelopment: true)
    let relaunched = fixture.store(allowAdHocDevelopmentExtensions: true) { _, _ in
        .adHoc(codeDirectoryHash: "approved-build")
    }
    try await relaunched.markLaunchComplete()
    let records = try await relaunched.installedExtensions()
    #expect(records.first?.id == installed.id)
    #expect(records.first?.error == nil)
    #expect(records.first?.isEnabled == true)
}

@Test func aResignedDevelopmentBuildIsRefusedAndRemovalRevokesApproval() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let original = fixture.store(allowAdHocDevelopmentExtensions: true) { _, _ in
        .adHoc(codeDirectoryHash: "approved-build")
    }
    let installed = try await original.install(
        from: fixture.package, approvingAdHocDevelopment: true)
    let replaced = fixture.store(allowAdHocDevelopmentExtensions: true) { _, _ in
        .adHoc(codeDirectoryHash: "different-build")
    }
    try await replaced.markLaunchComplete()
    await #expect(throws: PlaybackExtensionStoreError.developmentPackageChanged) {
        try await replaced.sacdProvider(outputRateHz: 44_100)
    }
    await #expect(throws: PlaybackExtensionStoreError.developmentPackageChanged) {
        try await replaced.setEnabled(true, for: installed.id)
    }
    #expect(try await replaced.installedExtensions().first?.error != nil)
    try await replaced.remove(packageURL: installed.packageURL)
    try FileManager.default.copyItem(at: fixture.package, to: installed.packageURL)
    #expect(try await original.installedExtensions().first?.error != nil)
}

@Test func developmentInstallRejectsASignatureChangeDuringCopy() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store(allowAdHocDevelopmentExtensions: true) { package, _ in
        .adHoc(
            codeDirectoryHash: package.lastPathComponent.hasPrefix(".install-") ? "changed" : "original"
        )
    }
    await #expect(
        throws: PlaybackExtensionStoreError.untrusted(
            "The package changed while it was being copied.")
    ) {
        try await store.install(from: fixture.package, approvingAdHocDevelopment: true)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
    #expect(!(try await store.restartIsRequired()))
}

@Test func aReviewedDevelopmentArchiveIsApprovedForThatBuildOnly() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store(allowAdHocDevelopmentExtensions: true) { _, _ in
        .adHoc(codeDirectoryHash: "archive-build")
    }
    let archive = try fixture.archivedPackage(version: "1.0.1")
    await #expect(throws: PlaybackExtensionStoreError.developmentApprovalRequired) {
        try await store.install(from: archive)
    }
    let review = try await store.review(from: archive)
    #expect(review.requiresDevelopmentApproval)
    #expect(review.requiresConfirmation)
    _ = try await store.install(review)
    let relaunched = fixture.store(allowAdHocDevelopmentExtensions: true) { _, _ in
        .adHoc(codeDirectoryHash: "archive-build")
    }
    try await relaunched.markLaunchComplete()
    #expect(try await relaunched.installedExtensions().first?.error == nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["CDPLAYER_TEST_LOCAL_EXTENSION_PACKAGE"] != nil))
func approvedLocalPackageInstallsAndLoadsWithoutHardware() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let environment = ProcessInfo.processInfo.environment
    let package = URL(fileURLWithPath: try #require(environment["CDPLAYER_TEST_LOCAL_EXTENSION_PACKAGE"]))
    let host = URL(fileURLWithPath: try #require(environment["CDPLAYER_TEST_LOCAL_EXTENSION_HOST"]))
    func store() -> PlaybackExtensionStore {
        PlaybackExtensionStore(
            hostBundleURL: host, directoryURL: fixture.root, defaults: fixture.defaults,
            allowAdHocDevelopmentExtensions: true
        )
    }
    let installer = store()
    #expect(!(try await installer.restartIsRequired()))
    await #expect(throws: PlaybackExtensionStoreError.developmentApprovalRequired) {
        try await installer.install(from: package)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
    let review = try await installer.review(from: package)
    #expect(review.requiresDevelopmentApproval)
    #expect(review.requiresConfirmation)
    let installed = try await installer.install(review)
    #expect(installed.isEnabled)
    #expect(try await installer.restartIsRequired())
    await #expect(throws: PlaybackExtensionStoreError.restartRequired) {
        try await installer.sacdProvider(outputRateHz: 88_200)
    }

    let relaunched = store()
    try await relaunched.markLaunchComplete()
    #expect(try await relaunched.installedExtensions().first?.error == nil)
    for rate: UInt64 in [44_100, 88_200] {
        let provider = try #require(try await relaunched.sacdProvider(outputRateHz: rate))
        #expect(provider.identifier == installed.id)
        let match = provider.match(
            PlaybackMediaFacts(mediaID: UUID(), generation: 1, kind: .confirmedSACD, sectorCount: 123_456)
        )
        #expect(match.disposition == .supported)
    }

    let notice = try #require(review.manifest.notices.first)
    try Data("tampered notice".utf8).write(to: installed.packageURL.appendingPathComponent(notice))
    let rechecked = store()
    #expect(try await rechecked.installedExtensions().first?.error != nil)
    await #expect(throws: PlaybackExtensionStoreError.self) {
        try await rechecked.setEnabled(true, for: installed.id)
    }
    await #expect(throws: PlaybackExtensionStoreError.self) {
        try await rechecked.sacdProvider(outputRateHz: 88_200)
    }
}

@Test func installsSignedPackageOutsideTheAppAndRequiresRestart() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store()

    let installed = try await store.install(from: fixture.package)
    #expect(installed.isEnabled)
    #expect(installed.id == PlaybackExtensionStore.sacdStereoIdentifier)
    #expect(installed.packageURL.deletingLastPathComponent() == fixture.root)
    let listed = try await store.installedExtensions()
    #expect(listed.count == 1)
    #expect(listed.first?.id == installed.id)
    #expect(listed.first?.displayName == installed.displayName)
    #expect(listed.first?.version == installed.version)
    #expect(
        listed.first?.packageURL.resolvingSymlinksInPath()
            == installed.packageURL.resolvingSymlinksInPath())
    #expect(listed.first?.isEnabled == installed.isEnabled)
    #expect(try await store.restartIsRequired())

    try await store.markLaunchComplete()
    #expect(!(try await store.restartIsRequired()))
}

@Test func rejectsDuplicateIDsAndIncompatibleOrUnsafeManifests() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    _ = try await store.install(from: fixture.package)
    await #expect(
        throws: PlaybackExtensionStoreError.duplicateIdentifier(
            PlaybackExtensionStore.sacdStereoIdentifier
        )
    ) {
        try await store.install(from: fixture.package)
    }

    let incompatible = try ExtensionFixture(
        manifest: PlaybackExtensionManifest(
            identifier: PlaybackExtensionStore.sacdStereoIdentifier,
            displayName: "SACD Stereo",
            version: "1.0.0",
            playbackSourceABIVersion: PlaybackExtensionManifest.currentPlaybackSourceABIVersion + 1
        ))
    defer { incompatible.remove() }
    await #expect(
        throws: PlaybackExtensionStoreError.incompatible(
            "The extension requires a different playback-source ABI."
        )
    ) {
        try await incompatible.store().install(from: incompatible.package)
    }

    let escaping = try ExtensionFixture(
        manifest: PlaybackExtensionManifest(
            identifier: PlaybackExtensionStore.sacdStereoIdentifier,
            displayName: "SACD Stereo",
            version: "1.0.0",
            executable: "Contents/MacOS/../outside"
        ))
    defer { escaping.remove() }
    await #expect(
        throws: PlaybackExtensionStoreError.invalidPackage(
            "The executable path must be inside Contents/MacOS."
        )
    ) {
        try await escaping.store().install(from: escaping.package)
    }
}

@Test func rejectsDifferentSigningTeamsBeforeCopying() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store { _, _ in
        throw PlaybackExtensionStoreError.untrusted("Team ID mismatch.")
    }
    await #expect(throws: PlaybackExtensionStoreError.untrusted("Team ID mismatch.")) {
        try await store.install(from: fixture.package)
    }
    #expect(
        try FileManager.default.contentsOfDirectory(at: fixture.root, includingPropertiesForKeys: nil)
            .isEmpty)
}

@Test func disablingAndRemovingAnExtensionRequireRestart() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let installed = try await store.install(from: fixture.package)

    try await store.setEnabled(false, for: installed.id)
    #expect(try await store.installedExtensions().first?.isEnabled == false)
    #expect(try await store.restartIsRequired())
    try await store.remove(packageURL: installed.packageURL)
    #expect(try await store.installedExtensions().isEmpty)
    #expect(try await store.restartIsRequired())
}

@Test func removingASymlinkedPackageDoesNotRemoveItsTarget() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let installed = try await store.install(from: fixture.package)
    let link = fixture.root.appendingPathComponent("shadow.cdplayerext", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: installed.packageURL)

    try await store.remove(packageURL: link)

    #expect(!FileManager.default.fileExists(atPath: link.path))
    #expect(try await store.installedExtensions().map(\.id) == [installed.id])
}

@Test func doesNotLoadAnAbsentOrDisabledExtension() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    #expect(try await store.sacdProvider(outputRateHz: 44_100) == nil)
    let installed = try await store.install(from: fixture.package)
    let restartError = await #expect(throws: PlaybackExtensionStoreError.restartRequired) {
        try await store.sacdProvider(outputRateHz: 44_100)
    }
    #expect(restartError?.localizedDescription == "Restart CD Player to apply extension changes.")
    try await store.markLaunchComplete()
    try await store.setEnabled(false, for: installed.id)
    await #expect(throws: PlaybackExtensionStoreError.restartRequired) {
        try await store.sacdProvider(outputRateHz: 88_200)
    }
    try await store.markLaunchComplete()
    #expect(try await store.sacdProvider(outputRateHz: 88_200) == nil)
}

private enum TestArchiveEntry {
    case directory(String)
    case file(String, String, mode: UInt64 = 0o644)
    case symbolicLink(String, target: String)
}

private func writeArchive(_ entries: [TestArchiveEntry], to url: URL) throws {
    guard let file = ArchiveByteStream.fileStream(
        path: FilePath(url.path), mode: .writeOnly, options: [.create, .truncate],
        permissions: FilePermissions(rawValue: 0o644)
    ),
        let compressed = ArchiveByteStream.compressionStream(using: .lzfse, writingTo: file),
        let encoder = ArchiveStream.encodeStream(writingTo: compressed)
    else {
        throw PlaybackExtensionStoreError.ioFailure("Could not create the test archive.")
    }
    func header(_ type: ArchiveHeader.EntryType, _ path: String, mode: UInt64) -> ArchiveHeader {
        let header = ArchiveHeader()
        header.append(.uint(key: ArchiveHeader.FieldKey("TYP"), value: UInt64(type.rawValue)))
        header.append(.string(key: ArchiveHeader.FieldKey("PAT"), value: path))
        header.append(.uint(key: ArchiveHeader.FieldKey("MOD"), value: mode))
        return header
    }
    for entry in entries {
        switch entry {
        case .directory(let path):
            try encoder.writeHeader(header(.directory, path, mode: 0o755))
        case .file(let path, let contents, let mode):
            let bytes = Array(contents.utf8)
            let fileHeader = header(.regularFile, path, mode: mode)
            fileHeader.append(.blob(key: ArchiveHeader.FieldKey("DAT"), size: UInt64(bytes.count)))
            try encoder.writeHeader(fileHeader)
            try bytes.withUnsafeBytes { try encoder.writeBlob(key: ArchiveHeader.FieldKey("DAT"), from: $0) }
        case .symbolicLink(let path, let target):
            let linkHeader = header(.link, path, mode: 0o755)
            linkHeader.append(.string(key: ArchiveHeader.FieldKey("LNK"), value: target))
            try encoder.writeHeader(linkHeader)
        }
    }
    try encoder.close()
    try compressed.close()
    try file.close()
}

@Test func installsASingleFilePackageAsAVerifiedBundle() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let archive = try fixture.archivedPackage(version: "1.0.0")
    let store = fixture.store()
    let review = try await store.review(from: archive)
    #expect(review.manifest.version == "1.0.0")
    #expect(review.replacing == nil)
    #expect(!review.requiresConfirmation)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)

    let installed = try await store.install(review)
    let name = "\(PlaybackExtensionStore.sacdStereoIdentifier).cdplayerext"
    #expect(installed.packageURL.lastPathComponent == name)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path) == [name])
    let executable = installed.packageURL.appendingPathComponent("Contents/MacOS/SACDPlaybackExtension")
    let manifest = installed.packageURL.appendingPathComponent(PlaybackExtensionStore.defaultManifestPath)
    #expect(try FileManager.default.attributesOfItem(atPath: executable.path)[.posixPermissions] as? Int == 0o755)
    #expect(try FileManager.default.attributesOfItem(atPath: manifest.path)[.posixPermissions] as? Int == 0o644)
    let records = try await store.installedExtensions()
    #expect(records.map(\.version) == ["1.0.0"])
    #expect(records.first?.error == nil)
    #expect(try await store.restartIsRequired())
}

@Test func aReviewedPackageReplacesTheInstalledVersionInPlace() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let original = try await store.install(from: fixture.package)
    try await store.setEnabled(false, for: original.id)
    try await store.markLaunchComplete()
    let update = try fixture.archivedPackage(version: "1.1.0")
    await #expect(throws: PlaybackExtensionStoreError.duplicateIdentifier(original.id)) {
        try await store.install(from: update)
    }

    let review = try await store.review(from: update)
    #expect(review.replacing?.version == "1.0.0")
    #expect(review.requiresConfirmation)
    #expect(!review.requiresDevelopmentApproval)
    let replaced = try await store.install(review)
    #expect(replaced.packageURL == original.packageURL)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        == [original.packageURL.lastPathComponent])
    let records = try await store.installedExtensions()
    #expect(records.map(\.version) == ["1.1.0"])
    #expect(records.first?.isEnabled == true)
    #expect(try await store.restartIsRequired())
}

@Test func installRefusesAPackageThatChangedSinceItsReview() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let package = try fixture.archivedPackage(version: "1.1.0")
    let review = try await store.review(from: package)
    try FileManager.default.removeItem(at: package)
    try FileManager.default.moveItem(at: try fixture.archivedPackage(version: "1.2.0"), to: package)
    await #expect(throws: PlaybackExtensionStoreError.untrusted("The package changed after it was reviewed.")) {
        try await store.install(review)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)

    let current = try await store.review(from: package)
    _ = try await store.install(from: fixture.package)
    await #expect(throws: PlaybackExtensionStoreError.duplicateIdentifier(PlaybackExtensionStore.sacdStereoIdentifier)) {
        try await store.install(current)
    }
    #expect(try await store.installedExtensions().map(\.version) == ["1.0.0"])
}

@Test func anIdentifierDifferingOnlyInCaseNeverReplacesTheInstalledPackage() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let original = try await store.install(from: fixture.package)
    let mixedCase = "io.github.ylau674.CDPlayer.SACD-Stereo"
    let impostor = fixture.root.deletingLastPathComponent().appendingPathComponent("Other.cdplayerext")
    try ExtensionFixture.writeBundle(
        at: impostor,
        manifest: PlaybackExtensionManifest(identifier: mixedCase, displayName: "Other", version: "9.0.0")
    )

    await #expect(throws: PlaybackExtensionStoreError.duplicateIdentifier(mixedCase)) {
        try await store.review(from: impostor)
    }
    await #expect(throws: PlaybackExtensionStoreError.duplicateIdentifier(mixedCase)) {
        try await store.install(from: impostor)
    }
    let records = try await store.installedExtensions()
    #expect(records.map(\.id) == [original.id])
    #expect(records.map(\.version) == ["1.0.0"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        == [original.packageURL.lastPathComponent])
}

@Test(arguments: [
    ([.symbolicLink("Contents/MacOS/SACDPlaybackExtension", target: "/bin/sh")],
     "The extension archive may contain only files and directories."),
    // Apple Archive's decoder itself rejects these headers before the path check.
    ([.file("Contents/../../escaped", "x")], nil),
    ([.file("/Contents/absolute", "x")], nil),
    ([.file("Other/file", "x")], "The extension archive contains a path outside its bundle."),
    ([.file("Contents/Info.plist", "x"), .file("Contents/Info.plist", "y")],
     "The extension archive contains a duplicate or conflicting path."),
    ([.file("Contents/Resources", "x"), .file("Contents/Resources/manifest.json", "y")],
     "The extension archive contains a conflicting path."),
] as [([TestArchiveEntry], String?)])
private func refusesUnsafeArchiveEntries(entries: [TestArchiveEntry], detail: String?) async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let archive = fixture.root.deletingLastPathComponent().appendingPathComponent("Unsafe.cdplayerext")
    try writeArchive([.directory(""), .directory("Contents")] + entries, to: archive)
    let store = fixture.store()
    for attempt in [{ _ = try await store.review(from: archive) }, { _ = try await store.install(from: archive) }]
        as [@Sendable () async throws -> Void]
    {
        do {
            try await attempt()
            Issue.record("An unsafe archive was accepted.")
        } catch PlaybackExtensionStoreError.invalidPackage(let message) {
            if let detail { #expect(message == detail) }
        }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
    #expect(!FileManager.default.fileExists(
        atPath: fixture.root.deletingLastPathComponent().appendingPathComponent("escaped").path))
}

@Test func refusesDamagedOversizedAndLinkedPackageFiles() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let temporaryRoot = fixture.root.deletingLastPathComponent()
    let garbage = temporaryRoot.appendingPathComponent("Garbage.cdplayerext")
    try Data("not an archive".utf8).write(to: garbage)
    await #expect(
        throws: PlaybackExtensionStoreError.invalidPackage("The extension archive is damaged or not an Apple Archive.")
    ) {
        try await fixture.store().install(from: garbage)
    }

    let link = temporaryRoot.appendingPathComponent("Link.cdplayerext")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.package)
    await #expect(
        throws: PlaybackExtensionStoreError.invalidPackage(
            "The extension package must be a package file or a regular directory bundle.")
    ) {
        try await fixture.store().install(from: link)
    }

    let archive = temporaryRoot.appendingPathComponent("Small.cdplayerext")
    try writeArchive([.directory(""), .directory("Contents"), .file("Contents/Info.plist", "12345")], to: archive)
    let archiveBytes = try #require(
        try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int64)
    let cases: [(PlaybackExtensionArchive.Limits, String)] = [
        (.init(archiveBytes: archiveBytes - 1), "The extension archive exceeds the size limit."),
        (.init(entries: 2), "The extension archive has too many entries."),
        (.init(expandedBytes: 4), "The extension archive expands beyond the size limit."),
    ]
    for (limits, detail) in cases {
        await #expect(throws: PlaybackExtensionStoreError.invalidPackage(detail)) {
            try await fixture.store(archiveLimits: limits).install(from: archive)
        }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
}
