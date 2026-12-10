import AppKit
import SwiftUI

// The tabbed Settings window opened by "Show macrdp…". A SwiftUI TabView hosted
// in a plain NSWindow (the status-bar item stays AppKit). While the window is
// open the app switches to a .regular activation policy so it behaves like a
// real app (Dock icon + reliable focus + a working Edit menu for the text
// fields); it drops back to .accessory (menu-bar-only) when the window closes.

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let model: SettingsModel
    private let onClose: () -> Void

    init(controller: AppController, onClose: @escaping () -> Void) {
        self.model = SettingsModel(controller: controller)
        self.onClose = onClose
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 580),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "macrdp 设置"
        window.contentViewController = NSHostingController(rootView: SettingsView(model: model))
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    func show() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.isDirty else { return true }
        let a = NSAlert()
        a.messageText = "放弃未保存的更改？"
        a.informativeText = "部分设置尚未应用，确定要关闭窗口并放弃这些更改吗？"
        a.addButton(withTitle: "放弃")
        a.addButton(withTitle: "取消")
        return a.runModal() == .alertFirstButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        onClose()
    }
}

// MARK: - Controller wiring

extension AppController {
    /// Open (or bring forward) the Settings window.
    @objc func showSettings() {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(controller: self) { [weak self] in
                self?.settingsWindowController = nil
            }
        }
        settingsWindowController?.show()
    }

    /// Open the Settings window (if needed) and navigate it to a section — the
    /// action behind the main-menu "Section" items.
    @objc func selectSection(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let s = SettingsSection(rawValue: raw) else { return }
        showSettings()
        settingsWindowController?.model.section = s
    }

    /// A minimal main menu so the standard editing shortcuts (Cmd+C/V/X/Z/A) work
    /// in the window's text fields and Cmd+W/Cmd+Q behave. Set once at launch; it
    /// only shows while the app is .regular (the Settings window open).
    func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 macrdp", action: #selector(showAbout), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 macrdp", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 macrdp 菜单栏", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        // Section menu — the same categories as the sidebar, navigable from the
        // menu bar (⌘1…⌘5). Each item drives SettingsModel.section.
        let sectionItem = NSMenuItem()
        main.addItem(sectionItem)
        let sectionMenu = NSMenu(title: "分类")
        for (i, s) in SettingsSection.allCases.enumerated() {
            let mi = NSMenuItem(
                title: s.title, action: #selector(selectSection(_:)),
                keyEquivalent: i < 9 ? String(i + 1) : "")
            mi.target = self
            mi.representedObject = s.rawValue
            sectionMenu.addItem(mi)
        }
        sectionItem.submenu = sectionMenu

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu

        NSApp.mainMenu = main
    }
}

// MARK: - Sections

/// The settings categories — shown all-at-once in the sidebar AND as a "Section"
/// menu in the main menu bar (each drives `SettingsModel.section`).
enum SettingsSection: String, CaseIterable, Identifiable {
    case status, connection, display, media, advanced
    var id: String { rawValue }
    var title: String {
        switch self {
        case .status: return "状态"
        case .connection: return "连接"
        case .display: return "显示"
        case .media: return "媒体"
        case .advanced: return "高级"
        }
    }
    var icon: String {
        switch self {
        case .status: return "gauge.medium"
        case .connection: return "network"
        case .display: return "display"
        case .media: return "play.rectangle"
        case .advanced: return "gearshape.2"
        }
    }
}

