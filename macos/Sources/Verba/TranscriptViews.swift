import AppKit
import SwiftUI

struct SpeakerBadge: View {
    let label: String
    let speaker: String
    let voice: Int?

    private var color: Color {
        if speaker == "me" { return Color(hex: 0xAD4626) }
        let colors: [UInt32] = [0x326799, 0x287161, 0x79569E, 0x916320, 0xA54E71, 0x497238, 0x4F569A, 0x276F80]
        guard let voice, (1...8).contains(voice) else { return .secondary }
        return Color(hex: colors[voice - 1])
    }

    var body: some View {
        Text(label)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.11), in: Capsule())
    }
}

/// Locate this transcript's own scroll view on macOS 14 as well as newer systems.
/// AppKit sends live-scroll notifications for user gestures, independent of programmatic scrolling.
struct TranscriptScrollObserver: NSViewRepresentable {
    let pause: () -> Void

    final class Marker: NSView {
        var pause: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if window != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
                    name: NSScrollView.didLiveScrollNotification, object: nil)
                if let clip = enclosingScrollView?.contentView {
                    clip.postsBoundsChangedNotifications = true
                    NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                        name: NSView.boundsDidChangeNotification, object: clip)
                }
            }
        }
        @objc private func scrolled(_ note: Notification) {
            guard let scroll = enclosingScrollView, scroll === note.object as? NSScrollView,
                  scroll.documentView != nil else { return }
            pauseIfAwayFromBottom(scroll)
        }
        @objc private func boundsChanged() {
            guard let event = NSApp.currentEvent,
                  [.scrollWheel, .leftMouseDragged, .keyDown].contains(event.type),
                  let scroll = enclosingScrollView else { return }
            pauseIfAwayFromBottom(scroll)
        }
        private func pauseIfAwayFromBottom(_ scroll: NSScrollView) {
            guard let doc = scroll.documentView else { return }
            let visible = scroll.documentVisibleRect
            let gap = doc.isFlipped ? doc.bounds.maxY - visible.maxY : visible.minY - doc.bounds.minY
            if gap > 4 { pause?() }
        }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.pause = pause }
}

struct SpeakerEditor: View {
    let session: SessionDetail
    let line: TranscriptLine
    let save: (Int?, String?) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var voice: Int
    @State private var name: String
    @State private var error: String?
    @State private var saving = false

    init(session: SessionDetail, line: TranscriptLine, save: @escaping (Int?, String?) async throws -> Void) {
        self.session = session
        self.line = line
        self.save = save
        let id = line.speaker == "me" ? 0 : line.voice ?? 1
        _voice = State(initialValue: id)
        _name = State(initialValue: session.voiceNames?[String(id)] ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("本句说话人", selection: $voice) {
                Text("我").tag(0)
                ForEach(1...8, id: \.self) { id in
                    Text(session.speakerLabel(speaker: "them", voice: id, via: nil)).tag(id)
                }
            }
            .onChange(of: voice) { _, id in name = session.voiceNames?[String(id)] ?? "" }
            if voice > 0 { TextField("此人在整场会议中的姓名", text: $name) }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            Button("保存") {
                saving = true
                Task {
                    do {
                        let changedName = name != (session.voiceNames?[String(voice)] ?? "")
                        try await save(voice == 0 ? nil : voice, changedName ? name : nil)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                    saving = false
                }
            }.disabled(saving)
        }.padding(12).frame(width: 230)
    }
}
