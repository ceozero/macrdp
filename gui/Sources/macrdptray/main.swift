import AppKit
import ApplicationServices
import CoreGraphics
import OpenDirectory
import UniformTypeIdentifiers

// macrdp Controller: a menu-bar app that controls the macrdp LaunchAgent
// (label com.clintcan.macrdp, installed by packaging/install-launchagent.sh)
// and toggles flags in config.env. It is a *controller* — quitting it leaves
// the server running under launchd. It needs no TCC grants of its own (it only
// runs `launchctl`, opens URLs, and edits files in the user's own Library);
// the Screen Recording / Accessibility grants belong to the macrdp binary.

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    // Lazy so the controller can be instantiated for the headless --install-agent
    // path without touching the status bar (which needs a GUI app context).
    lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    /// The server's LaunchAgent label, derived from this bundle's own id (stripping
    /// any legacy ".controller" suffix if ever run from an older separate bundle) —
    /// so whatever BUNDLE_PREFIX the app was built with, it drives the matching
    /// agent. Falls back to the default prefix for unbundled `swift run`.
    let label: String = {
        if let bid = Bundle.main.bundleIdentifier, !bid.isEmpty {
            if bid.hasSuffix(".controller") {
                return String(bid.dropLast(".controller".count))
            }
            return bid
        }
        return "com.clintcan.macrdp"
    }()

    var uid: String { String(getuid()) }
    var domain: String { "gui/\(uid)" }
    var service: String { "gui/\(uid)/\(label)" }

    var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    var configURL: URL { home.appendingPathComponent("Library/Application Support/macrdp/config.env") }
    /// Written by the server when it can't start for want of a valid password
    /// (#266): line 1 is "wrong-password" or "no-password". The server waits
    /// instead of exiting, so this, not the log, is how the menu knows.
    var authStatusURL: URL { home.appendingPathComponent("Library/Application Support/macrdp/auth-status") }
    var logURL: URL { home.appendingPathComponent("Library/Logs/macrdp.log") }
    // The server owns + rotates macrdp.log itself; stderr (panics, pre-logging
    // startup errors) goes to a small separate file.
    var errLogURL: URL { home.appendingPathComponent("Library/Logs/macrdp.err.log") }
    var plistURL: URL { home.appendingPathComponent("Library/LaunchAgents/\(label).plist") }

    var timer: Timer?

    /// The tabbed Settings window (SettingsWindow.swift); nil while closed.
    var settingsWindowController: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory) // menu-bar only, no Dock icon
        installMainMenu() // so the Settings window's text fields get edit shortcuts
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "macrdp")
            button.image?.isTemplate = true
        }
        let menu = NSMenu()
        menu.delegate = self          // menuNeedsUpdate rebuilds on every open
        statusItem.menu = menu
        rebuildMenu()
        refreshGlyph()
        timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshGlyph()
        }
        // Bring an installed agent's plist up to date (e.g. add ProcessType).
        // No reload: that would end a connected session. launchd reads the new
        // plist at the next login, or at the next Start/Restart.
        if FileManager.default.fileExists(atPath: plistURL.path),
           let serverApp = locateServerApp() {
            installLaunchAgent(serverApp: serverApp)
        }
                // After the status item is up, so the welcome's "Show Menu" can open it.
        DispatchQueue.main.async { [weak self] in
            self?.showFirstLaunchWelcomeIfNeeded()
            self?.offerSmartcardHandlerUpdateIfNeeded()
        }
    }

    // MARK: - Agent state

    /// (loaded, pid). loaded=false means the agent isn't bootstrapped at all;
    /// pid=nil while loaded means installed but not currently running.
    func agentState() -> (loaded: Bool, pid: Int?) {
        let out = run("/bin/launchctl", ["print", service])
        guard out.code == 0 else { return (false, nil) }
        if let r = out.stdout.range(of: #"pid = (\d+)"#, options: .regularExpression) {
            let pid = out.stdout[r].split(separator: "=").last
                .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            return (true, pid)
        }
        return (true, nil)
    }

    func refreshGlyph() {
        let st = agentState()
        let running = st.pid != nil
        // Dim the menu-bar icon when the server isn't running so state is
        // glanceable without opening the menu.
        let blocked = running && authStatus() != nil
        statusItem.button?.alphaValue = running && !blocked ? 1.0 : 0.4
        statusItem.button?.toolTip = blocked
            ? "macrdp：等待有效密码"
            : running
            ? "macrdp：运行中（PID \(st.pid!)）"
            : (st.loaded ? "macrdp：已停止" : "macrdp：未安装")
    }

    // MARK: - Server status (parsed from the log)

    /// Last ~32 KB of the server log split into lines (oldest first).
    func logTail() -> [String] {
        guard let h = try? FileHandle(forReadingFrom: logURL) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let window: UInt64 = 32 * 1024
        try? h.seek(toOffset: size > window ? size - window : 0)
        let data = (try? h.readToEnd()) ?? Data()
        return (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// Live TCC grant state for this unified `macrdp.app` bundle.
    /// Spawns a fresh `--check-permissions` child of ourselves so per-process
    /// TCC caches (especially `CGPreflightScreenCaptureAccess`) reflect toggles
    /// made in System Settings immediately without restarting the app or server.
    /// Falls back to parsing `macrdp.log` when running unbundled (e.g. `swift run`).
    func permissionStatus() -> (screen: Bool?, accessibility: Bool?) {
        if Bundle.main.bundleIdentifier != nil,
           let exe = Bundle.main.executableURL?.path {
            let out = run(exe, ["--check-permissions"])
            if out.code == 0 {
                var screen: Bool?
                var ax: Bool?
                for line in out.stdout.split(separator: "\n") {
                    if line == "screen=1" { screen = true }
                    else if line == "screen=0" { screen = false }
                    else if line == "accessibility=1" { ax = true }
                    else if line == "accessibility=0" { ax = false }
                }
                if screen != nil || ax != nil {
                    return (screen, ax)
                }
            }
        }
        var screen: Bool?
        var ax: Bool?
        for line in logTail() { // later lines win → most recent startup
            if line.contains("Screen Recording permission already granted") { screen = true } else if line
                .contains("Screen Recording permission NOT granted") { screen = false }
            if line.contains("Accessibility permission already granted") { ax = true } else if line
                .contains("Accessibility permission NOT granted") { ax = false }
        }
        return (screen, ax)
    }

    /// Why the server is waiting for a password, from its auth-status file
    /// (nil when it isn't). Only meaningful while the server is running.
    func authStatus() -> String? {
        guard let text = try? String(contentsOf: authStatusURL, encoding: .utf8) else { return nil }
        switch text.split(separator: "\n").first.map(String.init) {
        case "wrong-password": return "钥匙串中的密码不正确"
        case "no-password": return "钥匙串中未保存密码"
        default: return nil
        }
    }

    /// Most recent error worth surfacing (auth failure / port in use / panic).
    func lastServerError() -> String? {
        for raw in logTail().reversed() {
            let line = raw.replacingOccurrences(
                of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
            if line.contains("authentication failed") { return "登录验证失败 — 请检查账户密码" }
            if line.contains("Address already in use") { return "端口已被占用 — 已有其他服务监听 :3390" }
            if line.contains("panicked") { return "服务异常崩溃 — 请打开日志查看" }
        }
        return nil
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu() }

    func rebuildMenu() {
        guard let menu = statusItem.menu else { return }
        menu.removeAllItems()

        let st = agentState()
        let header: String
        if !st.loaded { header = "macrdp — 未安装" }
        else if st.pid != nil, authStatus() != nil { header = "macrdp — 等待有效密码" }
        else if let pid = st.pid { header = "macrdp — 运行中（PID \(pid)）" }
        else { header = "macrdp — 已停止" }
        let h = NSMenuItem(title: header, action: nil, keyEquivalent: "")
        h.isEnabled = false
        menu.addItem(h)
        // Surface a server error (auth/port/crash) right under the header so a
        // silent crash-loop isn't invisible.
        if st.pid == nil, let err = lastServerError() {
            let e = NSMenuItem(title: "⚠️ \(err)", action: nil, keyEquivalent: "")
            e.isEnabled = false
            menu.addItem(e)
        }
        if st.pid != nil, let why = authStatus() {
            let e = NSMenuItem(title: "⚠️ \(why)", action: nil, keyEquivalent: "")
            e.isEnabled = false
            menu.addItem(e)
            menu.addItem(item("重新输入密码…", #selector(fixPassword)))
        }
        menu.addItem(.separator())

        // Show the tabbed Settings window (where all the config options now live).
        menu.addItem(item("打开 macrdp 设置…", #selector(showSettings)))
        menu.addItem(.separator())

        let running = st.pid != nil
        if running {
            menu.addItem(item("停止服务", #selector(stop)))
            menu.addItem(item("重启服务", #selector(restart)))
        } else {
            // Start self-installs the LaunchAgent + onboards the password on
            // first run, so it's always actionable (no Terminal step needed).
            menu.addItem(item(st.loaded ? "启动服务" : "启动（首次运行将自动配置）", #selector(start)))
        }
        menu.addItem(.separator())
        menu.addItem(item("退出菜单栏", #selector(quit)))
    }

    func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    // MARK: - Actions

    @objc func start() {
        // Self-install on first run: locate the server app, onboard the Keychain
        // password, write + register the LaunchAgent — no Terminal step needed.
        guard let serverApp = locateServerApp() else {
            alert(style: .warning, "未找到 macrdp 服务端",
                  "请将 macrdp.app 放入 /Applications（或 ~/Applications），然后再点击启动。")
            return
        }
        if !hasKeychainPassword() {
            guard promptAndStorePassword() else { return } // user cancelled
        }
        ensureConfigExists()
        let firstInstall = !FileManager.default.fileExists(atPath: plistURL.path)
        // An older plist (e.g. one without ProcessType) is brought up to date
        // here, where the user asked for a (re)start anyway. The launch-time
        // rewrite (applicationDidFinishLaunching) leaves launchd on its loaded
        // copy, so reload too when the loaded agent still runs as a daemon.
        let changed = installLaunchAgent(serverApp: serverApp)
        if !firstInstall && (changed || loadedAsDaemon()) {
            reloadAgent()
        }
        ensureLoaded()
        _ = run("/bin/launchctl", ["kickstart", "-k", service])
        refreshGlyph()
        if firstInstall { remindPermissions() }
    }

    @objc func stop() {
        _ = run("/bin/launchctl", ["bootout", service])
        refreshGlyph()
    }

    @objc func restart() { start() }

    func ensureLoaded() {
        guard !agentState().loaded, FileManager.default.fileExists(atPath: plistURL.path) else { return }
        // `launchctl bootstrap` intermittently fails with EIO ("Bootstrap
        // failed: 5: Input/output error") right after a bootout; retry a few
        // times until the service registers.
        for _ in 0..<5 {
            _ = run("/bin/launchctl", ["bootstrap", domain, plistURL.path])
            if agentState().loaded { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        _ = run("/bin/launchctl", ["enable", service])
    }

    // MARK: - Headless entry (scripted/MDM deploy + testing)

    /// Runs the install logic without the GUI. `--print-paths` is side-effect
    /// free; `--install-agent` locates the server, writes + loads the agent
    /// (assumes the Keychain password is set separately for unattended deploys).
    func runHeadless(_ args: [String]) -> Int32 {
        if args.contains("--print-paths") {
            print("label:      \(label)")
            print("bind:       \(readConfig()["BIND"] ?? "127.0.0.1:3390")")
            print("server app: \(locateServerApp()?.path ?? "NOT FOUND")")
            print("plist:      \(plistURL.path)")
            print("config:     \(configURL.path)")
            print("log:        \(logURL.path)")
            print("password:   \(hasKeychainPassword() ? "set" : "MISSING")")
            return 0
        }
        guard let serverApp = locateServerApp() else {
            FileHandle.standardError.write(Data(
                "error: macrdp server binary not found inside this bundle or in /Applications/macrdp.app\n".utf8))
            return 1
        }
        ensureConfigExists()
        if installLaunchAgent(serverApp: serverApp) || loadedAsDaemon() { reloadAgent() }
        ensureLoaded()
        _ = run("/bin/launchctl", ["kickstart", "-k", service])
        print("installed: \(plistURL.path) -> \(serverApp.path)")
        if !hasKeychainPassword() {
            print("note: Keychain password not set — store it with:")
            print("  security add-generic-password -U -s macrdp -a \(NSUserName()) -w '<password>'")
        }
        return 0
    }

    // MARK: - Self-install

    /// Locate the app bundle containing `Contents/MacOS/macrdp`: this bundle
    /// itself first (unified `macrdp.app`), then a sibling `macrdp.app` or the
    /// standard install locations (for unbundled `swift run` during development).
    func locateServerApp() -> URL? {
        let candidates = [
            Bundle.main.bundleURL,
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("macrdp.app"),
            URL(fileURLWithPath: "/Applications/macrdp.app"),
            home.appendingPathComponent("Applications/macrdp.app"),
        ]
        let fm = FileManager.default
        return candidates.first {
            fm.fileExists(atPath: $0.appendingPathComponent("Contents/MacOS/macrdp").path)
        }
    }

    /// Write the LaunchAgent plist pointing at the located server's SIGNED
    /// binary, run directly with `--config` (the binary reads config.env
    /// itself). Mirrors packaging/install-launchagent.sh, in-process. Launching
    /// the signed Mach-O — not an unsigned wrapper script — gives macOS
    /// Background Task Management a stable identity to approve once.
    ///
    /// Writes only when the plist on disk differs, and returns whether it did.
    /// launchd keeps using the copy it loaded until the agent is loaded again,
    /// so a caller that wants the change now must reload (`reloadAgent`).
    @discardableResult
    func installLaunchAgent(serverApp: URL) -> Bool {
        let bin = serverApp.appendingPathComponent("Contents/MacOS/macrdp").path
        let old = NSDictionary(contentsOf: plistURL)
        // Keep the environment of an installed plist (a debug RUST_LOG, a
        // MACRDP_* tunable): rewriting an older plist must not reset it.
        let env = old?["EnvironmentVariables"] as? [String: String] ?? ["RUST_LOG": "info"]
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [bin, "--config", configURL.path],
            "RunAtLoad": true,
            "KeepAlive": true,
            // Without a ProcessType, launchd starts the agent as a background
            // daemon (`launchctl print` shows `spawn type = daemon`), whose
            // threads macOS caps below the QoS macrdp asks for and whose timers
            // it coalesces. Interactive: the agent is what the remote user is
            // looking at, like an app.
            "ProcessType": "Interactive",
            // No StandardOutPath: the server writes + rotates macrdp.log itself
            // (a second writer would corrupt it / strand launchd on a rotated
            // inode). StandardErrorPath keeps panics + pre-logging stderr.
            "StandardErrorPath": errLogURL.path,
            "EnvironmentVariables": env,
        ]
        if let old, old.isEqual(to: dict) {
            return false
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: plistURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict,
                                                             format: .xml, options: 0),
              (try? data.write(to: plistURL)) != nil else { return false }
        return true
    }

    /// Whether launchd has the agent loaded from a plist without
    /// `ProcessType` = `Interactive` (`spawn type = daemon`).
    func loadedAsDaemon() -> Bool {
        let out = run("/bin/launchctl", ["print", service])
        return out.code == 0 && out.stdout.contains("spawn type = daemon")
    }

    /// Load the agent again so launchd reads the plist on disk; a kickstart
    /// would restart it with the copy it already has.
    func reloadAgent() {
        if agentState().loaded { _ = run("/bin/launchctl", ["bootout", service]) }
        ensureLoaded()
    }

    // MARK: - Keychain password onboarding

    /// The server (run headless by launchd) reads its account password from the
    /// Keychain via the `security` CLI, so we write it the same way — keeping the
    /// item's access context as /usr/bin/security so no read-time prompt appears.
    func hasKeychainPassword() -> Bool {
        run("/usr/bin/security", ["find-generic-password", "-s", "macrdp", "-a", NSUserName()]).code == 0
    }

    @discardableResult
    func promptAndStorePassword() -> Bool {
        let a = NSAlert()
        a.messageText = "输入你的 macOS 账户密码"
        a.informativeText = "macrdp 使用你的 Mac 账户验证 RDP 客户端，并通过 launchd 在后台无头运行，"
            + "因此密码会保存在你的登录钥匙串中，绝不会离开这台 Mac。"
        a.addButton(withTitle: "保存")
        a.addButton(withTitle: "取消")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "账户 \(NSUserName()) 的密码"
        a.accessoryView = field
        a.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return false }
        // Check it before saving (#266): a mistyped password stored here used to
        // send the server into a restart loop of failed logins.
        if verifyAccountPassword(field.stringValue) == false {
            alert(style: .warning, "密码不正确",
                  "与 macOS 账户 \(NSUserName()) 的密码不匹配，未保存，请重新输入。")
            return promptAndStorePassword()
        }
        let r = run("/usr/bin/security",
                    ["add-generic-password", "-U", "-s", "macrdp", "-a", NSUserName(),
                     "-w", field.stringValue])
        if r.code != 0 {
            alert(style: .critical, "无法保存密码", "钥匙串返回了错误。")
            return false
        }
        return true
    }

    @objc func setPassword() { promptAndStorePassword() }

    /// The server is waiting for a valid password: take a checked one, then
    /// restart the server once so it picks it up.
    @objc func fixPassword() {
        guard promptAndStorePassword() else { return }
        _ = run("/bin/launchctl", ["kickstart", "-k", service])
        refreshGlyph()
    }

    /// Check `password` against this Mac account through OpenDirectory (no
    /// command line, so it never shows in `ps`). true / false when the account
    /// answered; nil when it couldn't be checked, in which case the caller saves
    /// it anyway and the server's own check decides.
    func verifyAccountPassword(_ password: String) -> Bool? {
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
            try record.verifyPassword(password)
            return true
        } catch let e as NSError where e.domain == ODFrameworkErrorDomain && e.code == Int(kODErrorCredentialsInvalid.rawValue) {
            return false
        } catch {
            return nil
        }
    }

    func remindPermissions() {
        let a = NSAlert()
        a.messageText = "请授予 macrdp 两项权限"
        a.informativeText = "macrdp 需要“屏幕录制”（用于共享画面）和“辅助功能”（用于转发键盘与鼠标）。"
            + "请在“系统设置 → 隐私与安全性”中勾选允许 macrdp.app，之后即可正常使用。"
        a.addButton(withTitle: "打开隐私设置")
        a.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { openScreenRecording() }
    }

    func alert(style: NSAlert.Style, _ message: String, _ info: String) {
        let a = NSAlert()
        a.alertStyle = style
        a.messageText = message
        a.informativeText = info
        a.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        _ = a.runModal()
    }

    /// An attached USB device, for the smart-card trigger picker.
    struct UsbDevice {
        let vid: String // "0x2174" (4-digit lowercase hex)
        let pid: String // "0x2100"
        let label: String // human-readable name
    }

    /// Enumerate attached USB devices via `ioreg -a -r -c IOUSBHostDevice`, which
    /// emits an XML-plist array of device dicts (idVendor/idProduct as decimal
    /// ints, plus name strings). We deliberately use ioreg, NOT
    /// `system_profiler SPUSBDataType`: some USB-C devices (e.g. a Transcend
    /// ESD310C SSD — the dev trigger) are visible in ioreg but never appear in
    /// the SPUSBDataType tree, so a system_profiler-based picker silently misses
    /// them. install-ifd-handler.sh's hint dump already uses ioreg for the same
    /// reason. VID/PID are formatted as the 4-digit lowercase hex the bundle's
    /// Info.plist wants.
    func usbDevices() -> [UsbDevice] {
        let out = run("/usr/sbin/ioreg", ["-a", "-r", "-c", "IOUSBHostDevice"])
        guard out.code == 0, let data = out.stdout.data(using: .utf8),
              let list = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil) as? [[String: Any]] else { return [] }
        func hex4(_ any: Any?) -> String? {
            // idVendor/idProduct come as NSNumber; tolerate a string too.
            if let n = any as? Int { return String(format: "0x%04x", n & 0xFFFF) }
            if let s = any as? String, let n = Int(s) { return String(format: "0x%04x", n & 0xFFFF) }
            return nil
        }
        var devices: [UsbDevice] = []
        var seen = Set<String>()
        for it in list {
            guard let vid = hex4(it["idVendor"]), let pid = hex4(it["idProduct"]) else { continue }
            let name = (it["USB Product Name"] as? String)
                ?? (it["IORegistryEntryName"] as? String) ?? "USB 设备"
            let man = (it["USB Vendor Name"] as? String) ?? ""
            let label = (man.isEmpty || name.contains(man)) ? name : "\(name) (\(man))"
            // De-dupe identical VID/PID (e.g. two of the same stick) by key.
            let key = "\(vid):\(pid):\(label)"
            if seen.insert(key).inserted { devices.append(UsbDevice(vid: vid, pid: pid, label: label)) }
        }
        return devices
    }

    enum TriggerChoice {
        case cancel // abort the install
        case keepDefault // install, leave the bundle's baked-in trigger
        case device(vid: String, pid: String) // install, rebind to this device
    }

    /// Show a native popup of attached USB devices to use as the smart-card load
    /// trigger (macOS loads the IFD driver only on a USB hotplug whose VID/PID
    /// match the bundle). Returns the user's choice; "Keep default" leaves the
    /// trigger unchanged, a device rebinds it via IFD_VID/IFD_PID.
    func pickUsbTrigger() -> TriggerChoice {
        let devices = usbDevices()
        let a = NSAlert()
        a.messageText = "选择 USB 触发设备"
        a.informativeText = "macOS 仅在插入匹配 ID 的 USB 设备时才会加载智能卡驱动。"
            + "请选择你会保持连接的设备作为触发器（任意 U 盘均可），或选择“保持默认触发器”不做更改。"
        a.addButton(withTitle: "安装")
        a.addButton(withTitle: "取消")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26))
        popup.addItem(withTitle: "保持默认触发器")
        for d in devices { popup.addItem(withTitle: "\(d.label)  —  \(d.vid):\(d.pid)") }
        a.accessoryView = popup
        a.window.initialFirstResponder = popup
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return .cancel }
        let idx = popup.indexOfSelectedItem
        if idx <= 0 { return .keepDefault }
        let d = devices[idx - 1]
        return .device(vid: d.vid, pid: d.pid)
    }

    /// One-time privileged install of the smart-card IFD handler (the toggle only
    /// flips the server flag; the handler still has to be copied into the system
    /// drivers dir). Lets the user pick the USB trigger device from a popup
    /// (matching the CLI's select-usb-trigger.sh), passes it to the embedded
    /// installer as IFD_VID/IFD_PID, then runs it (it prompts for admin via its
    /// own GUI dialog).
    @objc func installSmartcardHandler() {
        func say(_ msg: String, _ info: String) {
            let a = NSAlert()
            a.messageText = msg
            a.informativeText = info
            a.addButton(withTitle: "好")
            NSApp.activate(ignoringOtherApps: true)
            _ = a.runModal()
        }
        guard let app = locateServerApp() else {
            say("未找到 macrdp.app", "请先安装 macrdp.app，然后再重试。")
            return
        }
        let installer = app.appendingPathComponent("Contents/Resources/install-ifd-handler.sh").path
        guard FileManager.default.fileExists(atPath: installer) else {
            say("未找到安装程序",
                "当前 macrdp.app 构建版本未内置智能卡处理程序安装脚本。")
            return
        }
        var env: [String: String] = [:]
        var picked: String?
        switch pickUsbTrigger() {
        case .cancel: return
        case .keepDefault: break
        case let .device(vid, pid):
            env["IFD_VID"] = vid
            env["IFD_PID"] = pid
            picked = "\(vid):\(pid)"
        }
        let out = run("/bin/bash", [installer], env: env)
        if out.code == 0 {
            let trigger = picked.map { "所选触发设备（\($0)）" } ?? "USB 触发设备"
            say("智能卡处理程序已安装",
                "请拔出并重新插入\(trigger)以让 macOS 加载驱动，并确保连接的客户端已开启智能卡重定向。")
        } else {
            say("安装失败",
                out.stdout.isEmpty
                    ? "安装程序退出，错误码：\(out.code)。" : String(out.stdout.suffix(800)))
        }
    }

    // MARK: - Smart-card handler version

    static let ifdInstalledPath = "/usr/local/libexec/SmartCardServices/drivers/ifd-macrdp.bundle"

    enum SmartcardHandlerStatus { case notInstalled, installed, updateRequired }

    /// How a handler bundle reaches macrdp (its MacrdpBridgeProtocol key; a
    /// bundle without it predates the key and is 1), or nil if it isn't there.
    private func ifdBridgeProtocol(at path: String) -> Int? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let plist = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        return (NSDictionary(contentsOf: plist)?["MacrdpBridgeProtocol"] as? Int) ?? 1
    }

    /// Whether the handler is installed, and whether it speaks an older bridge
    /// protocol than the one macrdp.app bundles. An outdated handler can't reach
    /// macrdp at all, so smart cards silently stop working until it's updated.
    func smartcardHandlerStatus() -> SmartcardHandlerStatus {
        guard let installed = ifdBridgeProtocol(at: Self.ifdInstalledPath) else { return .notInstalled }
        let bundled = locateServerApp()
            .flatMap { ifdBridgeProtocol(at: $0.appendingPathComponent("Contents/Resources/ifd-macrdp.bundle").path) }
        if let bundled, bundled > installed { return .updateRequired }
        return .installed
    }

    /// At launch: if smart-card redirection is on but the installed handler is
    /// too old to reach this macrdp, say so once and offer to update it.
    func offerSmartcardHandlerUpdateIfNeeded() {
        guard readConfig()["ENABLE_SMARTCARD_REDIRECTION"] == "1",
              smartcardHandlerStatus() == .updateRequired else { return }
        let a = NSAlert()
        a.messageText = "需要更新智能卡处理程序"
        a.informativeText = "当前版本的 macrdp 改用了更私密的本地通信方式与智能卡处理程序交互。"
            + "已安装的处理程序版本较旧，更新前重定向的智能卡将无法工作（需要一次管理员授权）。"
        a.addButton(withTitle: "立即更新…")
        a.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            installSmartcardHandler()
        }
    }

    // MARK: - macrdp Microphone (Core Audio driver)

    static let micDriverInstalledPath = "/Library/Audio/Plug-Ins/HAL/macrdp-mic.driver"

    enum MicDriverStatus { case notInstalled, installed, updateAvailable }

    /// The build number (CFBundleVersion — epoch seconds, monotonic) of a
    /// `.driver` bundle, or nil if it isn't there.
    private func micDriverBuild(at path: String) -> Int? {
        let plist = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist),
              let build = info["CFBundleVersion"] as? String else { return nil }
        return Int(build)
    }

    private func bundledMicDriverPath() -> String? {
        locateServerApp()?.appendingPathComponent("Contents/Resources/macrdp-mic.driver").path
    }

    /// Whether the driver is installed, and whether macrdp.app bundles a newer one.
    func micDriverStatus() -> MicDriverStatus {
        guard let installed = micDriverBuild(at: Self.micDriverInstalledPath) else { return .notInstalled }
        if let bundled = bundledMicDriverPath().flatMap(micDriverBuild(at:)), bundled > installed {
            return .updateAvailable
        }
        return .installed
    }

    /// Install (or update) the "macrdp Microphone" driver from the copy macrdp.app
    /// bundles, via its embedded installer — one admin prompt, then Core Audio
    /// restarts so the device appears.
    @objc func installMicDriver() {
        runMicInstaller(args: [], done: "“macrdp 麦克风”驱动已安装",
                        info: "请开启“麦克风重定向”并点击“应用”，然后在客户端启用麦克风重定向"
                            + "（mstsc：本地资源 → 远程音频 → 设置 → 从此计算机录制；FreeRDP：/microphone）。")
    }

    /// Remove the driver — one admin prompt; Core Audio restarts.
    @objc func removeMicDriver() {
        runMicInstaller(args: ["--uninstall"], done: "“macrdp 麦克风”驱动已卸载",
                        info: "该设备将不再作为输入设备显示。")
    }

    private func runMicInstaller(args: [String], done: String, info: String) {
        func say(_ msg: String, _ info: String) {
            let a = NSAlert()
            a.messageText = msg
            a.informativeText = info
            a.addButton(withTitle: "好")
            NSApp.activate(ignoringOtherApps: true)
            _ = a.runModal()
        }
        guard let app = locateServerApp() else {
            say("未找到 macrdp.app", "请先安装 macrdp.app，然后再重试。")
            return
        }
        let installer = app.appendingPathComponent("Contents/Resources/install-audio-plugin.sh").path
        guard FileManager.default.fileExists(atPath: installer) else {
            say("未找到安装程序",
                "当前 macrdp.app 构建版本未内置 macrdp 麦克风驱动。")
            return
        }
        let out = run("/bin/bash", [installer] + args)
        if out.code == 0 {
            say(done, info)
        } else {
            say("操作失败",
                out.stdout.isEmpty
                    ? "安装程序退出，错误码：\(out.code)。" : String(out.stdout.suffix(800)))
        }
    }

    // Standard 16:9 virtual-display resolutions, highest 1440p; default 1920×1080.
    static let resolutions: [(Int, Int, String)] = [
        (1280, 720, "1280 × 720"),
        (1600, 900, "1600 × 900"),
        (1920, 1080, "1920 × 1080 (1080p)"),
        (2560, 1440, "2560 × 1440 (1440p)"),
    ]

    /// (bundle id, menu label) curated shortcuts for the Ctrl→Cmd exclude list —
    /// common editors with an embedded terminal that can't be auto-detected.
    /// Anything else is added via "Add an app…" (which reads the bundle id off the
    /// chosen .app, so no need to know it).
    static let remapExcludeApps: [(String, String)] = [
        ("com.microsoft.VSCode", "Visual Studio Code"),
        ("com.microsoft.VSCodeInsiders", "VS Code — Insiders"),
        ("com.todesktop.230313mzl4w4u92", "Cursor"),
    ]

    /// (config value, menu label) for the keyboard-layout picker. The empty
    /// value = no translation (positional keycodes / US ANSI). Values match the
    /// short names `--keyboard-layout` accepts.
    static let keyboardLayouts: [(String, String)] = [
        ("", "美式 / 默认（不转换）"),
        ("british", "英式（British）"),
        ("french", "法式（AZERTY）"),
        ("german", "德式（QWERTZ）"),
        ("swissgerman", "瑞士德语"),
        ("spanish", "西班牙语"),
        ("italian", "意大利语"),
        ("portuguese", "葡萄牙语"),
        ("brazilian", "葡萄牙语（巴西）"),
        ("dutch", "荷兰语"),
        ("belgian", "比利时语"),
        ("swedish", "瑞典语"),
        ("norwegian", "挪威语"),
        ("danish", "丹麦语"),
        ("finnish", "芬兰语"),
        ("russian", "俄语"),
        ("polish", "波兰语"),
        ("czech", "捷克语"),
        ("hungarian", "匈牙利语"),
    ]

    /// Re-exec the agent so config.env changes take effect, if it's running.
    func applyIfRunning() {
        if agentState().pid != nil {
            _ = run("/bin/launchctl", ["kickstart", "-k", service])
        }
    }

    @objc func editConfig() { ensureConfigExists(); NSWorkspace.shared.open(configURL) }
    @objc func openLogs() {
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: Data())
        }
        NSWorkspace.shared.open(logURL)
    }
    @objc func openScreenRecording() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }
    @objc func openAccessibility() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }
    @objc func quit() { NSApp.terminate(nil) }

    func openURL(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }

    // MARK: - config.env IO

    func readConfig() -> [String: String] {
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return [:] }
        var d: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            v = v.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            d[k] = v
        }
        return d
    }

    func writeConfig(key: String, value: String) {
        let value = configSafeValue(value)
        ensureConfigExists()
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        var found = false
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            if k == key { lines[i] = "\(key)=\(value)"; found = true; break }
        }
        if !found { lines.append("\(key)=\(value)") }
        // Always end with exactly one trailing newline — a config file with no
        // final newline makes a downstream append concatenate onto the last
        // key (which silently corrupted VD_HEIGHT + a new key once).
        let body = lines.joined(separator: "\n")
        let out = body.hasSuffix("\n") ? body : body + "\n"
        try? out.write(to: configURL, atomically: true, encoding: .utf8)
    }

    func ensureConfigExists() {
        let fm = FileManager.default
        try? fm.createDirectory(at: configURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        if !fm.fileExists(atPath: configURL.path) {
            let defaults = """
            BIND="127.0.0.1:3390"
            USE_KEYCHAIN=1
            ENABLE_H264=1
            ENABLE_AAC=0
            HIDPI=0
            UNMINIMIZE=0
            APP_SWITCHER_HUD=0
            ALT_TAB_SWITCH=0
            ENABLE_DRIVE_REDIRECTION=0
            ENABLE_SMARTCARD_REDIRECTION=0
            VIRTUAL_DISPLAY=0
            PRIMARY_MODE=none
            VD_WIDTH=1920
            VD_HEIGHT=1080
            EXTRA_FLAGS=""

            """
            try? defaults.write(to: configURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Process helper

    func run(_ path: String, _ args: [String], env: [String: String]? = nil)
        -> (code: Int32, stdout: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let env = env, !env.isEmpty {
            var merged = ProcessInfo.processInfo.environment
            for (k, v) in env { merged[k] = v }
            p.environment = merged
        }
        let pipe = Pipe()
        // No caller feeds a child input; never let one wait on ours.
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}

// Headless entry for scripted/MDM deploy + testing (no GUI, no status bar).
let cliArgs = CommandLine.arguments
if cliArgs.contains("--check-permissions") {
    let screen = CGPreflightScreenCaptureAccess() ? 1 : 0
    let ax = AXIsProcessTrusted() ? 1 : 0
    print("screen=\(screen)\naccessibility=\(ax)")
    exit(0)
}
if cliArgs.contains("--install-agent") || cliArgs.contains("--print-paths") {
    exit(AppController().runHeadless(cliArgs))
}
// The user manual's screenshots (docs/user-manual.md), drawn offscreen.
if let i = cliArgs.firstIndex(of: "--render-screenshots"), i + 1 < cliArgs.count {
    NSApplication.shared.setActivationPolicy(.prohibited)
    exit(ScreenshotRenderer.run(dir: cliArgs[i + 1], controller: AppController()))
}

let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
app.run()
