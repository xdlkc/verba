import Foundation

/// One ordered HTTP writer per listening session. Finals bypass the draft throttle.
@MainActor
final class LivePieceSender {
    typealias Send = (DraftSubtitle, Bool, Bool) async -> Void
    private let send: Send
    private let interval: Duration
    private var drafts: [DraftSubtitle] = []
    private var finals: [(DraftSubtitle, Bool)] = []
    private var sending: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var nextDraft = ContinuousClock.now

    init(interval: Duration = .milliseconds(450), send: @escaping Send) {
        self.interval = interval
        self.send = send
    }

    func submit(_ piece: DraftSubtitle, final: Bool, cut: Bool = false) {
        if final {
            drafts.removeAll { $0.speaker == piece.speaker }
            finals.append((piece, cut))
            timer?.cancel()
            timer = nil
        } else if let idx = drafts.firstIndex(where: { $0.speaker == piece.speaker }) {
            drafts[idx] = piece
        } else {
            drafts.append(piece)
        }
        pump()
    }

    private func pump() {
        guard sending == nil else { return }
        let piece: DraftSubtitle
        let final = !finals.isEmpty
        var cut = false
        if final {
            (piece, cut) = finals.removeFirst()
        } else {
            guard !drafts.isEmpty, timer == nil else { return }
            if ContinuousClock.now < nextDraft {
                timer = Task {
                    do { try await Task.sleep(until: nextDraft, clock: .continuous) } catch { return }
                    timer = nil
                    pump()
                }
                return
            }
            piece = drafts.removeFirst()
            nextDraft = .now + interval
        }
        sending = Task {
            await send(piece, final, cut)
            sending = nil
            pump()
        }
    }

    func drain() async {
        while let task = sending ?? timer { await task.value }
    }
}
