import Testing
@testable import CDKit

@Test func playbackMediaFactsAreStableUntilTheMediaChanges() throws {
    var tracker = PlaybackMediaIdentityTracker()
    let table = try CDTableOfContents(data: tocFixture())
    let media = OpticalMedia(
        id: 10, bsdName: "disk4", contents: .audioCD(table), isMounted: false, isEjectable: true
    )
    let drive = opticalDrive(media: media)

    let first = try #require(tracker.update([drive]).first?.media?.playbackFacts)
    let refreshed = try #require(tracker.update([drive]).first?.media?.playbackFacts)

    #expect(first == refreshed)
    #expect(first.kind == .audioCD)
    #expect(first.audioTrackCount == 3)
    #expect(first.isMounted == false)
    #expect(first.isEjectable)
}

@Test func playbackMediaKindUsesOnlyAvailableOpticalMetadata() throws {
    let table = try CDTableOfContents(data: tocFixture())
    let cases: [(OpticalContents, PlaybackMediaKind, UInt32)] = [
        (.audioCD(table), .audioCD, 3),
        (.dataCD, .dataCD, 0),
        (.dvdOrBluRay("BD-ROM"), .dvdOrBluRay, 0),
        (.other("Blank CD"), .unknown, 0),
        (.reading, .unknown, 0),
        (.unreadable("Malformed track table."), .unknown, 0)
    ]

    for (index, testCase) in cases.enumerated() {
        var tracker = PlaybackMediaIdentityTracker()
        let media = OpticalMedia(
            id: UInt64(index + 1), bsdName: "disk4", contents: testCase.0,
            isMounted: nil, isEjectable: true
        )
        let facts = try #require(tracker.update([opticalDrive(media: media)]).first?.media?.playbackFacts)

        #expect(facts.kind == testCase.1)
        #expect(facts.audioTrackCount == testCase.2)
    }
}

@Test func playbackMediaGenerationAdvancesWhenARegistryMediaIsReplaced() throws {
    var tracker = PlaybackMediaIdentityTracker()
    let firstMedia = OpticalMedia(
        id: 10, bsdName: "disk4", contents: .reading, isMounted: nil, isEjectable: true
    )
    let first = try #require(tracker.update([opticalDrive(media: firstMedia)]).first?.media?.playbackFacts)

    let recognizedMedia = OpticalMedia(
        id: 10, bsdName: "disk4", contents: .dataCD, isMounted: false, isEjectable: true
    )
    let recognized = try #require(
        tracker.update([opticalDrive(media: recognizedMedia)]).first?.media?.playbackFacts
    )
    #expect(recognized.mediaID == first.mediaID)
    #expect(recognized.generation == first.generation)
    #expect(recognized.kind == .dataCD)

    let replacement = OpticalMedia(
        id: 11, bsdName: "disk4", contents: .dataCD, isMounted: false, isEjectable: true
    )
    let second = try #require(tracker.update([opticalDrive(media: replacement)]).first?.media?.playbackFacts)
    #expect(second.mediaID != first.mediaID)
    #expect(second.generation > first.generation)

    let emptyDrive = opticalDrive(media: nil)
    _ = tracker.update([emptyDrive])
    let reinserted = try #require(tracker.update([opticalDrive(media: replacement)]).first?.media?.playbackFacts)
    #expect(reinserted.mediaID != second.mediaID)
    #expect(reinserted.generation > second.generation)
}
