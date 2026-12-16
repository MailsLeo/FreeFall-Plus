import AppKit
import SwiftUI

/// Short lived, display only. No transcription history is stored on disk.
final class CaptionPanel: ObservableObject {
    @Published var source = "本地识别"
    @Published var status = ""
    @Published var confirmation: String?
    @Published var interim = ""
    @Published var last = ""
    @Published var outcome = ""
    private var window: NSPanel?
    private var expiry: DispatchWorkItem?

    func show() {
        guard window == nil, let area = NSScreen.main?.visibleFrame else { return }
        let width = min(520, area.width - 32)
        let frame = NSRect(x: area.midX - width / 2, y: area.minY + 28, width: width, height: 112)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = .none
        panel.contentView = NSHostingView(rootView: CaptionCard(model: self).frame(width: width, height: 112))
        panel.orderFrontRegardless()
        window = panel
    }

    func finish(_ text: String, _ message: String) {
        expiry?.cancel()
        last = String(text.prefix(200))
        outcome = message
        let item = DispatchWorkItem { [weak self] in
            self?.last = ""
            self?.outcome = ""
        }
        expiry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: item)
    }

    func hide() {
        expiry?.cancel()
        window?.orderOut(nil)
        window?.contentView = nil
        window = nil
        last = ""
        outcome = ""
        interim = ""
        status = ""
        confirmation = nil
    }
}

private struct CaptionCard: View {
    @ObservedObject var model: CaptionPanel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "waveform").foregroundStyle(.orange)
                Text(model.status).lineLimit(1)
                Spacer(minLength: 4)
                Text(model.source).foregroundStyle(.white.opacity(0.65))
            }.font(.system(size: 12, weight: .medium))
            if let confirmation = model.confirmation {
                Text(confirmation).font(.system(size: 17, weight: .semibold)).foregroundStyle(.orange)
                    .lineLimit(2).minimumScaleFactor(0.85)
            } else if !model.interim.isEmpty {
                Text(model.interim).font(.system(size: 18, weight: .medium))
                    .lineLimit(2).truncationMode(.head)
            }
            if !model.outcome.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(model.outcome).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange).fixedSize()
                    Text(model.last).font(.system(size: model.interim.isEmpty ? 17 : 13))
                        .lineLimit(model.interim.isEmpty ? 2 : 1)
                }
            }
        }
        .padding(.horizontal, 17).padding(.vertical, 12)
        .foregroundStyle(.white)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.86)))
        .frame(maxHeight: .infinity, alignment: .bottom)
    }
}
