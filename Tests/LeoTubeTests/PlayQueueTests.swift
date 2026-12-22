import Foundation
import Testing
import YTMusicKit
@testable import LeoTube

struct PlayQueueTests {
    private func ids(_ q: PlayQueue) -> [String] { q.entries.map(\.item.id) }

    @Test func aSongQueuedTwiceStaysTwoPlaces() {
        var q = PlayQueue(songs("A", "C", "B", "C"), index: 3)
        let current = q.current
        q.move(from: [0], to: 3)
        #expect(ids(q) == ["C", "B", "A", "C"])
        #expect(q.index == 3)
        #expect(q.current == current)
        q.remove(at: [0])
        #expect(ids(q) == ["B", "A", "C"])
        #expect(q.current == current)
    }

    @Test func movingTheCurrentSongFollowsIt() {
        var q = PlayQueue(songs("A", "B", "C"), index: 0)
        q.move(from: [0], to: 3)
        #expect(ids(q) == ["B", "C", "A"])
        #expect(q.index == 2)
    }

    @Test func removingTheCurrentSongGoesToTheOneAfterIt() {
        var q = PlayQueue(songs("A", "B", "C"), index: 1)
        #expect(q.remove(at: [1]) == true)
        #expect(q.current?.item.id == "C")
        #expect(q.remove(at: [0]) == false)
        #expect(q.current?.item.id == "C")
        #expect(q.remove(at: [0]) == true)
        #expect(q.isEmpty && q.current == nil && q.index == -1)
    }

    @Test func removingTheLastSongWhileItPlaysGoesToTheOneBefore() {
        var q = PlayQueue(songs("A", "B"), index: 1)
        q.remove(at: [1])
        #expect(q.current?.item.id == "A")
    }

    @Test func unshufflingRestoresTheOrderWithSongsAddedMeanwhile() {
        let all = (0..<20).map { song("\($0)") }
        var q = PlayQueue(all, index: 4)
        q.shuffle()
        #expect(ids(q).prefix(5) == ["0", "1", "2", "3", "4"])
        #expect(Set(ids(q)) == Set(all.map(\.id)))
        q.insertNext([song("next")])
        q.append([song("last")])
        q.remove(at: [q.entries.firstIndex { $0.item.id == "10" }!])
        q.unshuffle()
        let expected = ["0", "1", "2", "3", "4", "next"] + (5..<20).filter { $0 != 10 }.map(String.init) + ["last"]
        #expect(ids(q) == expected)
        #expect(q.current?.item.id == "4")
    }

    @Test func aRadiosRepeatsAreSkippedButNewSongsKept() {
        var q = PlayQueue(songs("A", "B"))
        #expect(q.appendNew(songs("B", "C", "C", "D")) == 2)
        #expect(ids(q) == ["A", "B", "C", "D"])
    }

    @Test func songsMixedInDontMoveWhatHasPlayed() {
        var q = PlayQueue(songs("A", "B", "C"), index: 1)
        q.append(songs("D", "E"), mixedIn: true)
        #expect(ids(q).prefix(2) == ["A", "B"])
        #expect(Set(ids(q)) == ["A", "B", "C", "D", "E"])
    }

    @Test func savingKeepsThePlaceAndTheOriginalOrder() throws {
        var q = PlayQueue((0..<400).map { song("\($0)") }, index: 100)
        q.shuffle()
        let saved = q.saved()
        #expect(saved.queue.count == 250)
        var restored = try #require(PlayQueue(saved))
        #expect(restored.current?.item.id == "100")
        #expect(restored.isShuffled)
        restored.unshuffle()
        let numbers = restored.entries.compactMap { Int($0.item.id) }
        #expect(numbers == numbers.sorted())
    }

    @Test func badSavedQueuesAreRefused() {
        #expect(PlayQueue(PlayQueue.Saved(queue: [], index: 0)) == nil)
        #expect(PlayQueue(PlayQueue.Saved(queue: songs("A"), index: 3)) == nil)
        // An order that doesn't fit the songs is ignored, not trusted.
        #expect(PlayQueue(PlayQueue.Saved(queue: songs("A", "B"), index: 0, order: [0, 5]))?.isShuffled == false)
    }
}
