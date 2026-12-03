import Foundation

public enum OpticalContents: Equatable, Sendable {
    case reading
    case audioCD(CDTableOfContents)
    case dataCD
    case possibleSACD(OpticalDiscKind)
    case dvdOrBluRay(String)
    case other(String)
    case unreadable(String)

    public var tableOfContents: CDTableOfContents? {
        if case .audioCD(let table) = self { return table }
        return nil
    }
}

public enum OpticalDiscKind: Equatable, Sendable {
    case dvd
    case bluRay

    public var displayName: String {
        switch self {
        case .dvd: "DVD"
        case .bluRay: "Blu-ray"
        }
    }
}

enum OpticalContentsClassifier {
    static func nonCDMedia(type: String?, size: UInt64?) -> OpticalContents {
        let label = type?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalized = label.uppercased()
        let kind: OpticalDiscKind?
        if normalized.contains("DVD") {
            kind = .dvd
        } else if normalized.hasPrefix("BD") || normalized.contains("BLU-RAY") {
            kind = .bluRay
        } else {
            kind = nil
        }

        guard let size else {
            return .other(label.isEmpty ? "DVD / Blu-ray / non-CD media" : label)
        }
        if size == 0 {
            if let kind { return .other("Blank \(kind.displayName)") }
            return .other(label.isEmpty ? "DVD / Blu-ray / non-CD media" : label)
        }
        guard let kind else {
            return .other(label.isEmpty ? "DVD / Blu-ray / non-CD media" : label)
        }
        return .possibleSACD(kind)
    }
}

public struct OpticalMedia: Equatable, Identifiable, Sendable {
    public let id: UInt64
    public let bsdName: String?
    public let contents: OpticalContents
    public let isMounted: Bool?
    public let isEjectable: Bool
    public let sizeBytes: UInt64?
    public let playbackFacts: PlaybackMediaFacts?

    public init(
        id: UInt64,
        bsdName: String?,
        contents: OpticalContents,
        isMounted: Bool?,
        isEjectable: Bool,
        sizeBytes: UInt64? = nil,
        playbackFacts: PlaybackMediaFacts? = nil
    ) {
        self.id = id
        self.bsdName = bsdName
        self.contents = contents
        self.isMounted = isMounted
        self.isEjectable = isEjectable
        self.sizeBytes = sizeBytes
        self.playbackFacts = playbackFacts
    }
}

public struct OpticalDrive: Equatable, Identifiable, Sendable {
    public let id: UInt64
    public let name: String
    public let media: OpticalMedia?
    /// Why macOS could not report this drive's media; other drives are unaffected.
    public let issue: String?

    init(id: UInt64, name: String, media: OpticalMedia?, issue: String? = nil) {
        self.id = id
        self.name = name
        self.media = media
        self.issue = issue
    }

    /// Lists one drive. A failure while inspecting its media is kept on this drive so it cannot hide the others.
    static func inspecting(id: UInt64, name: String?, media: () throws -> OpticalMedia?) -> OpticalDrive {
        let name = name ?? "Optical drive \(id)"
        do {
            return OpticalDrive(id: id, name: name, media: try media())
        } catch {
            return OpticalDrive(id: id, name: name, media: nil, issue: error.localizedDescription)
        }
    }

    /// Drives of the same model report identical names; number them in the given (connection) order.
    static func numberingDuplicateNames(_ drives: [OpticalDrive]) -> [OpticalDrive] {
        let totals = Dictionary(drives.map { ($0.name, 1) }, uniquingKeysWith: +)
        var seen: [String: Int] = [:]
        return drives.map { drive in
            guard totals[drive.name, default: 0] > 1 else { return drive }
            let number = seen[drive.name, default: 0] + 1
            seen[drive.name] = number
            return OpticalDrive(id: drive.id, name: "\(drive.name) (\(number))", media: drive.media, issue: drive.issue)
        }
    }
}

public struct OpticalSnapshot: Equatable, Sendable {
    public let drives: [OpticalDrive]
    public let errorMessage: String?

    public init(drives: [OpticalDrive] = [], errorMessage: String? = nil) {
        self.drives = drives
        self.errorMessage = errorMessage
    }
}

public struct OpticalDriveError: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

@MainActor
public protocol OpticalDriveService: AnyObject {
    func start(onChange: @escaping @MainActor (OpticalSnapshot) -> Void) throws
    func refresh()
    func stop()
    func eject(media: OpticalMedia, from driveID: UInt64) async throws
}
