import Foundation

/// Chapter slots remain owned by their title. This order only arranges the title's
/// direct children; flattening happens when a reader session is created.
nonisolated enum MCEntryContent: Codable, Hashable, Identifiable, Sendable {
    case chapter(UUID)
    case title(UUID)

    var id: Self { self }
}

nonisolated struct MCEntryChapter: Sendable {
    let entryID: UUID
    let slot: MCChapterSlot
}

/// Editable presentation details only: a new parent never inherits source links,
/// chapter ownership, reading history, or reader settings from a child.
nonisolated struct MCEntryDetails: Sendable {
    var title = ""
    var description = ""
    var author = ""
    var artist = ""
    var status = MCPersonalStatus.planned
    var categoryIDs: Set<UUID> = []
    var cover: MCLibraryCover?
    var hidesCover = false
}

nonisolated enum MCEntryGroupingMode: String, CaseIterable, Identifiable, Sendable {
    case nested, mergeChapters
    var id: Self { self }
    var title: String { self == .nested ? "Keep nested titles" : "Merge chapters" }
}

nonisolated enum MCMergedChapterNaming: String, CaseIterable, Identifiable, Sendable {
    case keepOriginal, numberInOrder
    var id: Self { self }
    var title: String { self == .keepOriginal ? "Keep original names" : "Number chapters in order" }
}

