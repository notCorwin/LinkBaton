import AppKit
import LinkBatonCore
import SwiftUI

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let model: AppModel
    private var saving = false
    private var hasPositionedWindow = false

    init(model: AppModel) {
        self.model = model
        let window = NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "\(AppConstants.displayName) 设置"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.identifier = NSUserInterfaceItemIdentifier(AppConstants.settingsWindowIdentifier)
        window.collectionBehavior = [.managed, .primary]
        window.isReleasedWhenClosed = false
        window.contentView = nil
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func showWindow(_ sender: Any?) {
        guard let window else { return }
        let opening = window.contentView == nil
        if opening {
            let view = SettingsView(draft: model.config) { [weak self] draft in
                guard let self else { return .failure(AppError(message: "设置窗口已关闭。")) }
                saving = true
                defer { saving = false }
                return await model.saveConfig(draft)
            } cancel: { [weak window] in
                window?.performClose(nil)
            }
            let host = NSHostingView(rootView: view)
            host.safeAreaRegions = []
            window.contentView = host
            window.setContentSize(host.fittingSize)
            if !hasPositionedWindow {
                window.center()
                hasPositionedWindow = true
            }
        }
        super.showWindow(sender)
        window.deminiaturize(sender)
        window.makeKeyAndOrderFront(sender)
        if opening && !model.config.username.isEmpty { window.makeFirstResponder(nil) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !saving }
    func windowWillClose(_ notification: Notification) { window?.contentView = nil }
}

private struct SettingsView: View {
    @State var draft: AppConfig
    let save: (AppConfig) async -> Result<String, AppError>
    let cancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var activeState
    @FocusState private var focus: Field?
    @State private var showingPassword = false
    @State private var saving = false
    @State private var feedback: Result<String, AppError>?

    private enum Field { case username, password }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            credentials
            Label("密码保存在 macOS 钥匙串中", systemImage: "checkmark.shield")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.leading, 4).padding(.top, 8).padding(.bottom, 18)

            Toggle(isOn: $draft.launchAtLogin) {
                rowLabel("power", "登录 macOS 时自动启动")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .frame(height: 50)
            .settingsGroup()
            .disabled(saving)

            actions
        }
        .padding(EdgeInsets(top: 30, leading: 24, bottom: 22, trailing: 24))
        .frame(width: 444)
        .background {
            LinearGradient(colors: [.blue.opacity(colorScheme == .dark ? 0.14 : 0.075), .clear],
                           startPoint: .topLeading, endPoint: UnitPoint(x: 0.45, y: 0.55))
        }
        .onChange(of: draft) { feedback = nil }
        .onChange(of: activeState) {
            if activeState != .key { showingPassword = false }
        }
        .onAppear { if draft.username.isEmpty { focus = .username } }
    }

    private var header: some View {
        HStack(spacing: 11) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(AppConstants.displayName).font(.system(size: 22, weight: .semibold))
                Text("连接 \(AppConstants.defaultCampusSSID) 时自动登录")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, -5)
        .padding(.bottom, 16)
    }

    private var credentials: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                rowLabel("person", "账号").accessibilityHidden(true)
                TextField("学号或校园网账号", text: $draft.username)
                    .accessibilityLabel("校园网账号")
                    .focused($focus, equals: .username)
                    .onSubmit { focus = .password }
            }
            .frame(height: 47)
            Divider().padding(.leading, 30)
            HStack(spacing: 0) {
                rowLabel("lock", "密码").accessibilityHidden(true)
                Group {
                    if showingPassword {
                        TextField("校园网密码", text: $draft.password)
                            .autocorrectionDisabled()
                            .privacySensitive()
                    } else {
                        SecureField("校园网密码", text: $draft.password)
                    }
                }
                .accessibilityLabel("校园网密码")
                .focused($focus, equals: .password)
                .onSubmit(submit)
                Button {
                    showingPassword.toggle()
                    focus = .password
                } label: {
                    Image(systemName: showingPassword ? "eye.slash" : "eye")
                        .font(.system(size: 15)).frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(showingPassword ? "隐藏密码" : "显示密码")
                .accessibilityLabel(showingPassword ? "隐藏密码" : "显示密码")
                .disabled(draft.password.isEmpty && !showingPassword)
            }
            .frame(height: 47)
        }
        .textFieldStyle(.plain)
        .font(.system(size: 14))
        .settingsGroup()
        .disabled(saving)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            status.font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: cancel) { Text(closeTitle).frame(width: 52) }
                .keyboardShortcut(.cancelAction)
            Button(action: submit) { Text(saving ? "保存中…" : "保存").frame(width: 52) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.large)
        .disabled(saving)
        .padding(.top, 22)
    }

    private func rowLabel(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.blue)
                .frame(width: 19).accessibilityHidden(true)
            Text(title).font(.system(size: 13, weight: .medium))
        }
        .frame(minWidth: 84, alignment: .leading)
    }

    private var closeTitle: String {
        if case .success = feedback { return "完成" }
        return "取消"
    }

    @ViewBuilder private var status: some View {
        switch feedback {
        case .success(let message):
            Label { Text(message) } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case .failure(let error):
            Label { Text(error.message) } icon: {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
        case nil:
            EmptyView()
        }
    }

    private func submit() {
        guard !saving else { return }
        showingPassword = false
        if let message = draft.validationError() {
            focus = draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .username : .password
            feedback = .failure(AppError(message: message))
            return
        }
        focus = nil
        feedback = nil
        saving = true
        Task {
            feedback = await save(draft)
            saving = false
        }
    }
}

private extension View {
    func settingsGroup() -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return padding(.horizontal, 15)
            .background(.background, in: shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.09)))
    }
}