// MARK: - Root view

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    /// Window content height; `--render-screenshots` raises it so a long
    /// section is drawn in full.
    var height: CGFloat = 560

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // All categories visible at once (System-Settings-style sidebar).
                List(SettingsSection.allCases, selection: Binding(
                    get: { model.section },
                    set: { if let s = $0 { model.section = s } })) { section in
                    Label(section.title, systemImage: section.icon).tag(section)
                }
                .listStyle(.sidebar)
                .frame(width: 176)

                Divider()

                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            HStack {
                status
                Spacer()
                Button("还原") { model.revert() }
                    .disabled(!model.isDirty)
                Button("应用") { model.apply() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!model.isDirty)
            }
            .padding(12)
        }
        .frame(width: 660, height: height)
    }

    @ViewBuilder private var detail: some View {
        switch model.section {
        case .status: StatusView(model: model)
        case .connection: ConnectionTab(model: model)
        case .display: DisplayTab(model: model)
        case .media:
            // Video, audio and every redirection, in one scrolling form.
            Form {
                VideoTab(model: model)
                AudioTab(model: model)
                RedirectionTab(model: model)
            }
            .formStyle(.grouped)
        case .advanced:
            Form {
                InputTab(model: model)
                AdvancedTab(model: model)
                PermissionsTab(model: model)
            }
            .formStyle(.grouped)
        }
    }

    @ViewBuilder private var status: some View {
        if model.isDirty {
            Label("有未保存的更改 — 点击“应用”以重启服务使其生效",
                  systemImage: "pencil.circle")
                .font(.callout).foregroundColor(.secondary)
        } else if model.lastAppliedAt != nil {
            Label(model.serverRunning ? "已应用 — 服务已重启" : "已应用（服务未运行）",
                  systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundColor(.secondary)
        } else {
            Text(model.serverRunning ? "服务运行中" : "服务已停止")
                .font(.callout).foregroundColor(.secondary)
        }
    }
}

// MARK: - Tabs

