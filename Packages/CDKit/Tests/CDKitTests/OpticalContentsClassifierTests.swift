import Testing
@testable import CDKit

@Test func classifyNonblankDVDAndBluRayAsPossibleSACD() {
    #expect(OpticalContentsClassifier.nonCDMedia(type: "DVD-ROM", size: 1) == .possibleSACD(.dvd))
    #expect(OpticalContentsClassifier.nonCDMedia(type: "BD-R", size: 1) == .possibleSACD(.bluRay))
    #expect(OpticalContentsClassifier.nonCDMedia(type: "Blu-ray BD-ROM", size: 1) == .possibleSACD(.bluRay))
}

@Test func doNotClassifyBlankOrUnknownMediaAsSACDCandidates() {
    #expect(OpticalContentsClassifier.nonCDMedia(type: "DVD-R", size: 0) == .other("Blank DVD"))
    #expect(OpticalContentsClassifier.nonCDMedia(type: "BD-RW", size: nil) == .other("BD-RW"))
    #expect(OpticalContentsClassifier.nonCDMedia(type: "MO", size: 1) == .other("MO"))
    #expect(OpticalContentsClassifier.nonCDMedia(type: nil, size: 1) == .other("DVD / Blu-ray / non-CD media"))
}