nonisolated extension MCLibraryState {
    var rootEntries: [MCPersonalEntry] { entries.filter { $0.parentEntryID == nil } }

    func titleDetails(of entry: MCPersonalEntry, sourceKey: String? = nil) -> MCEntryDetails {
        let source = listing(entry.primaryListingID)?.details
        let cover = covers.first { $0.id == entry.coverID }
            ?? source?.coverURL.map { MCLibraryCover(url: $0, sourceKey: sourceKey) }
        return MCEntryDetails(title: title(entry), description: description(entry),
            author: entry.authorOverride ?? source?.authors?.joined(separator: ", ") ?? "",
            artist: entry.artistOverride ?? source?.artists?.joined(separator: ", ") ?? "",
            status: entry.status, categoryIDs: entry.categoryIDs, cover: cover, hidesCover: entry.hidesCover)
    }

    @discardableResult
    mutating func groupEntries(_ ids: [UUID], details: MCEntryDetails,
                              mode: MCEntryGroupingMode = .nested,
                              naming: MCMergedChapterNaming = .keepOriginal) throws -> UUID {
        var seen = Set<UUID>()
        let orderedIDs = ids.filter { seen.insert($0).inserted }
        guard orderedIDs.count >= 2 else { throw MCLibraryFailure.invalid }
        guard orderedIDs.allSatisfy({ entry($0) != nil }) else { throw MCLibraryFailure.missing }
        // Selecting both a title and its descendant must not dismantle that subtree.
        let topLevel = orderedIDs.filter { seen.isDisjoint(with: ancestorIDs(of: $0)) }
        var candidate = self
        let id = try candidate.createManual(title: details.title, description: details.description, categories: details.categoryIDs)
        if let cover = details.cover, !details.hidesCover, !candidate.covers.contains(where: { $0.id == cover.id }) {
            candidate.covers.append(cover)
        }
        try candidate.editEntry(id) {
            $0.authorOverride = details.author
            $0.artistOverride = details.artist
            $0.status = details.status
            $0.coverID = details.hidesCover ? nil : details.cover?.id
            $0.hidesCover = details.hidesCover
        }
        switch mode {
        case .nested:
            for child in topLevel { try candidate.moveEntry(child, into: id) }
        case .mergeChapters:
            try candidate.mergeChapters(from: topLevel, into: id, naming: naming)
        }
        candidate.normalizeContentOrders()
        self = candidate
        return id
    }

    /// Move presentation slots while leaving physical chapters, downloads and history intact.
    private mutating func mergeChapters(from roots: [UUID], into id: UUID, naming: MCMergedChapterNaming) throws {
        let sourceEntries = roots.flatMap { entriesIncludingDescendants(of: [$0]) }
        let sourceIDs = Set(sourceEntries.map(\.id))
        var includedChapters = Set<UUID>()
        var chosenSplitGroups: [UUID: UUID] = [:]
        var splitParts: [UUID: Set<Int>] = [:]
        var slots: [MCChapterSlot] = []
        for item in roots.flatMap({ flattenedChapters(entryID: $0) }) {
            var slot = item.slot
            // The same physical chapter can belong to several titles, but only once in an entry.
            slot.variants = slot.variants.filter { variant in
                if let plan = variant.pageSelection {
                    if let chosen = chosenSplitGroups[variant.chapterID] {
                        guard chosen == plan.originID else { return false }
                    } else {
                        guard !includedChapters.contains(variant.chapterID) else { return false }
                        chosenSplitGroups[variant.chapterID] = plan.originID
                    }
                    guard splitParts[variant.chapterID, default: []].insert(plan.part).inserted else { return false }
                    includedChapters.insert(variant.chapterID)
                    return true
                }
                return includedChapters.insert(variant.chapterID).inserted
            }
            guard let first = slot.variants.first else { continue }
            if !slot.variants.contains(where: { $0.id == slot.preferredID }) { slot.preferredID = first.id }
            if naming == .numberInOrder {
                for index in slot.variants.indices {
                    slot.variants[index].edits.title = "Chapter \(slots.count + 1)"
                    slot.variants[index].edits.number = String(slots.count + 1)
                }
            }
            slots.append(slot)
        }

        var links: [MCEntrySourceLink] = []
        var seenListings = Set<UUID>()
        let listingsByIdentity = Dictionary(uniqueKeysWithValues: listings.map { ($0.identity, $0.id) })
        let chaptersByListing = Dictionary(grouping: chapters) { listingsByIdentity[$0.identity.listing] }
        for original in sourceEntries.flatMap(\.links) where seenListings.insert(original.listingID).inserted {
            let owners = sourceEntries.filter { $0.links.contains { $0.listingID == original.listingID } }
            let originals = owners.compactMap { entry in entry.links.first { $0.listingID == original.listingID } }
            var link = original
            link.followsNewChapters = originals.contains { $0.followsNewChapters }
            link.needsInitialImport = originals.contains { $0.needsInitialImport == true }
            if originals.contains(where: { $0.language != original.language }) { link.language = nil }
            // Do not reintroduce known chapters that were removed or intentionally never imported.
            let known = chaptersByListing[original.listingID] ?? []
            link.followBaseline = Set(known.filter { chapter in
                !owners.contains { owner in
                    guard let source = owner.links.first(where: { $0.listingID == original.listingID }) else { return false }
                    return (source.followsNewChapters || source.needsInitialImport == true)
                        && (source.language == nil || source.language == chapter.record.language)
                        && !owner.exclusions.contains(chapter.id)
                        && !(source.followBaseline ?? []).contains(chapter.id)
                }
            }.map(\.id))
            links.append(link)
        }
        let exclusions = sourceEntries.reduce(into: Set<UUID>()) { $0.formUnion($1.exclusions) }.subtracting(includedChapters)
        // Titles that all listed their last chapter first keep doing so as one.
        let series = roots.filter { flattenedChapters(entryID: $0).count > 1 }.compactMap { entry($0) }
        let lastFirst = !series.isEmpty && series.allSatisfy {
            $0.chapterSort == .numberDescending || ($0.descendingDisplay && ($0.chapterSort ?? .custom) == .custom)
        }
        let lastRead = sourceEntries.compactMap(\.lastReadAt).max()
        try editEntry(id) { entry in
            entry.manualOrder = true
            entry.slots = slots
            entry.contentOrder = slots.map { .chapter($0.id) }
            entry.descendingDisplay = lastFirst
            entry.links = links
            entry.exclusions = exclusions
            entry.lastReadAt = lastRead
            entry.readerOverride = roots.first.flatMap { root in sourceEntries.first { $0.id == root }?.readerOverride }
        }
        var seenUpdates = Set<String>()
        updates = updates.compactMap { update in
            var moved = update
            if sourceIDs.contains(moved.entryID) { moved.entryID = id }
            return seenUpdates.insert("\(moved.entryID):\(moved.chapterID)").inserted ? moved : nil
        }
        var seenReading = Set<UUID>()
        readingEntryIDs = readingIDs.map { sourceIDs.contains($0) ? id : $0 }.filter { seenReading.insert($0).inserted }
        // Slots and variants retain their IDs, so chapter bookmarks can follow the new owner.
        removeEntries(sourceIDs)
    }

    /// Every title is one random candidate, including descendants of Reading titles.
    /// Overlapping Reading selections never give a nested title extra weight.
    func entriesIncludingDescendants(of ids: Set<UUID>) -> [MCPersonalEntry] {
        let children = entryTree.children
        var included = ids, pending = Array(ids)
        while let next = pending.popLast() {
            for child in children[next] ?? [] where included.insert(entries[child].id).inserted { pending.append(entries[child].id) }
        }
        return entries.filter { included.contains($0.id) }
    }

    func contents(of entry: MCPersonalEntry) -> [MCEntryContent] {
        orderedContents(of: entry, children: children(of: entry.id))
    }

    private func orderedContents(of entry: MCPersonalEntry, children: [MCPersonalEntry]) -> [MCEntryContent] {
        let available = entry.slots.map { MCEntryContent.chapter($0.id) } + children.map { .title($0.id) }
        let valid = Set(available)
        var seen = Set<MCEntryContent>()
        return ((entry.contentOrder ?? []) + available).filter { valid.contains($0) && seen.insert($0).inserted }
    }

    /// Iterative traversal supports deep nesting without using the call stack.
    func flattenedChapters(entryID: UUID) -> [MCEntryChapter] {
        var pending: [(UUID, MCEntryContent)] = [(entryID, .title(entryID))]
        var visited = Set<UUID>()
        var result: [MCEntryChapter] = []
        // Slots are looked up only within visited titles, instead of indexing the whole library.
        var slots: [UUID: MCChapterSlot] = [:]
        while let (owner, item) = pending.popLast() {
            switch item {
            case .chapter(let id):
                if let slot = slots[id] { result.append(.init(entryID: owner, slot: slot)) }
            case .title(let id):
                guard visited.insert(id).inserted, let entry = self.entry(id) else { continue }
                for slot in entry.slots where slots[slot.id] == nil { slots[slot.id] = slot }
                pending.append(contentsOf: orderedContents(of: entry, children: children(of: id)).reversed().map { (id, $0) })
            }
        }
        return result
    }

    /// Closest parent first. Invalid imported cycles are rejected by validate().
    func ancestorIDs(of id: UUID) -> [UUID] {
        let parents = entryTree.parents
        var result: [UUID] = [], visited: Set<UUID> = [id]
        var current = parents[id]
        while let parent = current, visited.insert(parent).inserted {
            result.append(parent)
            current = parents[parent]
        }
        return result
    }

    func parentPath(of entry: MCPersonalEntry) -> String? {
        let titles = ancestorIDs(of: entry.id).reversed().compactMap { self.entry($0).map(title) }
        return titles.isEmpty ? nil : titles.joined(separator: " > ")
    }

    func descendantIDs(of id: UUID) -> Set<UUID> {
        let children = entryTree.children
        var pending = [id], visited: Set<UUID> = [id]
        while let next = pending.popLast() {
            for child in children[next] ?? [] where visited.insert(entries[child].id).inserted { pending.append(entries[child].id) }
        }
        visited.remove(id)
        return visited
    }

    /// Every source title these entries were made from.
    func sourceListingIDs(of entries: [MCPersonalEntry]) -> Set<UUID> {
        entries.reduce(into: Set<UUID>()) { result, entry in
            if let primary = entry.primaryListingID { result.insert(primary) }
            result.formUnion(entry.links.map(\.listingID))
        }
    }

    func canMove(_ id: UUID, into parentID: UUID) -> Bool {
        entry(id) != nil && entry(parentID) != nil && id != parentID && !ancestorIDs(of: parentID).contains(id)
    }

    mutating func moveEntry(_ id: UUID, into parentID: UUID?) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw MCLibraryFailure.missing }
        if let parentID, !canMove(id, into: parentID) { throw MCLibraryFailure.nestingCycle }
        guard entries[index].parentEntryID != parentID else { return }
        let oldParent = entries[index].parentEntryID
        // Freeze the parent's current order before inserting the new child.
        if let parentID, let parent = entry(parentID) {
            let order = contents(of: parent) + [.title(id)]
            try editEntry(parentID) { $0.manualOrder = true; $0.contentOrder = order }
        }
        entries[index].parentEntryID = parentID
        entries[index].updatedAt = Date()
        entries[index].sequenceRevision += 1
        if let oldParent {
            try editEntry(oldParent) { $0.contentOrder?.removeAll { $0 == .title(id) } }
        }
    }

    mutating func reorderContents(entryID: UUID, order: [MCEntryContent]) throws {
        guard let entry = entry(entryID) else { throw MCLibraryFailure.missing }
        guard order.count == Set(order).count, Set(order) == Set(contents(of: entry)) else { throw MCLibraryFailure.stalePreview }
        try editEntry(entryID) { $0.manualOrder = true; $0.contentOrder = order }
    }

    /// Order references are hints: deleted slots disappear and newly fetched chapters append.
    /// Parent links are authoritative, including when merging an older backup.
    mutating func normalizeContentOrders() {
        let children = Dictionary(grouping: entries.filter { $0.parentEntryID != nil }, by: { $0.parentEntryID! })
        for i in entries.indices where entries[i].contentOrder != nil {
            entries[i].contentOrder = orderedContents(of: entries[i], children: children[entries[i].id] ?? [])
        }
    }

    /// Aggregate once per saved snapshot; category swipes do not rescan descendants.
    func chapterCounts() -> [UUID: (total: Int, unread: Int)] {
        let completedIDs = Set(chapters.filter { completed.contains($0.identity) }.map(\.id))
        let parents = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in entry.parentEntryID.map { (entry.id, $0) } })
        var remaining = Dictionary(grouping: entries.filter { $0.parentEntryID != nil }, by: { $0.parentEntryID! }).mapValues(\.count)
        var counts = Dictionary(uniqueKeysWithValues: entries.map { entry in
            (entry.id, (total: entry.slots.count, unread: entry.slots.filter {
                !($0.completionOverride ?? $0.preferred.map { $0.pageSelection == nil && completedIDs.contains($0.chapterID) } ?? false)
            }.count))
        })
        var ready = entries.filter { remaining[$0.id, default: 0] == 0 }.map(\.id)
        while let id = ready.popLast(), let value = counts[id] {
            guard let parent = parents[id], let current = counts[parent] else { continue }
            counts[parent] = (current.total + value.total, current.unread + value.unread)
            remaining[parent, default: 0] -= 1
            if remaining[parent] == 0 { ready.append(parent) }
        }
        return counts
    }
}
