import Foundation
import YTMusicKit

/// The songs to play, in order, and which one is on. A plain value with no
/// playback in it, so its rules can be tested on their own.
///
/// Every place in the queue has its own identity: the same song can be queued
/// twice, and moving or removing one must not touch the other.
struct PlayQueue: Equatable {
    struct Entry: Identifiable, Hashable {
        let id: UUID
        var item: MediaItem

        init(_ item: MediaItem) {
            id = UUID()
            self.item = item
        }
    }

    private(set) var entries: [Entry] = []
    private(set) var index = -1
    /// The order before shuffling; nil when the queue isn't shuffled.
    private var original: [UUID]?

    init() {}

    init(_ items: [MediaItem], index: Int = 0) {
        entries = items.map(Entry.init)
        self.index = entries.isEmpty ? -1 : min(max(index, 0), entries.count - 1)
    }

    var isEmpty: Bool { entries.isEmpty }
    var isShuffled: Bool { original != nil }
    var current: Entry? { entries.indices.contains(index) ? entries[index] : nil }
    var next: Entry? { hasNext ? entries[index + 1] : nil }
    var hasNext: Bool { index + 1 < entries.count }
    var upNextCount: Int { max(entries.count - index - 1, 0) }
    var upNext: [Entry] { hasNext ? Array(entries[(index + 1)...]) : [] }
    /// Songs earlier in the queue, which have already played.
    var played: [Entry] { index > 0 ? Array(entries[..<min(index, entries.count)]) : [] }

    // MARK: - Moving through it

    /// Makes the song at `i` the current one. False if there is none.
    @discardableResult
    mutating func select(_ i: Int) -> Bool {
        guard entries.indices.contains(i) else { return false }
        index = i
        return true
    }

    // MARK: - Adding

    /// Puts songs right after the current one.
    mutating func insertNext(_ items: [MediaItem]) {
        let new = items.map(Entry.init), currentID = current?.id
        entries.insert(contentsOf: new, at: min(index + 1, entries.count))
        if var order = original {
            let at = currentID.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? order.count
            order.insert(contentsOf: new.map(\.id), at: at)
            original = order
        }
    }

    /// Adds songs to the end or, `mixedIn`, at random places among the songs
    /// still to come (for the rest of a list that's being shuffled).
    mutating func append(_ items: [MediaItem], mixedIn: Bool = false) {
        let new = items.map(Entry.init)
        original? += new.map(\.id)
        guard mixedIn else { entries += new; return }
        let upNext = (self.upNext + new).shuffled()
        entries = Array(entries[...max(index, -1)]) + upNext
    }

    /// Adds the songs that aren't in the queue yet, as a radio's next songs
    /// often repeat earlier ones. Returns how many were new.
    @discardableResult
    mutating func appendNew(_ items: [MediaItem]) -> Int {
        var seen = Set(entries.compactMap(\.item.videoId))
        let fresh = items.filter { $0.videoId.map { seen.insert($0).inserted } ?? false }
        append(fresh)
        return fresh.count
    }

    /// Fills in details of one entry (its place and identity stay).
    mutating func update(_ id: UUID, _ change: (inout MediaItem) -> Void) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        change(&entries[i].item)
    }

    // MARK: - Editing

    /// Removes songs. True if the current one was among them; what followed it
    /// is then the current one.
    @discardableResult
    mutating func remove(at offsets: IndexSet) -> Bool {
        let offsets = offsets.filteredIndexSet { entries.indices.contains($0) }
        let gone = Set(offsets.map { entries[$0].id })
        let removedCurrent = offsets.contains(index)
        index -= offsets.count { $0 < index }
        entries.removeAll { gone.contains($0.id) }
        original?.removeAll { gone.contains($0) }
        index = min(index, entries.count - 1)
        return removedCurrent
    }

    /// Moves songs, as in SwiftUI's `onMove`; the current song stays current.
    mutating func move(from source: IndexSet, to destination: Int) {
        let id = current?.id
        let source = source.filteredIndexSet { entries.indices.contains($0) }
        let moved = source.map { entries[$0] }
        let at = destination - source.count { $0 < destination }
        entries.removeAll { e in moved.contains { $0.id == e.id } }
        entries.insert(contentsOf: moved, at: min(max(at, 0), entries.count))
        if let id { index = entries.firstIndex { $0.id == id } ?? index }
    }

    mutating func clearUpNext() {
        guard index >= 0 else { return }
        entries = Array(entries[...index])
        let left = Set(entries.map(\.id))
        original?.removeAll { !left.contains($0) }
    }

    // MARK: - Shuffle

    /// Shuffles the songs still to come.
    mutating func shuffle() {
        if original == nil { original = entries.map(\.id) }
        guard hasNext else { return }
        entries = Array(entries[...index]) + upNext.shuffled()
    }

    /// Puts the songs back in the order they were in.
    mutating func unshuffle() {
        guard let original else { return }
        self.original = nil
        let id = current?.id
        let place = Dictionary(uniqueKeysWithValues: original.enumerated().map { ($1, $0) })
        entries.sort { place[$0.id] ?? .max < place[$1.id] ?? .max }
        if let id { index = entries.firstIndex { $0.id == id } ?? index }
    }

    // MARK: - Saving

    /// The part of the queue around the current song that is kept for the next
    /// launch.
    struct Saved: Codable, Equatable {
        var queue: [MediaItem]
        var index: Int
        /// When shuffled: positions in `queue`, in the original order.
        var order: [Int]?
    }

    func saved(before: Int = 50, limit: Int = 250) -> Saved {
        let first = max(0, index - before)
        let kept = Array(entries.dropFirst(first).prefix(limit))
        let place = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($1.id, $0) })
        return Saved(queue: kept.map(\.item), index: index - first, order: original?.compactMap { place[$0] })
    }

    init?(_ s: Saved) {
        guard s.queue.indices.contains(s.index) else { return nil }
        self.init(s.queue, index: s.index)
        if let order = s.order, order.sorted() == Array(entries.indices) { original = order.map { entries[$0].id } }
    }
}
