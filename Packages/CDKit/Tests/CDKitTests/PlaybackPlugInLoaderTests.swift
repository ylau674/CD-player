import Foundation
import CDAudioProvider
import PlaybackSourceABI
import Testing
@testable import CDKit

private func cdDescriptor() throws -> CDPSourceProviderV1 {
    try #require(cdplayer_source_provider_v1()).pointee
}

private func refusal(_ body: () throws -> Void) -> PlaybackPlugInError? {
    do {
        try body()
        return nil
    } catch {
        return error as? PlaybackPlugInError
    }
}

@Test func theProviderDescriptorMustMatchTheABIAndBeComplete() throws {
    var wrongVersion = try cdDescriptor()
    wrongVersion.abi_version = 0x0002_0000
    var shortTable = try cdDescriptor()
    shortTable.struct_size = 8
    var missingRead = try cdDescriptor()
    missingRead.read = nil
    var unnamed = try cdDescriptor()
    unnamed.identifier = nil

    for table in [wrongVersion, shortTable, missingRead, unnamed] {
        let error = refusal { _ = try withUnsafePointer(to: table) { try CPlaybackSourceProvider(descriptor: $0) } }
        #expect(error?.reason == .incompatible)
    }
    let empty = refusal {
        _ = try "".withCString { name in
            var table = try cdDescriptor()
            table.identifier = name
            return try withUnsafePointer(to: table) { try CPlaybackSourceProvider(descriptor: $0) }
        }
    }
    #expect(empty?.reason == .incompatible)
    #expect(refusal { _ = try CPlaybackSourceProvider(descriptor: nil) }?.reason == .incompatible)
    #expect(try CPlaybackSourceProvider(descriptor: cdplayer_source_provider_v1()).identifier
        == "io.github.ylau674.CDPlayer.cd-audio")
}

/// A temporary app layout with a fake provider bundle whose "executable" is not Mach-O.
private struct FakeApp {
    let root: URL
    var app: URL { root.appendingPathComponent("Fake.app") }
    var plugIns: URL { app.appendingPathComponent("Contents/PlugIns") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-loader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: plugIns, withIntermediateDirectories: true)
    }

    func makeBundle(_ name: String, in directory: URL? = nil, executable: String = "Provider") throws -> URL {
        let bundle = (directory ?? plugIns).appendingPathComponent(name)
        let macOS = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleExecutable": executable, "CFBundleIdentifier": "test.\(UUID().uuidString)",
            "CFBundlePackageType": "BNDL",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try Data("not a Mach-O file".utf8).write(to: macOS.appendingPathComponent(executable))
        return bundle
    }

    func loader(checkSignature: @escaping PlaybackPlugInLoader.SignatureCheck) -> PlaybackPlugInLoader {
        PlaybackPlugInLoader(hostBundleURL: app, plugInsURL: plugIns, checkSignature: checkSignature)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test func theLoaderRefusesAMissingOrEscapingPlugInBeforeCheckingIt() throws {
    let fake = try FakeApp()
    defer { fake.remove() }
    var checked = false
    let loader = fake.loader { _, _ in checked = true }

    let noDirectory = PlaybackPlugInLoader(hostBundleURL: fake.app, plugInsURL: nil) { _, _ in checked = true }
    #expect(refusal { _ = try noDirectory.load(PlaybackPlugIns.cdAudioBundleName) }?.reason == .missing)
    #expect(refusal { _ = try loader.load(PlaybackPlugIns.cdAudioBundleName) }?.reason == .missing)

    let outside = try fake.makeBundle("Outside.bundle", in: fake.root)
    try FileManager.default.createSymbolicLink(
        at: fake.plugIns.appendingPathComponent(PlaybackPlugIns.cdAudioBundleName), withDestinationURL: outside
    )
    #expect(refusal { _ = try loader.load(PlaybackPlugIns.cdAudioBundleName) }?.reason == .untrusted)

    let escaping = try fake.makeBundle("Escaping.bundle", executable: "Escape")
    let executable = escaping.appendingPathComponent("Contents/MacOS/Escape")
    try FileManager.default.removeItem(at: executable)
    try FileManager.default.createSymbolicLink(
        at: executable, withDestinationURL: outside.appendingPathComponent("Contents/MacOS/Provider")
    )
    #expect(refusal { _ = try loader.load("Escaping.bundle") }?.reason == .untrusted)
    #expect(!checked)
}

@Test func theSignatureCheckRunsBeforeTheCodeIsLoaded() throws {
    let fake = try FakeApp()
    defer { fake.remove() }
    let bundle = try fake.makeBundle(PlaybackPlugIns.cdAudioBundleName)
    var checkedPaths: [String] = []

    let refused = fake.loader { plugIn, host in
        checkedPaths = [plugIn.lastPathComponent, host.lastPathComponent]
        throw PlaybackPlugInError(.untrusted, "test refusal")
    }
    #expect(refusal { _ = try refused.load(PlaybackPlugIns.cdAudioBundleName) } == PlaybackPlugInError(.untrusted, "test refusal"))
    #expect(checkedPaths == [bundle.lastPathComponent, "Fake.app"])

    // Passing the check reaches dlopen, which refuses the non-Mach-O executable.
    let accepted = fake.loader { _, _ in }
    #expect(refusal { _ = try accepted.load(PlaybackPlugIns.cdAudioBundleName) }?.reason == .unloadable)

    let realCheck = PlaybackPlugInLoader(hostBundleURL: fake.app, plugInsURL: fake.plugIns)
    #expect(refusal { _ = try realCheck.load(PlaybackPlugIns.cdAudioBundleName) }?.reason == .untrusted)
}

@Test func plugInRefusalsShowShortMessages() {
    #expect(PlaybackPlugInError(.missing, "x").localizedDescription == "The CD playback plug-in is missing.")
    #expect(PlaybackPlugInError(.untrusted, "x").localizedDescription
        == "The CD playback plug-in is not signed with this app.")
    #expect(PlaybackPlugInError(.incompatible, "x").localizedDescription == "The CD playback plug-in cannot be loaded.")
}

