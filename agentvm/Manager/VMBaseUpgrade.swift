struct VMBaseUpgrade {
    let original: VMBaseRevision
    let targets: [VMBaseRevision]

    init?(source: VMRecord, revisions: [VMBaseRevision]) {
        guard source.isCloneSource, source.temporaryClone != true,
            let original = revisions.first(where: { $0.id == source.baseRevisionID })
        else { return nil }
        self.original = original
        let current = VMBaseStore.currentRevisions(in: revisions).filter { Self.permits($0, insteadOf: original) }
        let sameFamily = current.filter { $0.familyID == original.familyID }
        targets = sameFamily + current.filter { $0.familyID != original.familyID }
    }

    static func permits(_ target: VMBaseRevision, insteadOf original: VMBaseRevision) -> Bool {
        target.id != original.id && (target.familyID != original.familyID || target.number > original.number)
    }
}
