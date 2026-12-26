import Foundation
import Testing
@testable import Verba

@Test func searchEncodesPlusInFormQueries() {
    let url = BackendClient().searchURL(query: "C++ & AI", sessionId: "会+议")
    #expect(url.query?.contains("+") == false)
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    #expect(items?.first?.value == "C++ & AI")
    #expect(items?.last?.value == "会+议")
}

@Test func searchPreviewsTheMatchingLanguageAndLocatesTimedNotes() {
    let hit = SearchHit(sessionId: "s", sessionTitle: "产品会议", lineId: nil, t: 13, kind: "notes",
                        text: "发布计划", translation: "Release schedule", homophoneMatch: false)
    #expect(hit.preview(for: "计划") == "发布计划")
    #expect(hit.preview(for: "SCHEDULE") == "Release schedule")
    let lines = [0, 12, 25].map { t in
        TranscriptLine(id: "\(t)", t: Double(t), speaker: "them", src: "", srcLang: "zh", dstLang: "en",
                       voice: nil, via: nil)
    }
    #expect(hit.targetLine(in: lines) == "12")
    #expect(hit.targetLine(in: []) == nil)
}

@Test func exportRejectsErrorsBeforeSavingOrCopying() throws {
    let url = URL(string: "http://127.0.0.1:4391/api/sessions/missing/export")!
    let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
    #expect(throws: NSError.self) { try BackendClient.checkedResponse(Data(), response: response) }
    let valid = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    let bytes = Data("会议".utf8)
    #expect(try BackendClient.checkedResponse(bytes, response: valid) == bytes)
}