@Test func sourceErrorsKeepTheirMeaningAcrossTheCBoundary() {
    let cases: [(any Error, PlaybackSourceContractError)] = [
        (PlaybackSourceContractError.invalidRead("bad read"), .invalidRead("bad read")),
        (PlaybackSourceContractError.invalidTimeline("bad timeline"), .invalidRead("bad timeline")),
        (PlaybackSourceContractError.invalidPosition, .invalidRead("The PCM frame request is outside the disc.")),
        (PlaybackSourceContractError.invalidFormat("bad format"), .invalidFormat("bad format")),
        (PlaybackSourceContractError.mediaChanged, .mediaChanged),
        (PlaybackSourceContractError.cancelled, .cancelled),
        (CancellationError(), .cancelled),
        (PlaybackSourceContractError.unsupportedMedia, .unsupportedMedia),
        (PlaybackSourceContractError.unsupportedHostService, .unsupportedHostService),
        (PlaybackSourceContractError.failed(code: 900, message: "custom"), .failed(code: 900, message: "custom")),
    ] + [PlaybackReadFailure.Kind.accessRefused, .mediaGone, .mediumError, .failed].map { kind in
        let failure = PlaybackReadFailure(kind: kind, message: "read \(kind)", systemCode: 5)
        return (PlaybackSourceContractError.readFailure(failure), .readFailure(failure))
    }
    for (error, expected) in cases {
        let cError = CDPErrorV1(error)
        #expect(PlaybackSourceContractError(cStatus: cError.code, error: cError) == expected)
    }
}

@Test func aLongErrorMessageIsTruncatedOnACharacterBoundary() {
    let message = String(repeating: "é", count: 400)
    let cError = CDPErrorV1(PlaybackSourceContractError.invalidRead(message))
    let text = cError.messageText
    #expect(!text.isEmpty && message.hasPrefix(text))
    #expect(text.utf8.count < MemoryLayout.size(ofValue: cError.message))
}