private struct ConnectionTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        Form {
            Section("网络") {
                Toggle("允许来自网络的连接", isOn: Binding(
                    get: { model.allowNetwork },
                    set: { on in
                        if on {
                            let a = NSAlert()
                            a.messageText = "允许来自网络的连接？"
                            a.informativeText = "macrdp 将监听所有网络接口（0.0.0.0），局域网中的其他设备将可以连接。"
                                + "访问仍需要 TLS 加密和你的 macOS 账户密码 — 请仅在受信任的网络中开启。"
                            a.addButton(withTitle: "允许")
                            a.addButton(withTitle: "取消")
                            NSApp.activate(ignoringOtherApps: true)
                            guard a.runModal() == .alertFirstButtonReturn else { return }
                        }
                        model.setAllowNetwork(on)
                    }))
                HStack {
                    Text("监听地址")
                    Spacer()
                    Text(model.bindDisplay).foregroundColor(.secondary)
                }
                Text("关闭 = 仅监听本机回环（127.0.0.1），仅本机可访问。")
                    .font(.caption).foregroundColor(.secondary)
                Toggle("向客户端报告连接质量",
                       isOn: model.boolBinding("NETWORK_AUTODETECT", default: true))
                Text("测量往返延迟（RTT）和带宽（登录时短暂测速，随后定时发送轻量探测包），"
                    + "并报告给支持显示连接质量的客户端（如 mstsc 和 Windows App）。"
                    + "关闭后它们可能会在高速网络下误报“你的网络可能较慢”。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("账户") {
                Button(model.controller.hasKeychainPassword()
                    ? "更改账户密码…" : "设置账户密码…") {
                    model.controller.setPassword()
                }
                Text("密码存储在你的登录钥匙串中；RDP 客户端通过你的 Mac 账户进行身份验证。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("快速配置") {
                Button("套用远程桌面推荐预设") { model.applyRemoteDesktopPreset() }
                Text("在草稿中预设：无头虚拟显示器 + 断开物理屏幕 + H.264 + 应用切换 HUD。"
                    + "请到“显示”和“媒体”分类中确认后点击“应用”。")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct VideoTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section("视频") {
                Toggle("H.264 视频编码（EGFX / AVC420）", isOn: model.boolBinding("ENABLE_H264", default: true))
                Text("以 H.264 视频流传输画面 — 相比传统位图大幅节省带宽，推荐开启。"
                    + "不支持 H.264 解码的客户端会自动回退。")
                    .font(.caption).foregroundColor(.secondary)
                Toggle("NV12 直接采集（低 CPU 占用，实验性）", isOn: model.boolBinding("CAPTURE_NV12"))
                    .disabled(!model.bool("ENABLE_H264", default: true))
                Text("由 ScreenCaptureKit 直接输出 NV12 交给 VideoToolbox 硬件编码，大幅降低 CPU 占用"
                    + "（会自动关闭 ClearCodec 无损文字细化）。仅 H.264 模式下有效。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("码率") {
                Stepper(value: Binding(
                    get: { Int(model.bitrateMbps) ?? 6 },
                    set: { model.setBitrate(String($0)) }), in: 1...50) {
                    Text("码率上限：\(model.bitrateMbps) Mbps")
                }
                .disabled(!model.bool("ENABLE_H264", default: true))
                Toggle("自适应码率（网络拥塞时自动降码率）", isOn: model.boolBinding("ADAPTIVE_BITRATE"))
                    .disabled(!model.bool("ENABLE_H264", default: true))
                Text("上限为最大码率。开启自适应后，遇到网络拥塞（窄带宽/丢包）会自动降低码率，"
                    + "恢复后再逐步回升；链路通畅时维持上限。仅 H.264 有效。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section {
                Toggle("HiDPI 采集（视网膜像素）", isOn: model.boolBinding("HIDPI"))
                Text("以视网膜物理分辨率采集主屏幕 — 画面更清晰，但像素量约增加 4 倍。"
                    + "适合配合 H.264 与高性能客户端；mstsc 在 HiDPI 下可能略感卡顿。")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

private struct AudioTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section("音频") {
                Toggle("AAC 音频压缩", isOn: model.boolBinding("ENABLE_AAC"))
                Text("将转发的音频压缩为 AAC-LC（带宽比 PCM 节省约 11 倍）。"
                    + "不支持 AAC 的客户端会自动回退到 PCM。会增加约 40–50 ms 延迟，默认关闭。")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

private struct DisplayTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        Form {
            Section("虚拟显示器") {
                Toggle("无头虚拟显示器", isOn: model.boolBinding("VIRTUAL_DISPLAY"))
                Text("按下方分辨率创建独立虚拟显示器，而不镜像物理屏幕 — 本地 Mac 屏幕保持空闲可用。")
                    .font(.caption).foregroundColor(.secondary)
                Picker("分辨率", selection: Binding(
                    get: { model.resolution }, set: { model.setResolution($0) })) {
                    ForEach(AppController.resolutions, id: \.2) { w, h, label in
                        Text(label).tag("\(w)x\(h)")
                    }
                }
                .disabled(!model.bool("VIRTUAL_DISPLAY"))
                Toggle("连接时将窗口移至远程会话",
                       isOn: model.boolBinding("RESTORE_WINDOWS_ON_DISCONNECT"))
                    .disabled(!model.bool("VIRTUAL_DISPLAY"))
                Text("连接时自动将 Mac 上的窗口移动到客户端可见的虚拟显示器（无需按 Ctrl+Alt+G）；"
                    + "断开连接后自动移回 Mac 物理屏幕。")
                    .font(.caption).foregroundColor(.secondary)
                Toggle("连接时将远程显示器设为主显示器",
                       isOn: model.boolBinding("MAIN_DISPLAY_WHILE_CONNECTED"))
                    .disabled(!model.bool("VIRTUAL_DISPLAY") || model.primaryMode != "none")
                Text("程序坞、菜单栏和新打开的窗口都会显示在远程会话中；Mac 物理屏幕保持点亮作为副屏，"
                    + "最后一个客户端断开后自动恢复为主屏并移回窗口。")
                    .font(.caption).foregroundColor(.secondary)
                Toggle("使用客户端的全部显示器（实验性）",
                       isOn: model.boolBinding("MULTI_MONITOR"))
                    .disabled(!model.multiMonitorAllowed)
                Text(model.multiMonitorAllowed
                    ? "当客户端启用多显示器模式（mstsc“将所有监视器用于远程会话”、Windows App 多显示器）时，"
                        + "会为每个本地屏幕创建对应的远程虚拟显示器。多屏会话按 1x 运行；开启 HiDPI 虚拟屏时，"
                        + "单屏 Retina 客户端仍会获得 2x 桌面。"
                    : "需要先开启“无头虚拟显示器”并选择下方的“保持本地屏幕点亮”。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("主屏幕行为（连接期间）") {
                Picker("物理屏幕", selection: Binding(
                    get: { model.primaryMode }, set: { model.setPrimaryMode($0) })) {
                    Text("保持本地屏幕点亮").tag("none")
                    Text("断开物理屏 — 将应用移至远程").tag("detach")
                    Text("黑屏遮挡 — 应用留在 Mac（可锁屏）").tag("shield")
                    Text("黑屏独占 — 应用留在 Mac（无法锁屏）").tag("capture")
                }
                .pickerStyle(.radioGroup)
                Text("选择断开/黑屏会自动开启虚拟显示器。“黑屏独占（无法锁屏）”使用显示独占采集，生效期间 Mac 无法锁屏；"
                    + "“黑屏遮挡（可锁屏）”用黑色遮罩覆盖物理屏幕，仍可正常锁屏。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("离开时自动锁定（实验性）") {
                let headless = model.primaryMode != "none"
                Toggle("最后一个客户端断开时锁定 Mac",
                       isOn: model.boolBinding("LOCK_ON_DISCONNECT"))
                    .disabled(!headless)
                Toggle("客户端重新连接时自动解锁",
                       isOn: model.boolBinding("AUTO_UNLOCK"))
                    .disabled(!headless)
                if !headless {
                    Text("需要先启用上方的断开或黑屏模式之一。")
                        .font(.caption).foregroundColor(.secondary)
                } else if model.bool("LOCK_ON_DISCONNECT") && !model.bool("AUTO_UNLOCK") {
                    Text("未开启自动解锁时，锁屏后需要到 Mac 面前手动解锁 — 纯远程的无头 Mac 一旦锁屏将无法再连接。")
                        .font(.caption).foregroundColor(.orange)
                }
                Text("断开约 25 秒后启动屏幕保护程序；仅当“锁定屏幕”设置中将“屏幕保护程序开始后要求输入密码”"
                    + "设为“立即”时才是真正锁屏。自动解锁会在锁屏界面自动输入账户密码 — 解锁状态下，"
                    + "Mac 旁边的任何人都能看到你的桌面。")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct InputTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section("键盘") {
                Picker("键盘布局", selection: model.stringBinding("KEYBOARD_LAYOUT", default: "")) {
                    ForEach(AppController.keyboardLayouts, id: \.0) { spec, label in
                        Text(label).tag(spec)
                    }
                }
                Text("默认自动从客户端检测。选择一个布局可强制指定；不会改动 Mac 本身的输入源。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("Windows 快捷键") {
                Toggle("将 Ctrl 重映射为 Cmd（复制/粘贴等）", isOn: model.boolBinding("MAP_CTRL_TO_CMD"))
                if model.bool("MAP_CTRL_TO_CMD") {
                    ExcludeAppsView(model: model)
                }
            }
            Section("鼠标") {
                Toggle("反转滚轮方向", isOn: model.boolBinding("REVERSE_SCROLL"))
                Text("当 Mac 开启自然滚动且远程滚轮方向相反时可开启此项。")
                    .font(.caption).foregroundColor(.secondary)
                Picker("鼠标指针缩放", selection: Binding(
                    get: { model.cursorScale },
                    set: { model.setCursorScale($0) })) {
                    ForEach(SettingsModel.cursorScalePresets, id: \.0) { tag, label in
                        Text(label).tag(tag)
                    }
                    if !SettingsModel.cursorScalePresets.contains(where: { $0.0 == model.cursorScale }) {
                        Text("\(model.cursorScale)×（自定义）").tag(model.cursorScale)
                    }
                }
                Text("当客户端在自定义分辨率下放大桌面画面却按 1:1 物理像素绘制指针导致指针过小时，可按客户端屏幕缩放倍率调大（如 1.5× 或 2.0×）。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("应用切换") {
                Toggle("Option+Tab 切换应用", isOn: model.boolBinding("ALT_TAB_SWITCH"))
                Toggle("Option+Q 退出应用", isOn: model.boolBinding("ALT_Q_QUIT"))
                Toggle("应用切换 HUD 浮层", isOn: model.boolBinding("APP_SWITCHER_HUD"))
                Toggle("Cmd+Tab 时取消窗口最小化", isOn: model.boolBinding("UNMINIMIZE"))
            }
        }
    }
}

private struct ExcludeAppsView: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        let custom = model.excludeList().filter { bundle in
            !AppController.remapExcludeApps.contains { $0.0 == bundle }
        }
        Text("在以下应用中保持 Ctrl 不重映射（例如带内置终端的编辑器，以确保 Ctrl+C 仍为 SIGINT 中断）。"
            + "独立终端应用会自动排除。")
            .font(.caption).foregroundColor(.secondary)
        ForEach(AppController.remapExcludeApps, id: \.0) { bundle, label in
            Toggle(label, isOn: Binding(
                get: { model.isExcluded(bundle) },
                set: { model.toggleExclude(bundle, $0) }))
        }
        ForEach(custom, id: \.self) { bundle in
            Toggle(bundle, isOn: Binding(
                get: { model.isExcluded(bundle) },
                set: { model.toggleExclude(bundle, $0) }))
        }
        HStack {
            Button("添加应用…") { model.addExcludeApp() }
            if !model.excludeList().isEmpty {
                Button("清空列表") { model.setExcludeList([]) }
            }
        }
    }
}

private struct RedirectionTab: View {
    @ObservedObject var model: SettingsModel
    /// Bumped after an install/remove so the driver status is re-read.
    @State private var micRefresh = 0
    @State private var scardRefresh = 0
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Text("连接的客户端也必须同时勾选启用相应的重定向选项。")
                .font(.caption).foregroundColor(.secondary)
            Section("驱动器") {
                Toggle("驱动器重定向", isOn: model.boolBinding("ENABLE_DRIVE_REDIRECTION"))
                Text("将客户端的本地磁盘以可读写卷宗挂载到 Mac 上。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("智能卡") {
                let status: AppController.SmartcardHandlerStatus = {
                    _ = scardRefresh
                    return model.controller.smartcardHandlerStatus()
                }()
                Toggle("智能卡重定向", isOn: model.boolBinding("ENABLE_SMARTCARD_REDIRECTION"))
                Button(status == .updateRequired ? "更新智能卡处理程序…"
                           : "安装智能卡处理程序…") {
                    model.controller.installSmartcardHandler()
                    scardRefresh += 1
                }
                if status == .updateRequired {
                    Text("处理程序状态：已安装，但版本过旧，无法与当前 macrdp 通信 — 更新后智能卡才能正常工作")
                        .font(.caption)
                } else if status == .installed {
                    Text("处理程序状态：已安装").font(.caption)
                }
                Text("处理程序只需安装一次（需要管理员权限及一个 USB 触发设备）。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("摄像头") {
                Toggle("摄像头重定向", isOn: model.boolBinding("ENABLE_CAMERA_REDIRECTION"))
                Button("启用 macrdp 摄像头…") { model.controller.enableCameraRedirection() }
                Text("将客户端摄像头呈现为“macrdp Camera”，可供 Photo Booth / Zoom / "
                    + "FaceTime 使用。系统扩展只需启用一次。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("麦克风") {
                let status: AppController.MicDriverStatus = {
                    _ = micRefresh
                    return model.controller.micDriverStatus()
                }()
                Toggle("麦克风重定向", isOn: model.boolBinding("ENABLE_MICROPHONE_REDIRECTION"))
                HStack {
                    Button(status == .updateAvailable ? "更新 macrdp 麦克风驱动…"
                               : "安装 macrdp 麦克风驱动…") {
                        model.controller.installMicDriver()
                        micRefresh += 1
                    }
                    .disabled(status == .installed)
                    if status != .notInstalled {
                        Button("卸载…") {
                            model.controller.removeMicDriver()
                            micRefresh += 1
                        }
                    }
                }
                Text(status == .notInstalled ? "驱动状态：未安装"
                        : status == .updateAvailable ? "驱动状态：已安装 — 当前 macrdp 内置了更新版本"
                        : "驱动状态：已安装")
                    .font(.caption)
                Text("将客户端麦克风呈现为“macrdp Microphone”，可供 Zoom / FaceTime / "
                    + "QuickTime 使用。驱动只需安装一次（需管理员权限，会重启 Core Audio 导致声音短暂中断）。"
                    + "本机上的其他账户也可收听实时音频流。")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

private struct AdvancedTab: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section("UDP 多传输通道") {
                Toggle("启用 UDP 多传输（Multitransport）", isOn: model.boolBinding("ENABLE_UDP_MULTITRANSPORT"))
                Toggle("将视频迁移到 UDP 传输（实验性，仅限稳定链路）", isOn: model.boolBinding("UDP_MIGRATE_EGFX"))
                    .disabled(!model.bool("ENABLE_UDP_MULTITRANSPORT"))
                Text("在低延迟、无丢包的网络上，将视频切到可靠 UDP 隧道有助于提升体验。"
                    + "若发生丢包，画面可能会停顿数秒直到切回 TCP。会自动开启 H.264。高延迟链路不会启用 UDP。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("诊断") {
                Toggle("实时统计端点", isOn: model.boolBinding("STATS_ENDPOINT"))
                Text("允许“状态”页显示实时视频码率、链路 RTT 和帧率。"
                    + "仅当前用户私有的本地 Unix Socket 只读访问，不写磁盘。点击“应用”后生效。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("本地中继") {
                Toggle("接受来自本地中继的连接", isOn: model.boolBinding("RELAY_SOCKET"))
                Text("适用于本机运行的隧道或反向代理：通过私有 Unix Socket 转发连接并传递客户端真实地址，"
                    + "使登录限制和审计日志能够识别实际来源。仅当前账户可访问该 Socket。点击“应用”后生效。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("附加启动参数") {
                TextField("附加参数", text: model.stringBinding("EXTRA_FLAGS"), prompt: Text("例如：--fps 30"))
                Text("原样传递给服务端，用于设置上方未涵盖的命令行参数。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section {
                Button("直接编辑 config.env…") { model.controller.editConfig() }
                Button("打开日志") { model.controller.openLogs() }
            }
        }
    }
}

private struct PermissionsTab: View {
    @ObservedObject var model: SettingsModel
    @State private var screen: Bool?
    @State private var accessibility: Bool?

    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section("系统权限") {
                permRow("屏幕录制", granted: screen) { model.controller.openScreenRecording() }
                permRow("辅助功能", granted: accessibility) { model.controller.openAccessibility() }
                Button("刷新状态") { refresh() }
                Text("macrdp 需要这两项权限（在系统设置中勾选 macrdp.app）。"
                    + "点击“刷新状态”可实时检测当前授权状态。")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        let ps = model.controller.permissionStatus()
        screen = ps.screen
        accessibility = ps.accessibility
    }

    @ViewBuilder private func permRow(_ name: String, granted: Bool?, open: @escaping () -> Void) -> some View {
        HStack {
            Text(name)
            Spacer()
            switch granted {
            case .some(true):
                Label("已授权", systemImage: "checkmark.circle.fill").foregroundColor(.green)
            case .some(false):
                Label("未授权", systemImage: "xmark.circle.fill").foregroundColor(.red)
            case .none:
                Label("未知 — 请前往系统设置确认", systemImage: "questionmark.circle").foregroundColor(.secondary)
            }
            Spacer()
            Button("打开系统设置…", action: open)
        }
    }
}

// MARK: - Status (live, read-only)

/// Process-level stats sampled from `ps` (no server change needed).
struct ServerStats {
    let running: Bool
    let pid: Int
    let uptime: String
    let rssMB: Double
    let cpu: Double
    let memPct: Double
    static let stopped = ServerStats(running: false, pid: 0, uptime: "", rssMB: 0, cpu: 0, memPct: 0)
}

/// The currently-connected RDP client, from `lsof` (established TCP on the RDP
/// port) + the server log's fingerprint line.
struct ConnectionInfo {
    let connected: Bool
    let ip: String?
    let name: String?
    let build: String?
    static let none = ConnectionInfo(connected: false, ip: nil, name: nil, build: nil)
}

/// Live H.264 telemetry from the server's opt-in stats endpoint.
struct LiveStats {
    let bitrateBps: Int
    let ceilingBps: Int
    let rttMs: Int
    let queueMs: Int
    let fps: Int
    let frames: Int
    let adaptive: Bool
}

private struct StatusView: View {
    @ObservedObject var model: SettingsModel
    @State private var stats: ServerStats = .stopped
    @State private var conn: ConnectionInfo = .none
    @State private var live: LiveStats?
    // Only ticks while this pane is on screen (subscription cancels on disappear).
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section("服务") {
                HStack {
                    Text("状态")
                    Spacer()
                    Text(stats.running ? "运行中（PID \(stats.pid)）" : "已停止")
                        .foregroundColor(.secondary).textSelection(.enabled)
                    if stats.running {
                        Button("重启") { act { $0.restart() } }
                        Button("停止") { act { $0.stop() } }
                    } else {
                        Button("启动") { act { $0.start() } }
                    }
                }
                if stats.running {
                    row("运行时长", stats.uptime.isEmpty ? "—" : stats.uptime)
                    row("内存", String(format: "%.0f MB（占总内存 %.1f%%）", stats.rssMB, stats.memPct))
                    row("CPU", String(format: "%.1f%%", stats.cpu))
                }
            }
            Section("当前连接") {
                if conn.connected {
                    row("客户端", conn.name ?? "已连接")
                    if let ip = conn.ip { row("地址", ip) }
                    if let b = conn.build { row("客户端版本号", b) }
                } else {
                    Text(stats.running ? "当前无客户端连接。" : "服务未运行。")
                        .foregroundColor(.secondary)
                }
            }
            if conn.connected {
                Section("视频（H.264）") {
                    if let l = live {
                        row("实时码率", bitrateText(l))
                        row("帧率", "\(l.fps) fps")
                        if l.rttMs > 0 { row("链路延迟（RTT）", "\(l.rttMs) ms") }
                        if l.adaptive { row("排队延迟", "\(l.queueMs) ms") }
                        row("已发送帧数", "\(l.frames)")
                    } else {
                        Text("在“高级”页开启“实时统计端点”（并点击“应用”）后，此处将显示实时码率、"
                            + "链路 RTT 和帧率（仅 H.264 模式下显示）。")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onReceive(tick) { _ in refresh() }
    }

    /// Runs a menu action (start/stop/restart) and refreshes once the server
    /// has had a moment to change state.
    private func act(_ action: (AppController) -> Void) {
        action(model.controller)
        model.objectWillChange.send()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { refresh() }
    }

    private func refresh() {
        // Gather off the main thread — serverStats/currentConnection/liveStats each
        // shell out (launchctl/ps/lsof/nc); doing that on the main thread every 2 s
        // would jank the UI. Publish the results back on main.
        let controller = model.controller
        DispatchQueue.global(qos: .utility).async {
            let s = controller.serverStats()
            let c = controller.currentConnection()
            let l = c.connected ? controller.liveStats() : nil
            DispatchQueue.main.async {
                stats = s
                conn = c
                live = l
            }
        }
    }

    private func bitrateText(_ l: LiveStats) -> String {
        let mbps = Double(l.bitrateBps) / 1_000_000
        if l.adaptive, l.ceilingBps > 0 {
            return String(format: "%.1f Mbps（上限 %.0f）", mbps, Double(l.ceilingBps) / 1_000_000)
        }
        return String(format: "%.1f Mbps", mbps)
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
            Spacer()
            Text(value).foregroundColor(.secondary).textSelection(.enabled)
        }
    }
}

// MARK: - Stats gathering + About (controller-side, no server change)

/// Pull `client_name=…` / `client_build=…` style values out of a log line.
private func logCapture(_ line: String, _ pattern: String) -> String? {
    guard let r = line.range(of: pattern, options: .regularExpression) else { return nil }
    let m = String(line[r])
    if let eq = m.firstIndex(of: "=") { return String(m[m.index(after: eq)...]) }
    return m
}

extension AppController {
    /// Live RSS / CPU / uptime of the server process (via `ps`).
    func serverStats() -> ServerStats {
        guard let pid = agentState().pid else { return .stopped }
        let out = run("/bin/ps", ["-o", "rss=,%cpu=,etime=,%mem=", "-p", String(pid)])
        let f = out.stdout.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
        guard f.count >= 4 else {
            return ServerStats(running: true, pid: pid, uptime: "—", rssMB: 0, cpu: 0, memPct: 0)
        }
        return ServerStats(
            running: true, pid: pid, uptime: f[2],
            rssMB: (Double(f[0]) ?? 0) / 1024, cpu: Double(f[1]) ?? 0, memPct: Double(f[3]) ?? 0)
    }

    /// The connected RDP client, if any (established TCP on the RDP port via
    /// `lsof`, with client name/build best-effort from the server log).
    func currentConnection() -> ConnectionInfo {
        guard let pid = agentState().pid else { return .none }
        let port = (readConfig()["BIND"] ?? "127.0.0.1:3390").split(separator: ":").last.map(String.init) ?? "3390"
        let out = run("/usr/sbin/lsof", ["-nP", "-p", String(pid), "-iTCP", "-sTCP:ESTABLISHED"])
        var ip: String?
        for raw in out.stdout.split(separator: "\n") {
            let line = String(raw)
            guard let arrow = line.range(of: "->") else { continue }
            // The RDP client connection is the one whose LOCAL endpoint is the RDP
            // port (loopback helper channels have other local ports).
            guard line[..<arrow.lowerBound].hasSuffix(":\(port)") else { continue }
            let host = line[arrow.upperBound...].split(separator: ":").first.map(String.init)
            if let h = host, h != "127.0.0.1", h != "::1", !h.isEmpty { ip = h; break }
        }
        guard let clientIP = ip else { return .none }
        var name: String?
        var build: String?
        for line in logTail() where line.contains("client fingerprint client_name=") {
            name = logCapture(line, #"client_name=(\S+)"#)   // later lines win
            build = logCapture(line, #"client_build=(\d+)"#)
        }
        return ConnectionInfo(connected: true, ip: clientIP, name: name, build: build)
    }

    /// Live H.264 telemetry from the server's opt-in stats endpoint (nil if it
    /// isn't enabled / not reachable): a Unix socket next to config.env that
    /// only this user can connect to. `nc -U` reads the single JSON line the
    /// server writes on connect; `-w 1` caps it if nothing is listening. Run
    /// directly, not through a shell, so the path is never interpolated.
    func liveStats() -> LiveStats? {
        let socket = configURL.deletingLastPathComponent().appendingPathComponent("stats.sock").path
        let out = run("/usr/bin/nc", ["-U", "-w", "1", socket])
        guard let data = out.stdout.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func int(_ k: String) -> Int { (o[k] as? NSNumber)?.intValue ?? 0 }
        func bool(_ k: String) -> Bool { (o[k] as? NSNumber)?.boolValue ?? false }
        return LiveStats(
            bitrateBps: int("bitrate_bps"), ceilingBps: int("ceiling_bps"),
            rttMs: int("rtt_ms"), queueMs: int("queue_delay_ms"),
            fps: int("fps"), frames: int("frames_sent"), adaptive: bool("adaptive"))
    }

    /// The standard macOS About panel, populated with the app version + a short
    /// description + the live server status.
    @objc func showAbout() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let st = agentState()
        let statusLine: String
        if let pid = st.pid { statusLine = "服务状态：运行中（PID \(pid)）" }
        else if st.loaded { statusLine = "服务状态：已安装，已停止" }
        else { statusLine = "服务状态：未安装" }
        let body = "macOS 原生 RDP 远程桌面服务端。\n\n"
            + "RDP 客户端可通过 TLS 加密连接到你的 Mac，获取桌面画面与键盘、鼠标、剪贴板和音频支持 — "
            + "并可选启用 H.264 视频编码、无头虚拟显示器以及驱动器 / 智能卡 / 摄像头 / USB 重定向。\n\n"
            + statusLine
        let opts: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "macrdp",
            .applicationVersion: version,
            .credits: NSAttributedString(
                string: body,
                attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor]),
        ]
        NSApp.orderFrontStandardAboutPanel(options: opts)
    }
}
