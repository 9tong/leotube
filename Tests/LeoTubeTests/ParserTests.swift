import Foundation
import Testing
@testable import YTMusicKit

struct ParserTests {
    private func json(_ text: String) throws -> JSON {
        JSON(try JSONSerialization.jsonObject(with: Data(text.utf8)))
    }

    @Test func searchesFindTheSameThingEveryTime() throws {
        // Swift orders dictionaries differently on each launch, so many keys.
        let entries = (0..<40).map { "\"k\($0)\": {\"id\": \($0)}" }.joined(separator: ",")
        let j = try json("{\(entries)}")
        #expect(j.first("id").int == 0)
        #expect(j.all("id").compactMap(\.int).prefix(3) == [0, 1, 10])
        #expect(try json(#"{"trackingParams": "x", "musicShelfRenderer": {}}"#).firstKey == "musicShelfRenderer")
    }

    @Test(arguments: ["Single", "EP", "单曲", "單曲", "シングル", "싱글"])
    func singlesAreKnownInOtherLanguages(_ word: String) {
        #expect(Parser.kind(forPageType: "MUSIC_PAGE_TYPE_ALBUM", firstSubtitle: word) == .single)
    }

    @Test func albumsStayAlbums() {
        #expect(Parser.kind(forPageType: "MUSIC_PAGE_TYPE_ALBUM", firstSubtitle: "专辑") == .album)
    }

    @Test func aRefusedEditIsAnError() throws {
        #expect(throws: YTMusicError.self) { try YTMusicClient.checkEdit(json(#"{"status": "STATUS_FAILED"}"#)) }
        try YTMusicClient.checkEdit(json(#"{"status": "STATUS_SUCCEEDED"}"#))
        try YTMusicClient.checkEdit(json("{}"))
    }

    @Test func theMenuSaysWhetherAnAlbumIsSaved() throws {
        func menu(_ status: String) throws -> JSON {
            try json("""
            {"menuRenderer": {"items": [{"toggleMenuServiceItemRenderer": {"defaultIcon": {"iconType": "X"},
              "defaultServiceEndpoint": {"likeEndpoint": {"status": "\(status)", "target": {"playlistId": "OLAK"}}}}}]}}
            """)
        }
        let unsaved = Parser.library(fromMenu: try menu("LIKE")), saved = Parser.library(fromMenu: try menu("INDIFFERENT"))
        #expect(unsaved.saved == false && unsaved.playlistId == "OLAK")
        #expect(saved.saved == true)
        #expect(Parser.library(fromMenu: try json("{}")).saved == nil)
    }
}
