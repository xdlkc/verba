import SwiftUI

extension SearchHit {
    func preview(for query: String) -> String {
        if let translation, !text.localizedCaseInsensitiveContains(query),
           translation.localizedCaseInsensitiveContains(query) {
            return translation
        }
        return text
    }

    func targetLine(in lines: [TranscriptLine]) -> String? {
        if let lineId { return lineId }
        guard let t else { return nil }
        return lines.min(by: { abs($0.t - t) < abs($1.t - t) })?.id
    }
}

/// Both windows debounce input and cancel superseded queries, including a change of meeting.
struct MeetingSearchResults<Content: View>: View {
    let backend: BackendClient
    let query: String
    let sessionId: String?
    @ViewBuilder let content: ([SearchHit], String) -> Content

    private struct Request: Equatable {
        let query: String
        let sessionId: String?
        let attempt: Int
    }

    @State private var attempt = 0
    @State private var completed: Request?
    @State private var hits: [SearchHit] = []
    @State private var errorMessage: String?

    var body: some View {
        let request = Request(query: query.trimmingCharacters(in: .whitespacesAndNewlines),
                              sessionId: sessionId, attempt: attempt)
        VStack(alignment: .leading, spacing: 0) {
            if !request.query.isEmpty {
                if completed != request {
                    ProgressView("正在搜索…").controlSize(.small).font(.caption)
                } else if let errorMessage {
                    HStack {
                        Text("搜索失败").help(errorMessage).foregroundStyle(.red)
                        Button("重试") { attempt += 1 }
                    }.font(.caption)
                } else if hits.isEmpty {
                    Text("没有找到匹配记录").font(.caption).foregroundStyle(.secondary)
                } else {
                    content(hits, request.query)
                }
            }
        }
        .task(id: request) {
            guard !request.query.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let result = try await backend.search(query: request.query, sessionId: request.sessionId)
                guard !Task.isCancelled else { return }
                hits = result
                errorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                hits = []
                errorMessage = error.localizedDescription
            }
            completed = request
        }
    }
}
