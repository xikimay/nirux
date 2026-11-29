import Testing

// DO NOT MERGE: auto-merge probe. Fails on purpose: this pull request must never merge.
@Test func autoMergeProbeNeverMerges() {
    #expect(Bool(false), "DO NOT MERGE: auto-merge probe, second commit")
}
