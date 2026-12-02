import Foundation

struct PlaybackMediaIdentityTracker {
    private struct DriveState: Sendable {
        var registryMediaID: UInt64?
        var mediaID = UUID()
        var generation: UInt64 = 0
    }

    private var driveStates: [UInt64: DriveState] = [:]

    mutating func update(_ drives: [OpticalDrive]) -> [OpticalDrive] {
        let presentDriveIDs = Set(drives.map(\.id))
        for driveID in Array(driveStates.keys) where !presentDriveIDs.contains(driveID) {
            driveStates[driveID]?.registryMediaID = nil
        }

        var identifiedDrives: [OpticalDrive] = []
        identifiedDrives.reserveCapacity(drives.count)
        for drive in drives {
            guard drive.issue == nil else {
                identifiedDrives.append(drive)
                continue
            }
            guard let media = drive.media else {
                driveStates[drive.id]?.registryMediaID = nil
                identifiedDrives.append(drive)
                continue
            }

            var state = driveStates[drive.id, default: DriveState()]
            if state.registryMediaID != media.id {
                state.registryMediaID = media.id
                state.mediaID = UUID()
                state.generation += 1
            }
            driveStates[drive.id] = state
            let facts = Self.facts(for: media, mediaID: state.mediaID, generation: state.generation)
            let identifiedMedia = OpticalMedia(
                id: media.id,
                bsdName: media.bsdName,
                contents: media.contents,
                isMounted: media.isMounted,
                isEjectable: media.isEjectable,
                sizeBytes: media.sizeBytes,
                playbackFacts: facts
            )
            identifiedDrives.append(
                OpticalDrive(id: drive.id, name: drive.name, media: identifiedMedia, issue: drive.issue)
            )
        }
        return identifiedDrives
    }

    mutating func resetPresence() {
        for driveID in Array(driveStates.keys) {
            driveStates[driveID]?.registryMediaID = nil
        }
    }

    private static func facts(
        for media: OpticalMedia, mediaID: UUID, generation: UInt64
    ) -> PlaybackMediaFacts {
        let kind: PlaybackMediaKind
        let audioTrackCount: UInt32
        switch media.contents {
        case .audioCD(let table):
            kind = .audioCD
            audioTrackCount = UInt32(clamping: table.audioTracks.count)
        case .dataCD:
            kind = .dataCD
            audioTrackCount = 0
        case .dvdOrBluRay:
            kind = .dvdOrBluRay
            audioTrackCount = 0
        case .possibleSACD:
            kind = .dvdOrBluRay
            audioTrackCount = 0
        case .other:
            kind = .unknown
            audioTrackCount = 0
        case .reading, .unreadable:
            kind = .unknown
            audioTrackCount = 0
        }
        return PlaybackMediaFacts(
            mediaID: mediaID,
            generation: generation,
            kind: kind,
            audioTrackCount: audioTrackCount,
            isMounted: media.isMounted,
            isEjectable: media.isEjectable
        )
    }
}
