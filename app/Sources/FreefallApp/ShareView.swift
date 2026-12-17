import FreefallClient
import FreefallCore
import SwiftUI

/// Sharing changes are provisional until the user confirms this window.
struct ShareConsent: View {
    @ObservedObject var state: AppState
    var done: () -> Void
    @ViewState private var mode: CaptureMode
    @ViewState private var app: String
    @ViewState private var apps: [String] = []

    init(state: AppState, done: @escaping () -> Void) {
        self.state = state
        self.done = done
        _mode = ViewState(initialValue: state.captureMode)
        _app = ViewState(initialValue: state.privateApp)
    }

    private var missingApp: Bool { mode == .app && app.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if state.wantsLive {
                Text("Live 会持续使用麦克风并共享画面。只需说一条指令时，请取消 Live，再点输入框旁的麦克风。")
                    .font(T.callout.weight(.semibold)).foregroundStyle(P.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(state.disclosureText)
                .font(T.body).foregroundStyle(P.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let new = state.disclosureNewLine {
                Text(new).font(T.callout.weight(.semibold)).foregroundStyle(P.ink)
            }
            if mode == .app {
                HStack(spacing: 8) {
                    Text("共享应用").font(T.callout).foregroundStyle(P.ink2)
                    Picker("", selection: $app) {
                        Text("请选择应用").tag("")
                        ForEach(apps, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().frame(width: 220)
                    .accessibilityLabel("私密模式下共享的应用")
                    Button("刷新列表") { refresh() }
                }
                if missingApp {
                    Label("请先选择一个已打开的应用，才能确认共享。", systemImage: "info.circle")
                        .font(T.callout).foregroundStyle(P.hold)
                } else {
                    Text("仅共享「\(app)」的窗口。").font(T.callout).foregroundStyle(P.ink2)
                }
            } else {
                Text("仅在任务期间共享屏幕，自动排除微信和常用密码管理器。本机文字遮挡可能遗漏敏感信息。").font(T.callout).foregroundStyle(P.ink2)
            }
            Divider()
            HStack(spacing: 12) {
                Button(mode == .screen ? "改为只共享一个应用" : "改为共享整个屏幕") {
                    mode = mode == .screen ? .app : .screen
                }
                .buttonStyle(LinkButton())
                Spacer()
                Button(state.wantsLive ? "取消 Live" : "取消", action: done)
                    .keyboardShortcut(.cancelAction)
                Button(state.wantsLive ? "同意并开启 Live" : "确认共享") {
                    if state.confirmSharing(mode: mode, app: app) { done() }
                }
                .buttonStyle(PrimaryButton())
                .disabled(missingApp)
                .saturation(missingApp ? 0 : 1).opacity(missingApp ? 0.45 : 1)
            }
        }
        .onAppear { refresh() }
    }

    private func refresh() {
        apps = AppState.shareableApps()
        if !apps.contains(app) { app = "" }
    }
}

struct DisclosureView: View {
    @ObservedObject var state: AppState
    var done: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                FreeFallPlusIcon(size: 34)
                Text(state.wantsLive ? "开启 Live 前确认共享" : "确认 FreeFall Plus 的共享范围")
                    .font(T.title).foregroundStyle(P.ink)
            }
            ShareConsent(state: state, done: done)
        }
        .padding(26)
        .frame(width: 520, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(P.surface)
    }
}
