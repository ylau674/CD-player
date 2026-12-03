import Foundation
import PlaybackSourceABI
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

        let resources = package.appendingPathComponent("Contents/Resources", isDirectory: true)
        let executableDirectory = package.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let notices = package.appendingPathComponent("Contents/Notices", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: executableDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: notices, withIntermediateDirectories: true)

        let value =
            manifest
            ?? PlaybackExtensionManifest(
                identifier: PlaybackExtensionStore.sacdStereoIdentifier,
                displayName: "SACD Stereo",
                version: "1.0.0"
            )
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
            "Ad-hoc extensions require an opted-in Debug build."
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

#if DEBUG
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
#else
@Test func releaseBuildCannotEnableAdHocExtensions() async throws {
    let fixture = try ExtensionFixture()
    defer { fixture.remove() }
    let store = fixture.store(allowAdHocDevelopmentExtensions: true) { _, _ in
        .adHoc(codeDirectoryHash: "approved-build")
    }
    #expect(!store.allowsAdHocDevelopmentExtensions)
    await #expect(
        throws: PlaybackExtensionStoreError.untrusted(
            "Ad-hoc extensions require an opted-in Debug build."
        )
    ) {
        try await store.install(from: fixture.package, approvingAdHocDevelopment: true)
    }
}
#endif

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
